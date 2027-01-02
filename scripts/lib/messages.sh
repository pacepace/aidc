# shellcheck shell=bash
# Messages in sessions (docs/guide/messages.md), for the shell scripts: scripts/messages.py does the work. Sourced.
# Defines no die/err, and nothing here ever fails a caller: a session is made with or without messages.

# aidc_messages_set: whether a messaging service is set here, on this machine or in aidc's server.
aidc_messages_set() {
    [ -f "${HOME}/.config/aidc/synced/messages.yaml" ] \
        || { [ -n "${AIDC_CONNECTOR:-}" ] && [ -f "${AIDC_MCP_CONFIG_MOUNT:-/aidc-config}/synced/messages.yaml" ]; }
}

# aidc_messages_env: what a session's AIDC_MESSAGES is: 1 when its Claude is to have the connector's hooks and tools
# from its start, so that it can join later. Another aidc user's session gets nothing of this person's.
aidc_messages_env() { if aidc_messages_set && [ -z "${AIDC_ACT_AS:-}" ]; then echo 1; fi; }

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
