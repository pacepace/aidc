#!/usr/bin/env bash
# Sourced by the aidc-claude wrapper: installs the plugins a session's settings enable.
#
# A settings.json only ENABLES a plugin (enabledPlugins) and says where its marketplace is
# (extraKnownMarketplaces); Claude Code installs neither for a session nobody is prompting. So a
# repo that turns on a plugin, its governance or its guards, ran in a new session without it, and
# nothing said so. The settings read are the session's own settings.json and the repo's
# .claude/settings.json and settings.local.json, in Claude's order (the later wins).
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
            .p += ($s.enabledPlugins | obj) | .m += ($s.extraKnownMarketplaces | obj))' "${files[@]}"
}

# _aidc_marketplace_source <merged-settings> <marketplace>: what `claude plugin marketplace add`
# takes for it. Only a GitHub repo or a git URL: a path would name a folder of whichever machine
# wrote the settings. Prints nothing for any other.
_aidc_marketplace_source() {
    printf '%s' "$1" | jq -r --arg m "$2" '
        (.m[$m].source // {}) | select(type == "object") | select(has("path") | not)
        | (if (.ref // "") == "" then "" else "#" + .ref end) as $ref
        | if .source == "github" and ((.repo // "") | test("^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$")) then .repo + $ref
          elif .source == "git" and ((.url // "") | test("^(https://|ssh://|git@)[^\\s]+$")) then .url + $ref
          else empty end' 2>/dev/null
}

# aidc_install_enabled_plugins <claude-bin> <config-dir> <repo-dir>
# Installs each enabled plugin that is not installed yet, its marketplace added first. Says what
# it did, and what it could not do and why, on stderr; always succeeds (Claude starts either way).
aidc_install_enabled_plugins() {
    local claude="$1" cfg="$2" repo="$3" merged id market src out
    local installed="$2/plugins/installed_plugins.json" known="$2/plugins/known_marketplaces.json"
    local failed=" "
    merged=$(_aidc_plugin_settings "$cfg" "$repo") || return 0
    # The built-in marketplace's plugins come with Claude Code.
    while IFS= read -r id; do
        [ -n "$id" ] || continue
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
        case "$failed" in *" ${market} "*) continue ;; esac
        if ! jq -e --arg m "$market" 'has($m)' "$known" >/dev/null 2>&1; then
            src=$(_aidc_marketplace_source "$merged" "$market")
            if [ -z "$src" ]; then
                echo "aidc: plugin ${id} is enabled but not installed: no settings here give its marketplace as a GitHub repo or git URL (extraKnownMarketplaces)" >&2
                failed="${failed}${market} "
                continue
            fi
            echo "aidc: adding plugin marketplace ${market} (${src})" >&2
            if ! out=$(GIT_TERMINAL_PROMPT=0 timeout "${AIDC_PLUGIN_TIMEOUT:-60}" "$claude" plugin marketplace add "$src" </dev/null 2>&1); then
                echo "aidc: WARNING: could not add marketplace ${market}, so ${id} is NOT running: $(printf '%s' "$out" | tail -n 1)" >&2
                failed="${failed}${market} "
                continue
            fi
        fi
        if out=$(GIT_TERMINAL_PROMPT=0 timeout "${AIDC_PLUGIN_TIMEOUT:-60}" "$claude" plugin install "$id" --scope user </dev/null 2>&1); then
            echo "aidc: installed plugin ${id} (enabled in this session's or the repo's settings)" >&2
        else
            echo "aidc: WARNING: could not install plugin ${id}, so it is NOT running: $(printf '%s' "$out" | tail -n 1)" >&2
        fi
    done < <(printf '%s' "$merged" | jq -r '.p | to_entries[] | select(.value == true) | .key
                | select(test("^[A-Za-z0-9][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9._-]*$")) | select(endswith("@builtin") | not)' 2>/dev/null)
    return 0
}
