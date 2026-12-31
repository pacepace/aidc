# shellcheck shell=bash
# gitctl's gitcred side (sourced by gitctl.sh, from the same root-owned folder: sudo's one rule
# still names gitctl.sh alone). Uses gitctl.sh's settings and helpers (die, nargs, the paths,
# the action log); defines only functions and the constants they read.
# shellcheck disable=SC2154  # set by gitctl.sh, which sources this

# --- gitcred: gh with the login --------------------------------------------------------------

gh_() {
    (cd / && env -i HOME="$CRED_HOME" GH_CONFIG_DIR="$CRED_HOME/gh" PATH=/usr/bin:/bin LANG=C.UTF-8 \
        ${GITCTL_PROXY:+"HTTPS_PROXY=$GITCTL_PROXY"} TERM="${TERM:-dumb}" GH_PROMPT_DISABLED=1 GH_PAGER=cat GH_NO_UPDATE_NOTIFIER=1 \
        GH_SPINNER_DISABLED=1 GH_BROWSER=echo BROWSER=echo NO_COLOR=1 "$REAL_GH" "$@")
}

# Texts reach gitcred only on stdin: as gitcred, a file named by the caller could be the token.
# Format: the title on the first line (pr-create), the body after it.
read_texts() {
    TITLE="" BODY=""
    if [ "$1" = titled ]; then IFS= read -r TITLE || true; fi
    BODY=$(cat)
}

# The fields gitctl reads a pull request with: what a session's gh stand-in answers from.
PR_FIELDS=number,title,body,state,url,headRefName,headRefOid,baseRefName,isDraft,mergedAt,reviewDecision,statusCheckRollup

# write_identity: after a login, the author and committer every commit in the git container
# carries (/etc/gitconfig includes the file): the user's GitHub name and an email GitHub ties to
# their account. The public email when the account shows one (it is already public); otherwise
# GitHub's noreply address for the account (<id>+<login>@users.noreply.github.com), which
# GitHub attributes to the user and never exposes a private one. No signing.
write_identity() {
    local user login id name pub email tmp
    user=$(gh_ api user) || die "logged in, but GitHub did not say who you are (gh api user); run gitctl login again"
    login=$(printf '%s' "$user" | jq -r '.login // ""') || die "cannot read your GitHub account"
    id=$(printf '%s' "$user" | jq -r '.id // ""')
    name=$(printf '%s' "$user" | jq -r '.name // ""' | LC_ALL=C tr -d '\000-\037\177')
    pub=$(printf '%s' "$user" | jq -r '.email // ""')
    [[ "$login" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || die "GitHub gave an account name that is not one (${login:0:40})"
    [[ "$id" =~ ^[0-9]{1,15}$ ]] || die "GitHub gave an account id that is not one"
    [ -n "$name" ] || name="$login"
    local email_re='^[^[:space:][:cntrl:]<>@"]+@[^[:space:][:cntrl:]<>@"]+$'
    if [[ "$pub" =~ $email_re ]]; then email="$pub"
    else email="${id}+${login}@users.noreply.github.com"; fi
    tmp=$(mktemp "$CRED_HOME/.git-identity.XXXXXX") || die "cannot write the identity"
    if ! { env -i PATH=/usr/bin:/bin GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null HOME="$CRED_HOME" \
            "$REAL_GIT" config --file "$tmp" user.name "$name" \
        && env -i PATH=/usr/bin:/bin GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null HOME="$CRED_HOME" \
            "$REAL_GIT" config --file "$tmp" user.email "$email" \
        && chmod 0644 -- "$tmp" && mv -f -- "$tmp" "$CRED_HOME/git-identity"; }; then
        rm -f -- "$tmp"; die "cannot write the identity"
    fi
    echo "commits made here show as: ${name} <${email}>"
}

# read_protection OWNER/NAME: what GitHub enforces on the repo's default branch, in P_* (each
# blocked, allowed or unknown; merge methods allowed, disallowed or unknown). Rulesets and
# classic branch protection both count. Read-only.
read_protection() {
    local repo rules out
    P_DEFAULT="" P_FORCE=unknown P_DELETE=unknown P_MERGE=unknown P_SQUASH=unknown P_REBASE=unknown
    repo=$(gh_ api "repos/${1}" 2>/dev/null) || die "cannot read ${1} on GitHub (is gitctl logged in? gitctl status)"
    P_DEFAULT=$(printf '%s' "$repo" | jq -r '.default_branch // ""')
    gitctl_branch_ok "$REAL_GIT" "$P_DEFAULT" || die "GitHub gave a default branch that is not one"
    tri() { case "$1" in true) echo allowed ;; false) echo disallowed ;; *) echo unknown ;; esac; }
    P_MERGE=$(tri "$(printf '%s' "$repo" | jq -r '.allow_merge_commit')")
    P_SQUASH=$(tri "$(printf '%s' "$repo" | jq -r '.allow_squash_merge')")
    P_REBASE=$(tri "$(printf '%s' "$repo" | jq -r '.allow_rebase_merge')")
    local f_rule=unknown d_rule=unknown f_classic=unknown d_classic=unknown
    if rules=$(gh_ api "repos/${1}/rules/branches/${P_DEFAULT}" 2>/dev/null); then
        f_rule=no d_rule=no
        printf '%s' "$rules" | jq -e 'any(.[]?; .type == "non_fast_forward")' >/dev/null && f_rule=yes
        printf '%s' "$rules" | jq -e 'any(.[]?; .type == "deletion")' >/dev/null && d_rule=yes
    fi
    if out=$(gh_ api "repos/${1}/branches/${P_DEFAULT}/protection" 2>&1); then
        # Classic protection blocks force pushes and deletion unless it allows them.
        f_classic=yes d_classic=yes
        [ "$(printf '%s' "$out" | jq -r '.allow_force_pushes.enabled // false')" = true ] && f_classic=no
        [ "$(printf '%s' "$out" | jq -r '.allow_deletions.enabled // false')" = true ] && d_classic=no
    else
        case "$out" in *"Branch not protected"*) f_classic=no d_classic=no ;; esac
    fi
    both() { if [ "$1" = yes ] || [ "$2" = yes ]; then echo blocked; elif [ "$1" = no ] && [ "$2" = no ]; then echo allowed; else echo unknown; fi; }
    P_FORCE=$(both "$f_rule" "$f_classic")
    P_DELETE=$(both "$d_rule" "$d_classic")
}

print_protection() {
    printf 'repo %s\ndefault %s\nforce-push %s\ndeletion %s\nmerge-commit %s\nsquash %s\nrebase %s\nend\n' \
        "$1" "$P_DEFAULT" "$P_FORCE" "$P_DELETE" "$P_MERGE" "$P_SQUASH" "$P_REBASE"
}

# apply_protection OWNER/NAME: turn protections on, never off. A new ruleset that blocks force
# pushes and deletion of the default branch and of main, master and develop (a ruleset adds to
# whatever else protects the branch; changing classic protection would mean rewriting all of
# it), and merge commits allowed when they are not (gitctl merges only that way). Nothing
# here can turn any setting off: the body is fixed, and squash and rebase merges are left as
# they are.
apply_protection() {
    if [ "$P_FORCE" != blocked ] || [ "$P_DELETE" != blocked ]; then
        printf '%s' '{"name":"aidc: no force pushes or deletion","target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH","refs/heads/main","refs/heads/master","refs/heads/develop"],"exclude":[]}},"rules":[{"type":"non_fast_forward"},{"type":"deletion"}]}' \
            | gh_ api --method POST "repos/${1}/rulesets" --input - >/dev/null \
            || die "GitHub refused the ruleset (it needs admin rights on ${1}; private repos need a paid plan for rulesets)"
        echo "added a ruleset: no force pushes or deletion of ${P_DEFAULT}, main, master, develop" >&2
    fi
    if [ "$P_MERGE" = disallowed ]; then
        gh_ api --method PATCH "repos/${1}" -F allow_merge_commit=true >/dev/null \
            || die "GitHub refused to allow merge commits on ${1}"
        echo "allowed merge commits" >&2
    fi
}

# merge_why OWNER/NAME NUMBER <admin or ""> <gh's words>: after GitHub refused a merge, one line saying what is unmet, as
# GitHub reports it: gh's own words name no rule and offer --admin, which no session has. Check names
# are the repo's text: control characters go, and three of each are named. "Not passed" is all that is
# known of a check: GitHub does not say here which are required. With nothing unmet to name (the
# network, a head that moved), the first line of gh's own words is the answer.
merge_why() {
    local why
    why=$(gh_ pr view "$2" --repo "$1" --json mergeable,mergeStateStatus,reviewDecision,isDraft,baseRefName,statusCheckRollup 2>/dev/null \
        | jq -r --arg repo "$1" --arg admin "${3:-}" '
            def names: map((.name // .context // "a check") | gsub("[[:cntrl:]]"; " ") | .[0:60])
                | (.[0:3] | join(", ")) + (if length > 3 then " and \(length - 3) more" else "" end);
            [.statusCheckRollup[]? | . + {r: ((.conclusion | select(. != null and . != "")) // .state // .status // "")}] as $c
            | [$c[] | select(.r | IN("FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE"))] as $bad
            | [$c[] | select(.r | IN("PENDING", "EXPECTED", "QUEUED", "IN_PROGRESS", "WAITING", "REQUESTED"))] as $run
            | [ (if .isDraft == true then "it is a draft" else empty end),
                (if .mergeable == "CONFLICTING" then "it conflicts with \(.baseRefName)" else empty end),
                (if .mergeStateStatus == "BEHIND" then "\(.baseRefName) must be merged into it first" else empty end),
                (if .reviewDecision == "CHANGES_REQUESTED" then "a review asked for changes" else empty end),
                (if ($bad | length) > 0 then "checks not passed: \($bad | names)" else empty end),
                (if ($run | length) > 0 then "checks still running: \($run | names)" else empty end),
                (if .reviewDecision == "REVIEW_REQUIRED" then "it needs an approving review, which its author cannot give"
                    + (if $admin == "" then " (to approve its merges without one, the user adds \($repo) to git.admin_merge and runs aidc git start)" else "" end)
                 else empty end) ]
            | join("; ")' 2>/dev/null) || why=""
    [ -n "$why" ] || why=$(printf '%s\n' "$4" | grep -v '^[[:space:]]*$' | sed -n '1{s/^X //;p;}' | LC_ALL=C tr -d '\000-\037\177' | head -c 400)
    printf 'pull request %s not merged: %s\n' "$2" "${why:-GitHub gave no reason}" >&2
}

# cred_admin_merge OWNER/NAME: the user put the repo in admin merge mode. The list is the git
# container's settings file, written from the user's machine and mounted read-only; run from a
# checkout, the tests name it (AIDC_GIT_ADMIN_MERGE).
cred_admin_merge() {
    local list r
    if [ "$INSTALLED" = 1 ]; then list=$(sed -n 's/^admin_merge=//p' /etc/aidc/git-settings/settings 2>/dev/null | head -n1)
    else list="${AIDC_GIT_ADMIN_MERGE:-}"; fi
    for r in $list; do [ "${r,,}" != "${1,,}" ] || return 0; done
    return 1
}

# cred_added OWNER/NAME: gitcred's own check that the user added the repo, asked of gitrun (the
# one that holds the private copies) through the one rule gitcred has to it: has-copy, read only
# (gitctl/sudoers). A caller who reaches gitcred directly through sudo cannot skip it.
cred_added() {
    local out rc=0 why
    if [ "$INSTALLED" = 1 ]; then out=$(sudo -n -u gitrun -- "$self" has-copy "$1" 2>&1 </dev/null) || rc=$?
    else out=$(AIDC_GITCTL_ROLE=run bash "$self" has-copy "$1" 2>&1 </dev/null) || rc=$?; fi
    # The answer is gitrun's "yes" line and its exit status; anything else sudo printed (a
    # warning) is neither the answer nor the reason.
    if [ "$rc" = 0 ] && printf '%s\n' "$out" | grep -x yes >/dev/null; then return 0; fi
    why=$(printf '%s\n' "$out" | sed -n 's/^gitctl: refused: //p' | tail -n1)
    [ -n "$why" ] || why="cannot tell whether ${1} is one of the user's repos (gitrun did not answer): nothing done"
    die "$why"
}

# cred_api ARGS...: one issue call to GitHub's API (GIT-07): checked again here, as gitcred,
# whoever called: the method and path a row of the table, the repo one the user added, a write's
# body checked and passed on compact. gh's answer, its messages and its exit status are the
# caller's (a conditional read GitHub answers 304 exits 1 with the headers on stdout, as gh
# does). A write goes into the action log.
cred_api() {
    local body rc=0 ghargs
    api_args "$@"
    [ -z "$GITCTL_API_SLUG" ] || cred_added "$GITCTL_API_SLUG"
    body=$(api_body) || exit 1
    ghargs=(api --method "$API_METHOD" "$GITCTL_API_PATH")
    [ "$GITCTL_API_BODY" = - ] || ghargs+=(--input -)
    set -- ${API_OPTS[@]+"${API_OPTS[@]}"}
    while [ $# -gt 0 ]; do
        case "$1" in
            --include) ghargs+=(-i); shift ;;
            --if-none-match) ghargs+=(-H "If-None-Match: $2"); shift 2 ;;
        esac
    done
    if [ "$GITCTL_API_KIND" != write ]; then gh_ "${ghargs[@]}" </dev/null; exit $?; fi
    printf '%s' "$body" | gh_ "${ghargs[@]}" || rc=$?
    action api "${GITCTL_API_SLUG:--}" "${API_METHOD}:${GITCTL_API_PATH#repos/"${GITCTL_API_SLUG}"/}" - "$([ "$rc" = 0 ] && echo ok || echo failed)"
    exit "$rc"
}

# cred_get <path>: one read of GitHub's API, raw: with the login, or without one as anybody (a
# public repo needs none, and gh makes no call at all when logged out). 0 with the answer, 1 for
# "not there" (404), 2 for anything else.
cred_get() {
    local out code
    if gh_ auth token --hostname github.com >/dev/null 2>&1; then
        if out=$(gh_ api -H 'Accept: application/vnd.github.raw+json' "$1" 2>&1); then printf '%s' "$out"; return 0; fi
        case "$out" in *"HTTP 404"*) return 1 ;; *) return 2 ;; esac
    fi
    out=$(cd / && env -i HOME="$CRED_HOME" PATH=/usr/bin:/bin ${GITCTL_PROXY:+"HTTPS_PROXY=$GITCTL_PROXY"} \
        "$REAL_CURL" -q -sS --max-time 20 -w '\n%{http_code}' -H 'Accept: application/vnd.github.raw+json' \
        "https://api.github.com/$1" 2>/dev/null) || return 2
    code="${out##*$'\n'}"
    case "$code" in 200) printf '%s' "${out%$'\n'*}" ;; 404) return 1 ;; *) return 2 ;; esac
}

# requires_encryption OWNER/NAME: yes unless the config says a plain false or says nothing (as
# aidc's own reader has it: scripts/lib/config.sh, _aidc_requires_encryption). A repo that cannot
# be seen is no answer, never "no".
requires_encryption() {
    local cfg rc=0 v
    cred_get "repos/${1}" >/dev/null || die "cannot read ${1} on GitHub (a private repo needs the login: gitctl status)"
    cfg=$(cred_get "repos/${1}/contents/.aidc/config.yaml") || rc=$?
    case "$rc" in 0) ;; 1) echo no; return 0 ;; *) die "cannot read ${1}'s .aidc/config.yaml on GitHub" ;; esac
    # grep reads all of it: stopping at the first match can fail the pipe, which would read as "no".
    v=$(printf '%s\n' "$cfg" | grep -E "^[[:space:]]*[\"']?require_encryption[\"']?[[:space:]]*:") || { echo no; return 0; }
    v="${v%%$'\n'*}"
    v=$(printf '%s' "${v#*:}" | sed 's/#.*//' | tr -d "[:space:]\"'" | tr '[:upper:]' '[:lower:]')
    if [ "$v" = false ]; then echo no; else echo yes; fi
}

run_cred() {
    # Every verb that names a repo reaches GitHub only for one the user added, checked here as
    # gitcred, whoever called.
    case "$verb" in
        # api names its repo in the path: checked there (cred_api).
        status|login|logout|log|api) ;;
        # aidc repo add asks this before it clones, so gitrun may have no copy yet: the user's list
        # alone decides, read here (it is mounted read-only, and no caller can name another).
        requires-encryption)
           [ $# -ge 1 ] || die "${verb} needs <owner/name>"
           gitctl_slug_ok "$1" || die "$GITCTL_REASON"
           run_listed "$1" || not_added "$1" ;;
        *) [ $# -ge 1 ] || die "${verb} needs <owner/name>"
           gitctl_slug_ok "$1" || die "$GITCTL_REASON"
           cred_added "$1" ;;
    esac
    case "$verb" in
        api) cred_api "$@" ;;
        log) nargs $# 0; print_actions ;;
        requires-encryption) nargs $# 1; requires_encryption "$1" ;;
        status)
            nargs $# 0
            local out
            if out=$(gh_ auth status --hostname github.com 2>&1); then echo yes
            else case "$out" in *"not logged in"*) echo no ;; *) echo unknown ;; esac; fi ;;
        login)
            nargs $# 0
            # Device code: gh prints a one-time code and the address to enter it at; the user
            # approves in their own browser. git gets the token from gh (https), never a key.
            (cd / && env -i HOME="$CRED_HOME" GH_CONFIG_DIR="$CRED_HOME/gh" PATH=/usr/bin:/bin LANG=C.UTF-8 \
                ${GITCTL_PROXY:+"HTTPS_PROXY=$GITCTL_PROXY"} TERM="${TERM:-dumb}" GH_PAGER=cat GH_NO_UPDATE_NOTIFIER=1 GH_BROWSER=echo BROWSER=echo \
                "$REAL_GH" auth login --hostname github.com --git-protocol https --web --skip-ssh-key) \
                || die "the GitHub login did not complete"
            write_identity ;;
        logout)
            nargs $# 0
            # The identity goes with the login: commits made after a logout are not the user's.
            rm -f -- "$CRED_HOME/git-identity"
            gh_ auth logout --hostname github.com ;;
        pr-list)
            nargs $# 1; gitctl_slug_ok "$1" || die "$GITCTL_REASON"
            gh_ pr list --repo "$1" ;;
        pr-view)
            nargs $# 2; gitctl_slug_ok "$1" || die "$GITCTL_REASON"; gitctl_number_ok "$2" || die "$GITCTL_REASON"
            gh_ pr view "$2" --repo "$1" ;;
        pr-view-json)
            # One PR, by number or by its head branch, as JSON with a fixed set of fields.
            nargs $# 2; gitctl_slug_ok "$1" || die "$GITCTL_REASON"
            gitctl_number_ok "$2" || gitctl_branch_ok "$REAL_GIT" "$2" || die "${2}: not a pull request number or branch"
            gh_ pr view "$2" --repo "$1" --json "$PR_FIELDS" ;;
        pr-list-json)
            # pr-list-json <repo> <state> [<head branch>]: up to 100 PRs, as JSON.
            [ $# = 2 ] || [ $# = 3 ] || die "pr-list-json takes 2 or 3 arguments"
            no_options "$@"
            gitctl_slug_ok "$1" || die "$GITCTL_REASON"
            case "$2" in open|closed|merged|all) ;; *) die "${2}: not a pull request state (open, closed, merged, all)" ;; esac
            if [ $# = 3 ]; then
                gitctl_branch_ok "$REAL_GIT" "$3" || die "$GITCTL_REASON"
                gh_ pr list --repo "$1" --state "$2" --head "$3" --limit 100 --json "$PR_FIELDS"
            else
                gh_ pr list --repo "$1" --state "$2" --limit 100 --json "$PR_FIELDS"
            fi ;;
        protection)
            nargs $# 1; gitctl_slug_ok "$1" || die "$GITCTL_REASON"
            read_protection "$1"
            print_protection "$1" ;;
        protect)
            nargs $# 1; gitctl_slug_ok "$1" || die "$GITCTL_REASON"
            read_protection "$1"
            if ! ( apply_protection "$1" ); then action protect "$1" - - failed; exit 1; fi
            action protect "$1" - - ok
            read_protection "$1"
            print_protection "$1" ;;
        pr-create)
            nargs $# 3; no_options "$@"
            gitctl_slug_ok "$1" || die "$GITCTL_REASON"
            gitctl_branch_ok "$REAL_GIT" "$2" || die "$GITCTL_REASON"
            gitctl_branch_ok "$REAL_GIT" "$3" || die "$GITCTL_REASON"
            read_texts titled
            [ -n "$TITLE" ] || die "pr-create needs a title"
            gitctl_check_text "$TITLE" "the title" || die "$GITCTL_REASON"
            gitctl_check_text "$BODY" "the body" || die "$GITCTL_REASON"
            local out
            if ! out=$(gh_ pr create --repo "$1" --head "$2" --base "$3" --title "$TITLE" --body "$BODY"); then
                action pr-create "$1" "${2}->${3}" - failed; exit 1
            fi
            printf '%s\n' "$out"
            action pr-create "$1" "${2}->${3}" - "ok $(printf '%s\n' "$out" | grep -Eo 'https://[^[:space:]]+/pull/[0-9]+' | tail -n1)" ;;
        pr-comment)
            nargs $# 2; gitctl_slug_ok "$1" || die "$GITCTL_REASON"; gitctl_number_ok "$2" || die "$GITCTL_REASON"
            read_texts untitled
            [ -n "$BODY" ] || die "pr-comment needs a body"
            gitctl_check_text "$BODY" "the comment" || die "$GITCTL_REASON"
            if ! gh_ pr comment "$2" --repo "$1" --body "$BODY"; then action pr-comment "$1" "#$2" - failed; exit 1; fi
            action pr-comment "$1" "#$2" - ok ;;
        pr-merge)
            # pr-merge <repo> <number> [<head sha> [admin]]: with a head sha (what the user approved),
            # only while the pull request's head is still that commit; with admin, past the base
            # branch's protection (GitHub's administrator override), only for a repo the user put
            # in admin merge mode (git.admin_merge, in the settings written from their machine).
            { [ $# -ge 2 ] && [ $# -le 4 ]; } || die "pr-merge takes 2 to 4 arguments"
            no_options "$@"
            gitctl_slug_ok "$1" || die "$GITCTL_REASON"; gitctl_number_ok "$2" || die "$GITCTL_REASON"
            if [ $# -ge 3 ]; then [[ "$3" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || die "${3}: not a full commit id"; fi
            local override=()
            if [ $# = 4 ]; then
                [ "$4" = admin ] || die "pr-merge: ${4}: not admin"
                cred_admin_merge "$1" || die "${1} is not in admin merge mode (git.admin_merge): nothing merged"
                override=(--admin)
            fi
            # The merge commit's message is GitHub's, carrying the PR's title; the PR's commits
            # land on the base branch. All of it is checked first, whoever wrote it, and the merge
            # is bound to the head that was checked (--match-head-commit): a head moved on GitHub
            # since is refused by GitHub, not merged unchecked.
            local pr text head
            pr=$(gh_ pr view "$2" --repo "$1" --json title,body,commits,headRefOid) || die "cannot read pull request ${2}"
            text=$(printf '%s' "$pr" | jq -r '.title, .body, (.commits[]? | .messageHeadline, .messageBody)') \
                || die "cannot read pull request ${2}"
            head=$(printf '%s' "$pr" | jq -r '.headRefOid // ""')
            [[ "$head" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || die "GitHub gave no head commit for pull request ${2}"
            [ $# = 2 ] || [ "$head" = "$3" ] \
                || die "pull request ${2} moved since it was approved (approved ${3:0:12}, now ${head:0:12}): nothing merged; ask again"
            gitctl_check_text "$text" "pull request ${2}" || die "$GITCTL_REASON"
            own_identity
            ids=$(printf '%s' "$pr" | jq -r '.commits[]? | .authors[]? | "\(.name) <\(.email)>"')
            gitctl_ai_identity "$ids" && die "pull request ${2} has a commit authored as an AI tool or bot"
            local said
            if ! said=$(gh_ pr merge "$2" --repo "$1" --merge --match-head-commit "$head" "${override[@]}" 2>&1); then
                action pr-merge "$1" "#$2" "$head" "failed${override:+ admin}"
                printf '%s\n' "$said" >&2
                merge_why "$1" "$2" "${override:+admin}" "$said"; exit 1
            fi
            [ -z "$said" ] || printf '%s\n' "$said"
            action pr-merge "$1" "#$2" "$head" "ok${override:+ admin}" ;;
    esac
}

