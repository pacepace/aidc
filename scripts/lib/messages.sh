# shellcheck shell=bash
# Messages in sessions (docs/guide/messages.md), for the shell scripts: scripts/messages.py does the work. Sourced.
# Defines no die/err, and nothing here ever fails a caller: a session is made with or without messages.

# aidc_messages_set: whether a messaging service is set here, on this machine or in aidc's server.
aidc_messages_set() {
    [ -f "${HOME}/.config/aidc/synced/messages.yaml" ] \
        || { [ -n "${AIDC_MESSAGING:-}" ] && [ -f "${AIDC_MCP_CONFIG_MOUNT:-/aidc-config}/synced/messages.yaml" ]; }
}

# aidc_messages_env: what a session's AIDC_MESSAGES is: 1 when its Claude is to have the messaging client's hooks and tools
# from its start, so that it can join later. Another aidc user's session gets nothing of this person's.
aidc_messages_env() { if aidc_messages_set && [ -z "${AIDC_ACT_AS:-}" ]; then echo 1; fi; }

# AIDC_MESSAGES_HOOKS: run with sh in a session's dev container, prints "no" when a Claude runs there without the
# messaging client's hooks and tools, as one does that was started before the session had them. Claude Code takes a plugin in
# at its start only. A headless run (-p) has none on purpose, and does not count.
# shellcheck disable=SC2016,SC2034  # the session's shell expands it; read by docker/messaging.sh and k8s/messaging.sh
AIDC_MESSAGES_HOOKS='
for p in /proc/[0-9]*; do
    [ -r "$p/cmdline" ] || continue
    said=$(tr "\0" "\n" 2>/dev/null < "$p/cmdline") || continue
    case "$(printf "%s\n" "$said" | head -n 1)" in claude|*/claude) ;; *) continue ;; esac
    printf "%s\n" "$said" | grep -qxe -p -e --print && continue
    printf "%s\n" "$said" | grep -qx /opt/aidc/messaging/plugin/3tears && exit 0
    found=1
done
[ -z "${found:-}" ] || echo no'

# aidc_compose_set_messages <file>: has a session's compose file say what aidc_messages_env does now, as
# proxy/compose.yaml.template has it, so that a session made before a service was set, or before messages were, comes
# back from aidc upgrade with the hooks and tools. In place, 0600. Returns 1 when the file is not one aidc renders.
aidc_compose_set_messages() {
    local file="$1" line tmp
    line="      AIDC_MESSAGES: \"$(aidc_messages_env)\""
    ! grep -qxF -- "$line" "$file" || return 0
    [ -n "$(aidc_messages_env)" ] || grep -q '^      AIDC_MESSAGES:' "$file" || return 0
    tmp=$(umask 0077; mktemp "${file}.XXXXXX") || return 1
    if ! LINE="$line" awk '
            /^      AIDC_MESSAGES:/ { next }
            { print }
            /^      AIDC_CLAUDE_RESUME:/ && !done { print ENVIRON["LINE"]; done = 1 }
            END { if (!done) exit 1 }' "$file" > "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    mv -f "$tmp" "$file"
}

# aidc_messages_created <session>: a session was just made here; it joins, now or later, and one line says so.
aidc_messages_created() {
    [ -n "$(aidc_messages_env)" ] || return 0
    command -v python3 >/dev/null 2>&1 || { printf '[aidc] messages: none in %s: python3 is not on your PATH\n' "$1" >&2; return 0; }
    python3 -B "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/messages.py" +created "$1" </dev/null || true
}

# aidc_messages_server_key: aidc's server, which makes sessions, has its own key to messages when a service is set.
aidc_messages_server_key() {
    [ -n "$(aidc_messages_env)" ] && command -v python3 >/dev/null 2>&1 || return 0
    python3 -B "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/messages.py" +server-key </dev/null || true
}

# aidc_messages_server_release <docker|k8s>: has aidc's server, which runs there, try again the sessions it made that
# could not join (docs/guide/messages.md), also those it had given up.
aidc_messages_server_release() {
    [ -n "$(aidc_messages_env)" ] || return 0
    bash "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/$1/mcp-place.sh" messages +release </dev/null >/dev/null 2>&1 || true
}

# aidc_messages_later: goes on with sessions that could not join yet, when there are any (a restart of the machine
# ends the process that does).
aidc_messages_later() {
    local f
    for f in "${AIDC_MESSAGES_WAITING:-${XDG_STATE_HOME:-${HOME}/.local/state}/aidc/messages/waiting}"/*.json; do
        [ -e "$f" ] || return 0
        python3 -B "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/messages.py" +start-later </dev/null >/dev/null 2>&1 || true
        return 0
    done
}
