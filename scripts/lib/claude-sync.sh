#!/usr/bin/env bash
# One Claude history per repo across the cluster and the user's machines, with Syncthing
# (K8S-18; docs/design-12-kubernetes.md, "One history per repo, on every machine"). The parts
# both sides run: what is synced (the folder's .stignore), the Mac's alias folders, and the
# lease hooks a machine's own Claude runs. Sourced by cmd-sync.sh and scripts/k8s/sync.sh;
# self-contained (tests/unit/test-lib-self-contained.sh).

# Three Syncthing folders (docs/design-12-kubernetes.md, "One history per repo"):
#   aidc-settings         the user's connections, git.yaml, their git settings per repo (GIT-10), and
#                         messages.yaml, their messaging service (CLI-38;
#                         ~/.config/aidc/synced): between their machines only. The cluster is
#                         never given it, so nothing there can put a repo in admin merge mode.
#   aidc-claude-projects  conversations and memory (~/.claude/projects on a machine, the user's
#                         disk's .claude/projects in the cluster): both ways, under the lease
#   aidc-claude-shared    CLAUDE.md, rules/, skills/, agents/, commands/, output-styles/,
#                         hooks/, keybindings.json, statusline-command.sh: between the user's
#                         machines both ways (a machine's
#                         folder is ~/.claude, Send & Receive) and to the cluster, never from it
#                         (the cluster's .claude-shared, Receive Only, which sessions mount
#                         read-only). These files are instructions and code a Claude loads; a
#                         sandboxed session must never write what an unsandboxed one on a machine
#                         loads (the 2026-11-24 ruling's reason for settings.json, which holds
#                         for all of them). What keeps that is the cluster's side: a Receive Only
#                         folder announces no change of its own, and no session can write it.
# shellcheck disable=SC2034  # read by the scripts that source this
AIDC_SYNC_PROJECTS_ID="aidc-claude-projects"
# shellcheck disable=SC2034  # read by the scripts that source this
AIDC_SYNC_SHARED_ID="aidc-claude-shared"
# shellcheck disable=SC2034  # read by the scripts that source this
AIDC_SYNC_SETTINGS_ID="aidc-settings"
# The shared folder's names, one place: its ignore list lets these in, and a cluster session
# links each from the shared folder into its own Claude config dir. A name added here reaches a
# machine by `aidc sync setup` there and the cluster by `aidc sync start` (the pod's ignore list
# is its ConfigMap's, applied only then): an upgrade note for such a change names both.
# hooks/ is the scripts a machine's settings.json hooks run (ruled 2026-12-14): the settings
# template a session starts from names them as ~/.claude/hooks/..., and without the folder every
# tool call such a hook guards fails in the session. statusline-command.sh is the script Claude
# Code's own /statusline setup writes (ruled 2026-12-31): code, like hooks/, under the same rule.
# shellcheck disable=SC2034  # read by the scripts that source this
AIDC_SYNC_SHARED_NAMES="CLAUDE.md rules skills agents commands output-styles hooks keybindings.json statusline-command.sh"

# aidc_sync_stignore_projects: the projects folder's .stignore: everything but a Mac's alias
# folders (each machine's own) and Finder litter. The first pattern that matches decides.
aidc_sync_stignore_projects() {
    cat <<'STIGNORE'
// aidc (K8S-18): conversations and memory, both ways. Written by aidc; the same on every side.
/-Users-*
(?d).DS_Store
STIGNORE
}

# aidc_sync_stignore_shared: the shared folder's .stignore: the ruled set (2026-11-24) let in,
# everything else of ~/.claude left out (projects/ is its own folder; never credentials,
# .claude.json or live state; settings.json goes by aidc sync push-settings).
aidc_sync_stignore_shared() {
    local n
    printf '%s\n' '// aidc (K8S-18): your Claude files, between your machines and to the cluster. Written by aidc.' \
        '(?d).DS_Store'
    for n in $AIDC_SYNC_SHARED_NAMES; do printf '!/%s\n' "$n"; done
    printf '*\n'
}

# aidc_sync_stignore_settings: the settings folder's .stignore: git.yaml, the connections and
# messages.yaml (scripts/connections.py, messages.py: names and addresses, never a login) and nothing else, so a copy Syncthing
# sets aside, or anything put beside them, stays on its machine. The first pattern that matches decides.
aidc_sync_stignore_settings() {
    printf '%s\n' '// aidc (GIT-10): your git settings per repo, your connections and which messaging service, between your machines only. Written by aidc.' \
        '*.sync-conflict-*' '!/git.yaml' '!/connection-*.yaml' '!/messages.yaml' '*'
}

# aidc_sync_statusline_file <command> <claude-dir>: the path under ~/.claude of the script a
# statusLine command runs ("statusline-command.sh"), however the path is written; nothing when it
# names none there.
aidc_sync_statusline_file() {
    local token rel
    local -a words
    read -r -a words <<<"$1"
    for token in ${words[@]+"${words[@]}"}; do
        token="${token#[\"\']}"; token="${token%[;|&]}"; token="${token%[\"\']}"
        # The patterns are the literal text a settings.json carries, not expansions.
        # shellcheck disable=SC2016,SC2088
        case "$token" in
            '$HOME/.claude/'*)   rel="${token#'$HOME/.claude/'}" ;;
            '${HOME}/.claude/'*) rel="${token#'${HOME}/.claude/'}" ;;
            '~/.claude/'*)       rel="${token#'~/.claude/'}" ;;
            "$2/"*)              rel="${token#"$2"/}" ;;
            *) continue ;;
        esac
        printf '%s' "$rel"
        return 0
    done
}

# aidc_sync_write_ignore <dir> <projects|shared|settings>: that folder's .stignore into <dir> by temp then
# rename. Returns 1, saying why on stderr.
aidc_sync_write_ignore() {
    local dir="$1" kind="$2" tmp
    [ -d "$dir" ] || { printf '[aidc] error: %s is not a folder\n' "$dir" >&2; return 1; }
    tmp=$(mktemp "${dir}/.stignore.XXXXXX") || { printf '[aidc] error: cannot write in %s\n' "$dir" >&2; return 1; }
    if "aidc_sync_stignore_${kind}" > "$tmp" && chmod 0644 "$tmp" && mv -f -- "$tmp" "${dir}/.stignore"; then
        return 0
    fi
    rm -f -- "$tmp"
    printf '[aidc] error: cannot write %s/.stignore\n' "$dir" >&2
    return 1
}

# aidc_claude_encode <path>: the name Claude Code gives a path's history folder (every character
# outside [A-Za-z0-9] a dash).
aidc_claude_encode() {
    printf '%s' "$1" | LC_ALL=C sed 's/[^a-zA-Z0-9]/-/g'
}

# _aidc_sync_is_prefix <short> <long>: 0 when <long> begins with every byte of <short>.
_aidc_sync_is_prefix() {
    local n
    n=$(wc -c < "$1" | tr -d ' ') || return 1
    head -c "$n" -- "$2" | cmp -s -- - "$1"
}

# _aidc_sync_merge_dir <src> <dst>: every file of <src> into <dst>, losing none of either: one
# <dst> lacks is moved; an identical one dropped; where one is the start of the other (an
# append-only transcript seen at two times) the longer is kept; MEMORY.md (an index, one entry a
# line) stays as <dst> has it, with <src>'s lines that <dst> lacks added after; a lease keeps the newer; anything
# else that differs is kept beside <dst>'s under Syncthing's own conflict name, so one sweep
# finds both kinds. Symlinks are dropped (aidc_sync_strip_links would remove them next). <src>
# is removed when it ends up empty. Returns 1 when something of <src> could not be merged
# (it stays in <src>). AIDC_SYNC_MERGE_STAMP, when set, is the conflict name's date and time.
_aidc_sync_merge_dir() {
    local src="$1" dst="$2" f rel d base stem ext tmp stamp rc=0
    stamp="${AIDC_SYNC_MERGE_STAMP:-$(date +%Y%m%d-%H%M%S)}"
    while IFS= read -r -d '' f; do
        rel="${f#"$src"/}" d="${dst}/${rel}"
        if [ -L "$f" ]; then rm -f -- "$f"; continue; fi
        mkdir -p -- "$(dirname -- "$d")" || { rc=1; continue; }
        if [ ! -e "$d" ] && [ ! -L "$d" ]; then
            mv -- "$f" "$d" || rc=1
        elif [ ! -f "$d" ] || [ -L "$d" ]; then
            rc=1
        elif cmp -s -- "$f" "$d"; then
            rm -f -- "$f"
        elif _aidc_sync_is_prefix "$f" "$d"; then
            rm -f -- "$f"
        elif _aidc_sync_is_prefix "$d" "$f"; then
            mv -f -- "$f" "$d" || rc=1
        else
            base=$(basename -- "$rel")
            case "$base" in
                MEMORY.md)
                    tmp=$(mktemp "${d}.XXXXXX") || { rc=1; continue; }
                    if awk 'NR == FNR { seen[$0] = 1; print; next } NF && !seen[$0]++' "$d" "$f" > "$tmp" && mv -f -- "$tmp" "$d"; then rm -f -- "$f"
                    else rm -f -- "$tmp"; rc=1; fi ;;
                *.aidc-lease)
                    if [ "$f" -nt "$d" ]; then mv -f -- "$f" "$d" || rc=1; else rm -f -- "$f"; fi ;;
                *)
                    case "$base" in
                        ?*.*) stem="${base%.*}" ext=".${base##*.}" ;;
                        *) stem="$base" ext="" ;;
                    esac
                    tmp="$(dirname -- "$d")/${stem}.sync-conflict-${stamp}-aidc${ext}"
                    if [ -e "$tmp" ]; then rc=1; else mv -- "$f" "$tmp" || rc=1; fi ;;
            esac
        fi
    done < <(find "$src" \( -type f -o -type l \) -print0 2>/dev/null)
    find "$src" -depth -type d -exec rmdir -- {} \; 2>/dev/null
    [ ! -e "$src" ] || rc=1
    return "$rc"
}

# aidc_sync_reconcile <projects-dir> <this-home> <linux-home>: on a machine whose home is not
# the cluster's (a Mac's /Users/<name>), history is kept under the Linux name, which is what is
# synced: each <linux-home>-named folder gets an alias, a symlink named for this home, so
# Claude here appends to the same transcripts and finds the same memory; a folder Claude made
# here under this home's name is moved to the Linux name and aliased, or, when another machine
# already brought that Linux name here, merged into it (_aidc_sync_merge_dir: nothing of either
# is lost) and aliased. Dangling aliases are removed. Prints one line per change.
aidc_sync_reconcile() {
    local projects="$1" here linux d name rest target alias
    here=$(aidc_claude_encode "$2") linux=$(aidc_claude_encode "$3")
    [ -d "$projects" ] || return 0
    [ "$here" != "$linux" ] || return 0
    for d in "$projects"/"$here" "$projects"/"$here"-*; do
        [ -e "$d" ] || [ -L "$d" ] || continue
        name=$(basename -- "$d") rest="${name#"$here"}"
        target="${projects}/${linux}${rest}"
        if [ -L "$d" ]; then
            [ -e "$d" ] || { rm -f -- "$d" && printf 'removed the alias %s (its folder is gone)\n' "$name"; }
            continue
        fi
        [ -d "$d" ] || continue
        if [ -d "$target" ] && [ ! -L "$target" ]; then
            if _aidc_sync_merge_dir "$d" "$target" && ln -s -- "${linux}${rest}" "$d"; then
                printf 'merged %s into %s (synced), with an alias\n' "$name" "${linux}${rest}"
            else
                printf 'could not finish merging %s into %s: what is left in %s was not moved (nothing was deleted)\n' "$name" "${linux}${rest}" "$name" >&2
            fi
            continue
        fi
        if [ -e "$target" ] || [ -L "$target" ]; then
            printf 'left %s as it is: %s exists and is not a folder\n' "$name" "${linux}${rest}" >&2
            continue
        fi
        mv -- "$d" "$target" && ln -s -- "${linux}${rest}" "$d" \
            && printf 'moved %s to %s (synced), with an alias\n' "$name" "${linux}${rest}"
    done
    for d in "$projects"/"$linux" "$projects"/"$linux"-*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        name=$(basename -- "$d") rest="${name#"$linux"}"
        alias="${projects}/${here}${rest}"
        [ -e "$alias" ] || [ -L "$alias" ] && continue
        ln -s -- "$name" "$alias" && printf 'aliased %s as %s\n' "$name" "${here}${rest}"
    done
}

# aidc_sync_strip_links <projects-dir>: symlinks inside the conversations' folders removed (a
# synced symlink points at whatever its path is on the receiving machine: #35). The aliases
# at the top of projects/ are not inside a folder and stay.
aidc_sync_strip_links() {
    [ -d "$1" ] || return 0
    find "$1" -mindepth 2 -type l -print -delete 2>/dev/null | sed 's/^/removed a synced symlink: /'
}

# _aidc_sync_prune_emit <session-dir-or-file>...: "<KB><TAB><path>" for each that exists.
_aidc_sync_prune_emit() {
    local p
    for p in "$@"; do
        [ -e "$p" ] || continue
        printf '%s\t%s\n' "$(du -sk -- "$p" 2>/dev/null | cut -f1)" "$p"
    done
}

# aidc_sync_prune_list <projects-dir> <minutes> <project-text> <logs-only 0|1> <now-s>: what
# `aidc sync prune` would remove, "<KB><TAB><path>" a line: each conversation not written to for
# <minutes> (its transcript <id>.jsonl, its folder <id>/ of subagent logs and saved tool output,
# its lease), in the history folders whose name contains <project-text> ("" for all). With
# <logs-only> 1, only <id>/subagents and <id>/tool-results, the transcript kept. A conversation
# is left when anything under its folder was written since, or a machine holds its lease (it is
# open there). A folder <id>/ whose transcript is already gone is treated the same way. Memory
# (memory/) is never listed, nor anything reached through a Mac's alias (the folder is listed
# once, under its own name).
aidc_sync_prune_list() {
    local projects="$1" mins="$2" text="$3" logs="$4" now="$5" t dir id until
    [ -d "$projects" ] || return 0
    while IFS= read -r -d '' t; do
        dir=$(dirname -- "$t")
        case "$t" in
            *.jsonl) id=$(basename -- "$t" .jsonl) ;;
            *) id=$(basename -- "$t")
               case "$id" in ????????-????-????-????-????????????) ;; *) continue ;; esac
               [ ! -e "${dir}/${id}.jsonl" ] || continue ;;
        esac
        case "$(basename -- "$dir")" in *"$text"*) ;; *) continue ;; esac
        if [ -f "${dir}/${id}.aidc-lease" ]; then
            # A lease that cannot be read is taken as held: leaving a conversation costs disk,
            # removing one in use costs the conversation, here and on every machine.
            until=$(jq -r '.until_s // 0 | floor' "${dir}/${id}.aidc-lease" 2>/dev/null) || continue
            [ "${until:-0}" -le "$now" ] 2>/dev/null || continue
        fi
        if [ -d "${dir}/${id}" ] && [ -n "$(find "${dir}/${id}" -type f -mmin "-${mins}" 2>/dev/null | head -n1)" ]; then
            continue
        fi
        if [ "$logs" = 1 ]; then
            _aidc_sync_prune_emit "${dir}/${id}/subagents" "${dir}/${id}/tool-results"
        else
            _aidc_sync_prune_emit "${dir}/${id}.jsonl" "${dir}/${id}" "${dir}/${id}.aidc-lease"
        fi
    done < <(find "$projects" -mindepth 2 -maxdepth 2 \( -type f -name '*.jsonl' -mmin "+${mins}" -o -type d \) -print0 2>/dev/null)
}

# The stable commands aidc's hooks on a machine run: the `aidc` on PATH, never a versioned
# install path (an update or a prune would leave a hook naming a folder that is gone). An entry
# that names one of these, or an older install path of either, is aidc's own: a re-run
# replaces it rather than adding another.
AIDC_SYNC_LEASE_HOOK="aidc sync lease-hook"
AIDC_SYNC_RECONCILE_HOOK="aidc sync reconcile --hook"
AIDC_SYNC_HOOK_MARK='claude-lease[.]sh|aidc sync (lease-hook|reconcile)'

# aidc_sync_settings_hooks <settings.json> <claude dir>: what the hooks of a machine's Claude
# settings (aidc's own aside) need to run in a cluster session, one a line, tab-separated:
#   file <TAB> <event> <TAB> <path under the Claude dir>
#        a script the shared folder carries, named by a hook that can run
#   bad  <TAB> <event> <TAB> <group> <TAB> <hook> <TAB> <why> <TAB> <command>
#        a hook that cannot run there: where it is (the index of its group under the event and
#        of the hook in the group, which is what names it; the command is for a person to read,
#        its tabs and line ends made blanks)
# A hook's command is run in the session as it is written. A word of it that names a file under
# this machine's Claude dir runs there only when the file is one the shared folder carries (its
# names, AIDC_SYNC_SHARED_NAMES) and is here to be carried; a word that names anything else under
# a home directory (this machine's own, wherever it is, or any /Users or /home path) names this
# machine. Nothing else is checked: a program outside a home directory, or one found on this
# machine's PATH, is taken to be in the session too. A hook that cannot run fails every call it
# guards (seen 2026-12-14: a PreToolUse hook whose script was not in the cluster stopped every
# Bash call of a session). Words are split on blanks, quotes around a word dropped: a path with
# a blank in it is not seen, and is left to run or fail as written.
aidc_sync_settings_hooks() {
    local f="$1" src="$2" home event gi hi cmd word rel first why n ok files
    [ -f "$f" ] || return 0
    home="${src%/.claude}"
    while IFS=$'\t' read -r event gi hi cmd; do
        [ -n "$cmd" ] || continue
        why="" files=""
        # shellcheck disable=SC2086  # split into words on purpose
        set -f; set -- $cmd; set +f
        for word in "$@"; do
            word="${word#[\"\']}"; word="${word%[\"\';]}"; word="${word%[\"\']}"
            rel=""
            # shellcheck disable=SC2016,SC2088  # the literal ~ and $HOME a settings file holds
            case "$word" in
                '~/.claude'|'$HOME/.claude'|'${HOME}/.claude'|"$src") continue ;;   # the session has its own
                '~/.claude/'*) rel="${word#\~/.claude/}" ;;
                '$HOME/.claude/'*) rel="${word#\$HOME/.claude/}" ;;
                '${HOME}/.claude/'*) rel="${word#\$\{HOME\}/.claude/}" ;;
                "${src}/"*) rel="${word#"${src}/"}" ;;
                '~/'*|'$HOME/'*|'${HOME}/'*|"${home}/"*|/Users/*|/home/*)
                    why="it names ${word}, which is on this machine only"; break ;;
                *) continue ;;
            esac
            first="${rel%%/*}" ok=0
            for n in $AIDC_SYNC_SHARED_NAMES; do [ "$n" = "$first" ] && ok=1; done
            if [ "$ok" = 0 ]; then
                why="it names ${word}, which is not synced to the cluster (of ~/.claude, only: ${AIDC_SYNC_SHARED_NAMES})"; break
            elif [ ! -e "${src}/${rel}" ]; then
                why="it names ${word}, which is not here"; break
            fi
            files="${files}file"$'\t'"${event}"$'\t'"${rel}"$'\n'
        done
        if [ -n "$why" ]; then
            printf 'bad\t%s\t%s\t%s\t%s\t%s\n' "$event" "$gi" "$hi" "$why" "$cmd"
        else
            printf '%s' "$files"
        fi
    done < <(jq -r --arg mark "$AIDC_SYNC_HOOK_MARK" '
        (.hooks // {}) | select(type == "object") | to_entries[] | .key as $e
        | .value | arrays | to_entries[] | .key as $gi
        | .value.hooks? | arrays | to_entries[] | .key as $hi
        | (.value.command? // "") | select(type == "string" and length > 0)
        | select(test($mark) | not) | "\($e)\t\($gi)\t\($hi)\t\(gsub("[\t\n\r]"; " "))"' "$f" 2>/dev/null)
}

# aidc_sync_settings_template <settings.json> <claude dir> [<hooks to leave out>]: the settings a
# cluster session starts from: this machine's, without the hooks `aidc sync setup --hooks` added
# (they name this machine, and a cluster session runs its own from its managed settings),
# without the hooks to leave out (a JSON array of [<event>, <group>, <hook>], as
# aidc_sync_settings_hooks places them: by where a hook is, never by its text), and with this
# machine's Claude dir written as ~/.claude in the rest (the session's own, where the shared
# folder's names are linked). Fails, saying so, when the file is not JSON.
aidc_sync_settings_template() {
    local f="$1" src="$2" out="${3:-[]}"
    jq --arg mark "$AIDC_SYNC_HOOK_MARK" --arg src "${src}/" --argjson out "$out" '
        if (.hooks | type) == "object" then
            .hooks |= (with_entries(.key as $e | .value |= (
                           if type == "array" then
                               [to_entries[] | .key as $gi | .value
                                | if (.hooks? | type) == "array" then
                                      .hooks |= [to_entries[] | .key as $hi | .value
                                                 | select((.command? | type) != "string"
                                                          or ((.command | test($mark))
                                                              or any($out[]; . == [$e, $gi, $hi]) | not))
                                                 | if (.command? | type) == "string"
                                                   then .command |= (split($src) | join("~/.claude/")) else . end]
                                  else . end
                                | select((.hooks? | type) != "array" or (.hooks | length) > 0)]
                           else . end))
                       | with_entries(select((.value | type) != "array" or (.value | length) > 0)))
            | if .hooks == {} then del(.hooks) else . end
        else . end' "$f" || { printf '[aidc] error: %s is not JSON\n' "$f" >&2; return 1; }
}

# aidc_sync_install_hooks <settings.json> <lease|reconcile>: aidc's hook added to a machine's own
# Claude settings, keeping everything else there: the lease at SessionStart, UserPromptSubmit,
# PostToolUse (a long turn keeps it), Stop and SessionEnd; the reconciler at SessionStart. Any
# earlier entry of aidc's for the same events is replaced. Returns 1, saying why on stderr.
aidc_sync_install_hooks() {
    local f="$1" kind="$2" cur new tmp cmd events
    case "$kind" in
        lease) cmd="$AIDC_SYNC_LEASE_HOOK"; events='["SessionStart","UserPromptSubmit","PostToolUse","Stop","SessionEnd"]' ;;
        reconcile) cmd="$AIDC_SYNC_RECONCILE_HOOK"; events='["SessionStart"]' ;;
        *) printf '[aidc] error: no hook %s\n' "$kind" >&2; return 1 ;;
    esac
    cur='{}'
    if [ -f "$f" ]; then
        cur=$(jq -c 'if type == "object" then . else error("not an object") end' "$f" 2>/dev/null) \
            || { printf '[aidc] error: %s is not a JSON object: nothing changed\n' "$f" >&2; return 1; }
    fi
    new=$(printf '%s' "$cur" | jq --arg cmd "$cmd" --arg kind "$kind" --arg mark "$AIDC_SYNC_HOOK_MARK" --argjson events "$events" '
        def ours: any(.hooks[]?; (.command // "") | test($mark)
                      and (if $kind == "lease" then test("reconcile") | not else test("reconcile") end));
        reduce $events[] as $e (.;
            .hooks[$e] = ([(.hooks[$e] // [])[] | select(ours | not)]
                          + [{hooks: [{type: "command", command: $cmd}]}]))') \
        || { printf '[aidc] error: cannot add the hooks to %s\n' "$f" >&2; return 1; }
    mkdir -p -- "$(dirname -- "$f")" || return 1
    tmp=$(mktemp "$(dirname -- "$f")/.settings.json.XXXXXX") || return 1
    if printf '%s\n' "$new" > "$tmp" && mv -f -- "$tmp" "$f"; then
        return 0
    fi
    rm -f -- "$tmp"
    printf '[aidc] error: cannot write %s\n' "$f" >&2
    return 1
}
