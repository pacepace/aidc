#!/usr/bin/env bash
# aidc repo add <github-url|owner/name> [--path P]: the user's git container clones a GitHub
# repo onto the user's disk (docs/design-12-kubernetes.md, "Git").
#
# First the repo goes on the user's list of added repos (the git-repos ConfigMap, written from
# here with the user's kubectl, mounted read-only in the git pod: lib.sh, k8s_git_repos_*), and
# this waits until the git pod sees it there: gitrun copies no repo off that list, whoever asks,
# so the agent's own gitctl clone adds nothing. Then three steps. A one-shot root pod makes the
# repo folder and gives it to the git container's agent (only root can, on the session user's disk; manifests.sh, k8s_render_repo_dir). Then
# `gitctl clone`: gitrun fetches the repo into its private copy and hands the agent a bundle,
# which the agent clones from, as itself (gitrun never writes a working copy). Last, another
# one-shot pod gives the working copy to the session user, group-shared with the agent: an
# ordinary repo, in which sessions make their own worktrees and branches (owner rulings
# 2026-11-24).

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=encryption.sh
. "$AIDC_SCRIPTS/k8s/encryption.sh"
# shellcheck source=../lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"

# refuse <code> <why>: die, and under the user's MCP server (its repo_add tool, MCP-52) first say
# which refusal it is, on a line the server reads (mcp/src/aidc_mcp/service/adding.py).
refuse() {
    [ -z "${AIDC_MCP_BACKEND:-}" ] || printf '[aidc] refused: %s\n' "$1" >&2
    die "$2"
}

SRC="" PATH_ARG=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) exec bash "$AIDC_SCRIPTS/cmd-repo.sh" --help ;;
        --path) [ $# -ge 2 ] || die "--path needs a value"; PATH_ARG="$2"; shift 2 ;;
        --path=*) PATH_ARG="${1#--path=}"; shift ;;
        -*) die "aidc repo add: unknown option $1" ;;
        *) [ -z "$SRC" ] || die "one repo at a time (got: $SRC and $1)"; SRC="$1"; shift ;;
    esac
done
[ -n "$SRC" ] || die "usage: aidc repo add <github-url|owner/name> [--path P]"

# owner/name from the forms a user copies from GitHub (lib.sh, k8s_github_slug). Only GitHub, and
# only one repo: the git container's origin is always https://github.com/<owner>/<name>.
slug=$(k8s_github_slug "$SRC") || die "${SRC}: not a GitHub repo (https://github.com/<owner>/<name> or owner/name)"
name="${slug#*/}"

k8s_require || exit 1
if [ -n "$PATH_ARG" ]; then
    path=$(k8s_cluster_repo_path "$PATH_ARG") \
        || die "the path must be under your home directory (${HOME}) or /home/${AIDC_K8S_USER}: got ${PATH_ARG}"
else
    path="/home/${AIDC_K8S_USER}/${name}"
fi
k8s_repo_path_ok "$path" \
    || die "${path}: a repo goes in a folder below /home/${AIDC_K8S_USER}, named with letters, digits, '.', '_' and '-' only"

ns=$(k8s_user_ns "$AIDC_K8S_USER")
rc=0
pod=$(k8s_git_pod "$ns") || rc=$?
case "$rc" in
    0) ;;
    1) refuse git_container_down "no running git container in ${ns}: run \`aidc git start\` first" ;;
    *) die "cannot reach the git container: the cluster did not answer: ${pod#unknown }" ;;
esac

# list_repo: put the repo on the user's list and wait until the git pod sees it there.
# LISTED_HERE=1 when it was not on it before (a failed clone takes it off again).
LISTED_HERE=0
list_repo() {
    k8s_git_repos_read "$ns" || exit 1
    printf '%s\n' "$K8S_GIT_REPOS" | grep -ixF -- "$slug" >/dev/null || LISTED_HERE=1
    k8s_git_repos_change "$ns" add "$slug" || exit 1
    info "waiting for the git container to see ${slug} on the list of added repos (up to ${AIDC_K8S_GIT_REPOS_WAIT:-180}s)"
    if ! k8s_git_repos_wait "$ns" "$pod" "$slug"; then
        unlist_repo
        die "the git container does not see ${slug} on the list of added repos yet (is it on this aidc version? aidc upgrade git); run aidc repo add again"
    fi
}
unlist_repo() {
    [ "$LISTED_HERE" = 1 ] || return 0
    k8s_git_repos_change "$ns" remove "$slug" || info "warning: ${slug} is still on the list of added repos (aidc repo remove ${slug})"
}

# fetch_failed <what gitctl said> <why>: only GitHub saying the login cannot read the repo, or that
# there is none, is repo_unreadable; anything else (the network, a full disk) may pass, tried again.
fetch_failed() {
    case "$1" in
        *"not found"*|*"could not read Username"*|*"Authentication failed"*|*"has no branches"*) refuse repo_unreadable "$2" ;;
    esac
    die "$2"
}

# half_added: whether the working copy at $path is one an add left before it gave it to the
# session user: "no", "clone" (it is still the git agent's, whole) or "part" (its clone did not
# finish, whoever's it is now: git writes the index last). Nothing when the git container did not answer.
half_added() {
    # shellcheck disable=SC2016  # expanded by the container's shell
    k8s_kubectl -n "$ns" exec "$pod" -c git -- sh -c '
        if [ ! -f "$1/.git/index" ]; then echo half=part
        elif [ "$(stat -c %u "$1")" != "$2" ]; then echo half=no
        elif [ -e "$1/.git/index.lock" ]; then echo half=part
        else echo half=clone; fi' sh "$path" "$K8S_GIT_AGENT_UID" </dev/null 2>/dev/null | sed -n 's/^half=//p' || true
}

state=$(k8s_repo_state "$ns" "$pod" "$path")
# require_encryption (SEC-10), asked once the repo is listed (gitctl reads no other repo) and
# before anything of it is fetched. Exit 3: aidc create must not go on without the repo after it.
load_config "" ""
check_encryption() {
    local who=""
    [ "$AIDC_REQUIRE_ENCRYPTION" != true ] || who="your aidc config"
    k8s_enc_check "$who" "$ns" "$pod" "$slug" && return 0
    unlist_repo
    [ -z "${AIDC_MCP_BACKEND:-}" ] || printf '[aidc] refused: encryption_required\n' >&2
    exit 3
}
case "$state" in
    "repo $(printf 'https://github.com/%s' "$slug")"|"repo $(printf 'https://github.com/%s.git' "$slug")")
        # Already there (added earlier, or before the list existed): make sure it is listed and
        # gitrun holds its copy (gitctl adopt reads the working copy's origin, changes nothing). One
        # an earlier add left half way is finished, or refused: never called added as it is.
        half=$(half_added)
        case "$half" in
            no|clone) ;;
            part) refuse path_in_use "${path} holds a clone of ${slug} that is not finished: another add is making it, or one was stopped (then: aidc repo remove ${path} --delete-working-copy, and add it again)" ;;
            *) die "cannot tell whose ${path} is: the git container did not answer" ;;
        esac
        list_repo
        check_encryption
        said=$(k8s_kubectl -n "$ns" exec "$pod" -c git -- gitctl adopt "$path" </dev/null 2>&1) \
            || { printf '%s\n' "$said" >&2; fetch_failed "$said" "${path} is a working copy of ${slug}, but the git container could not take it (a private repo needs its GitHub login: aidc git attach, then gitctl login)"; }
        printf '%s\n' "$said" >&2
        if [ "$half" = clone ]; then
            sel=$(k8s_node_selector) || exit 1
            k8s_repo_dir_step "$ns" "$path" own "$sel" >/dev/null \
                || die "${path} could not be given to the session user; run aidc repo add again to retry"
            info "finished an earlier add of ${slug}: ${path} is the session user's now"
        fi
        info "${path} is already a working copy of ${slug} (aidc repo list)"; exit 0 ;;
    repo*) refuse path_in_use "${path} is already a git working copy, of ${state#repo }" ;;
    folder) refuse path_in_use "${path} is not empty" ;;
    empty) ;;
    *) die "cannot tell what is at ${path}: ${state#unknown }" ;;
esac
list_repo
check_encryption

# The folder, given to the git container's agent while it clones, then to the session user.
sel=$(k8s_node_selector) || exit 1
info "making ${path} for the git container"
k8s_repo_dir_step "$ns" "$path" make "$sel" >/dev/null || { unlist_repo; die "could not make ${path}"; }
info "cloning https://github.com/${slug} into ${path} (through the git container's private copy)"
if ! said=$(k8s_kubectl -n "$ns" exec "$pod" -c git -- gitctl clone "$slug" "$path" </dev/null 2>&1); then
    printf '%s\n' "$said" >&2
    k8s_repo_dir_step "$ns" "$path" own "$sel" >/dev/null || true
    unlist_repo
    fetch_failed "$said" "the git container could not clone ${slug} (a private repo needs its GitHub login: aidc git attach, then gitctl login)"
fi
printf '%s\n' "$said" >&2
k8s_repo_dir_step "$ns" "$path" own "$sel" >/dev/null \
    || die "cloned, but ${path} could not be given to the session user; run aidc repo add again to retry"
info "added ${slug} at ${path}. Sessions see it on the disk; one works on it in its own worktree:"
info "  git -C ${path} worktree add -b <branch> ${path}/<folder> origin/HEAD"
