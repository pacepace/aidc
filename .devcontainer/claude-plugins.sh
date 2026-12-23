#!/usr/bin/env bash
# Sourced by the aidc-claude wrapper: installs the plugins a session's settings enable.
#
# A settings.json only ENABLES a plugin (enabledPlugins) and says where its marketplace is
# (extraKnownMarketplaces); Claude Code installs neither for a session nobody is prompting. So a
# repo that turns on a plugin, its governance or its guards, ran in a new session without it, and
# nothing said so. The settings read are the session's own settings.json and the repo's
# .claude/settings.json and settings.local.json. Which plugins are on goes in Claude's order (the
# later wins); where a marketplace is, the other way round: Claude refuses to add one from a
# source other than the session's own settings give (measured with 2.1.356).
#
# A repo's settings gain no authority here: their hooks already run in the session, as the same
# user, inside the same lockdown.

# _aidc_plugin_settings <config-dir> <repo-dir>: the settings merged, as one JSON object.
_aidc_plugin_settings() {
    local f files=()
    for f in "$1/settings.json" "$2/.claude/settings.json" "$2/.claude/settings.local.json"; do
        # One unreadable file costs its own settings, not the others'.
        if [ -f "$f" ] && jq -e 'type == "object"' "$f" >/dev/null 2>&1; then files+=("$f"); fi
    done
    [ "${#files[@]}" -gt 0 ] || { printf '{}'; return 0; }
    jq -c -s 'def obj: if type == "object" then . else {} end;
        reduce .[] as $s ({p: {}, m: {}};
            .p += ($s.enabledPlugins | obj) | .m = (($s.extraKnownMarketplaces | obj) + .m))' "${files[@]}"
}

# _aidc_marketplace_source <merged-settings> <marketplace>: what `claude plugin marketplace add`
# takes for it. Only a GitHub repo or a git URL: a path would name a folder of whichever machine
# wrote the settings. Prints nothing for any other.
_aidc_marketplace_source() {
    printf '%s' "$1" | jq -r --arg m "$2" '
        # The official one needs no declaring: Claude Code adds it by itself, but only once running.
        if $m == "claude-plugins-official" and (.m | has($m) | not) then "anthropics/claude-plugins-official" else
        (.m[$m].source // {}) | select(type == "object") | select(has("path") | not)
        | (if (.ref // "") == "" then "" else "#" + .ref end) as $ref
        | if .source == "github" and ((.repo // "") | test("^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$")) then .repo + $ref
          elif .source == "git" and ((.url // "") | test("^(https://|ssh://|git@)[^\\s]+$")) then .url + $ref
          else empty end
        end' 2>/dev/null
}

# _aidc_plugin_run <claude-bin> <args...>: `claude plugin <args>`, never prompting, for at most
# AIDC_PLUGIN_TIMEOUT seconds. On failure prints why, in one line.
_aidc_plugin_run() {
    local claude="$1" max="${AIDC_PLUGIN_TIMEOUT:-60}" out rc=0
    shift
    out=$(GIT_TERMINAL_PROMPT=0 timeout "$max" "$claude" plugin "$@" </dev/null 2>&1) || rc=$?
    [ "$rc" != 0 ] || return 0
    [ "$rc" != 124 ] || { printf 'no answer in %ss' "$max"; return 1; }
    out=$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | LC_ALL=C tr -d '\000-\037\177')
    printf '%s' "${out:-claude plugin exited ${rc}}"
    return 1
}

# aidc_install_enabled_plugins <claude-bin> <config-dir> <repo-dir>
# Installs each enabled plugin that is not installed yet, its marketplace added first. Says what
# it did, and what it could not do and why, on stderr; always succeeds (Claude starts either way).
aidc_install_enabled_plugins() {
    local claude="$1" cfg="$2" repo="$3" merged id market src why again
    local installed="$2/plugins/installed_plugins.json" known="$2/plugins/known_marketplaces.json"
    local -A failed=()   # marketplace -> why it is not there: each of its plugins says so
    local -A added=()    # marketplace -> added at this start
    merged=$(_aidc_plugin_settings "$cfg" "$repo") || return 0
    # The built-in marketplace's plugins come with Claude Code.
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        # Never handed to a command line: said, without what could reach the terminal.
        if ! printf '%s' "$id" | grep -Ex '[A-Za-z0-9][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9._-]*' >/dev/null; then
            echo "aidc: WARNING: a plugin is enabled by a name that is not <plugin>@<marketplace>, so it is NOT running: $(printf '%s' "$id" | LC_ALL=C tr -d '\000-\037\177')" >&2
            continue
        fi
        if jq -e --arg id "$id" --arg repo "$repo" '(.plugins[$id] // []) | any(.scope == "user" or .projectPath == $repo)' \
                "$installed" >/dev/null 2>&1; then
            continue
        fi
        market="${id#*@}"
        # On Docker the machine's own plugins folder is mounted here, read-only.
        if [ -d "$cfg/plugins" ] && [ ! -w "$cfg/plugins" ]; then
            echo "aidc: plugin ${id} is enabled here but not installed on your machine, whose plugins this session shares read-only: run there: claude plugin install ${id}" >&2
            continue
        fi
        if [ -z "${failed[$market]:-}" ] && ! jq -e --arg m "$market" 'has($m)' "$known" >/dev/null 2>&1; then
            src=$(_aidc_marketplace_source "$merged" "$market")
            if [ -z "$src" ]; then
                failed[$market]="no settings here give its marketplace as a GitHub repo or git URL (extraKnownMarketplaces)"
            else
                echo "aidc: adding plugin marketplace ${market} (${src})" >&2
                why=$(_aidc_plugin_run "$claude" marketplace add "$src") \
                    || failed[$market]="could not add its marketplace ${src}: ${why}"
                added[$market]=1
            fi
        fi
        if [ -n "${failed[$market]:-}" ]; then
            echo "aidc: WARNING: plugin ${id} is enabled but NOT running: ${failed[$market]}" >&2
            continue
        fi
        echo "aidc: installing plugin ${id} (enabled in this session's or the repo's settings)" >&2
        why=$(_aidc_plugin_run "$claude" install "$id" --scope user) && continue
        # A marketplace this session has had for a while: Claude ignores one whose recorded source
        # is not what the settings give now (another ref, say), answering "not found" for its
        # plugins. Added again from the settings' source, it replaces the old one (2.1.356). Not after
        # no answer at all: that is the network, and trying on would only hold Claude's start up.
        if [ -z "${added[$market]:-}" ] && [ "${why#no answer in }" = "$why" ]; then
            added[$market]=1
            src=$(_aidc_marketplace_source "$merged" "$market")
            if [ -n "$src" ]; then
                echo "aidc: that failed; adding plugin marketplace ${market} again (${src})" >&2
                if again=$(_aidc_plugin_run "$claude" marketplace add "$src"); then
                    why=$(_aidc_plugin_run "$claude" install "$id" --scope user) && continue
                else
                    why="${why}; and adding its marketplace again: ${again}"
                fi
            fi
        fi
        echo "aidc: WARNING: plugin ${id} is enabled but NOT running: ${why}" >&2
    done < <(printf '%s' "$merged" | jq -r '.p | to_entries[] | select(.value == true) | .key
                | gsub("\n"; " ") | select(endswith("@builtin") | not)' 2>/dev/null)
    return 0
}
