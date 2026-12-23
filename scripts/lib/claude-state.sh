#!/usr/bin/env bash
# Seed for the dev container's own ~/.claude.json. Sourced by cmd-create.sh on
# the host and by tests/unit/test-claude-state-seed.sh, so the test exercises the
# exact filter that ships.
#
# The container owns its Claude config directory (CLAUDE_CONFIG_DIR on the
# dev-home volume) and logs in on its own; nothing auth-related is shared with
# the host. What it still wants from the host's ~/.claude.json is the
# onboarding state (hasCompletedOnboarding, theme, output style, editor mode ...)
# so first launch goes straight to the login prompt, and the trust decision
# for THIS project so the workspace-trust dialog does not reappear.
#
# The container is the untrusted side, so the filter errs toward dropping:
#   - every top-level key that can carry a credential or a server definition
#     (the host account, an API key, the approved-API-key hashes, user-scope
#     MCP servers and their env), by name and by a name pattern that also
#     catches keys a later Claude Code adds;
#   - Claude's caches (feature flags, model costs), which a session fetches itself: two thirds of
#     the file, they took a cluster session's seed past the 256 KiB a kubectl apply can carry;
#   - every other project's entry, and from THIS project's entry everything but
#     its trust / onboarding / allowed-tools state (never its prompt history or
#     project-scope MCP servers).

# shellcheck source=config.sh
declare -F aidc_storage_dir >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/config.sh"

# Top-level keys dropped outright, plus a case-insensitive name pattern.
_AIDC_SEED_DROP_KEYS='["oauthAccount","primaryApiKey","customApiKeyResponses","mcpServers"]'
_AIDC_SEED_DROP_PATTERN='apikey|token|secret|credential|password|oauth|mcp|cache'
# Per-project keys kept for the mounted project (allowlist).
_AIDC_SEED_PROJECT_KEEP='["hasTrustDialogAccepted","hasCompletedProjectOnboarding","projectOnboardingSeenCount","allowedTools","ignorePatterns","dontCrawlDirectory"]'

# aidc_claude_state_seed <host-claude.json> <repo-path> <workspace-path>
# Prints the filtered JSON on stdout; exits non-zero if jq cannot parse the input.
aidc_claude_state_seed() {
    local src="$1" repo="$2" ws="$3"
    jq --arg repo "$repo" --arg ws "$ws" \
       --argjson drop "$_AIDC_SEED_DROP_KEYS" --arg pattern "$_AIDC_SEED_DROP_PATTERN" \
       --argjson keep "$_AIDC_SEED_PROJECT_KEEP" '
        with_entries(select(
            (.key as $k | $drop | index($k) | not)
            and (.key | test($pattern; "i") | not)))
        | .projects = ((.projects // {}) | with_entries(
            select(.key == $repo or .key == $ws or (.key | startswith($ws + "/")))
            | .value |= (if type == "object"
                         then with_entries(select(.key as $k | $keep | index($k)))
                         else {} end)))
    ' "$src"
}

# aidc_claude_state_rekey <from> <to>
# A seed (on stdin) with each project entry at <from>, or below it, moved to the same place
# under <to>. A cluster session sees the repo at another path than this machine does (a Mac's
# /Users/<name>/x is /home/<user>/x there), and Claude finds a project's entry by the path it
# runs in. Prints the result.
aidc_claude_state_rekey() {
    jq --arg from "$1" --arg to "$2" '
        .projects = ((.projects // {}) | with_entries(
            if .key == $from then .key = $to
            elif (.key | startswith($from + "/")) then .key = $to + (.key | ltrimstr($from))
            else . end))'
}

# aidc_claude_state_ready <folder>
# A ~/.claude.json (on stdin, a JSON object) with onboarding marked done and <folder> trusted,
# merged into what is there: the one writer of these first-launch keys. For a cluster session's
# first launch, which has no host state of its own to carry the dialogs' answers and starts in
# <folder> (owner ruling 2026-11-27, cluster sessions trust their start folder); and for each
# start of the git agent, which runs it from its image (gitctl/git-claude.sh; owner ruling
# 2026-11-27, the git agent trusts its own work folder on both backends). Prints the result;
# exits non-zero when jq cannot merge it.
aidc_claude_state_ready() {
    jq --arg dir "$1" '.hasCompletedOnboarding = true
        | .projects = (.projects // {})
        | .projects[$dir] = ((.projects[$dir] // {}) + {hasTrustDialogAccepted: true})'
}

# aidc_statusline_scripts <settings.json> <host-home>
# The status line's script, for the settings bridge. settings.json is mounted into
# the session, so its statusLine command runs there too, but a script it names under
# ~/.claude exists only on the host and the line shows nothing.
#
# settings.json is WRITABLE from inside a session, so nothing it names may choose a
# mount source: an agent could name ~/.claude/.credentials.json, another project's
# transcript, or a symlink planted in its rw-mounted memory dir. The only file ever
# bridged is the conventional ~/.claude/statusline-command.sh (the file Claude Code's
# own /statusline setup writes), and only as a regular, non-symlinked file under a
# ~/.claude that is no symlink but the one aidc storage move makes (CTR-13). Prints one line per script the command names
# under ~/.claude: "bridge statusline-command.sh" for that one, "skip <rel>" for
# anything else, so the caller can say why the line will stay empty.
aidc_statusline_scripts() {
    local settings="$1" home="$2" cmd token rel
    [ -f "$settings" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    cmd=$(jq -r '.statusLine.command // ""' "$settings" 2>/dev/null) || return 0
    [ -n "$cmd" ] || return 0
    for token in $cmd; do
        token="${token#\"}"; token="${token%\"}"; token="${token#\'}"; token="${token%\'}"
        token="${token%;}"; token="${token%|}"; token="${token%&}"
        # The patterns are the literal text a settings.json carries, not expansions
        # (a bare ~ or $HOME in a pattern would expand to THIS machine's home).
        # shellcheck disable=SC2016,SC2088
        case "$token" in
            '$HOME/.claude/'*)     rel="${token#'$HOME/.claude/'}" ;;
            '${HOME}/.claude/'*)   rel="${token#'${HOME}/.claude/'}" ;;
            '~/.claude/'*)         rel="${token#'~/.claude/'}" ;;
            "${home}/.claude/"*)   rel="${token#"${home}"/.claude/}" ;;
            *) continue ;;
        esac
        [ -n "$rel" ] || continue
        if [ "$rel" = "statusline-command.sh" ] \
                && { [ ! -L "${home}/.claude" ] || [ "$(readlink "${home}/.claude")" = "$(aidc_storage_dir)/claude" ]; } && [ -d "${home}/.claude" ] \
                && [ ! -L "${home}/.claude/${rel}" ] && [ -f "${home}/.claude/${rel}" ]; then
            printf 'bridge %s\n' "$rel"
        else
            printf 'skip %s\n' "$rel"
        fi
    done
    return 0
}

# aidc_conversation_spec <project-dir> <id|latest> <lease-script> <session>
# What `aidc create --conversation` hands the session: "<id>:<bytes>", the conversation and how
# long it is on this machine, so the session can tell its synced copy is whole
# (.devcontainer/claude-state-install.sh, aidc_take_named_conversation). Fails, saying why on
# stderr, for one this machine does not hold (a mistyped id; and with no length to compare, a
# half-synced copy would pass for whole) and for one whose lease says it is open somewhere now.
aidc_conversation_spec() {
    local dir="$1" id="$2" lease="$3" session="$4" f holder
    if [ "$id" = latest ]; then
        id=""
        # shellcheck disable=SC2012  # transcript names are Claude's session ids (no newlines)
        while IFS= read -r f; do
            # Not a copy Syncthing set aside (<id>.sync-conflict-...): no id Claude can resume.
            f=$(basename -- "$f" .jsonl)
            printf '%s' "$f" | grep -Ex '[A-Za-z0-9-]{1,80}' >/dev/null || continue
            grep -qsE '"type":"(user|assistant)"' "${dir}/${f}.jsonl" || continue
            id="$f"; break
        done < <(ls -t -- "$dir"/*.jsonl 2>/dev/null)
        [ -n "$id" ] || { echo "[aidc] --conversation latest: this machine has no conversation of this repo (${dir})" >&2; return 1; }
    fi
    printf '%s' "$id" | grep -Ex '[A-Za-z0-9-]{1,80}' >/dev/null \
        || { echo "[aidc] --conversation takes a conversation id (the name of its .jsonl file) or latest: ${id}" >&2; return 1; }
    [ -s "${dir}/${id}.jsonl" ] \
        || { echo "[aidc] conversation ${id} is not on this machine (${dir}): give the id of one of this repo's, or run this where it is" >&2; return 1; }
    # Asked under a name no machine has, so one open on this machine counts as open elsewhere.
    if ! holder=$(AIDC_LEASE_MACHINE="new/${session}" bash "$lease" free-id "$dir" "$id"); then
        echo "[aidc] conversation ${id} is open on ${holder}: exit Claude there first" >&2
        return 1
    fi
    printf '%s:%s' "$id" "$(wc -c < "${dir}/${id}.jsonl" | tr -d ' ')"
}
