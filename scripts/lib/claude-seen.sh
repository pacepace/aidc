# shellcheck shell=bash
# Whether Claude Code in a session has a login, as its screen shows it. Sourced; needs AIDC_SCRIPTS.
# The screen's one reader is mcp/src/claude_terminal, which aidc's server and `aidc send` use too.

# aidc_claude_login <command...>: what Claude shows of its login, where `<command...> sh -c ...` runs as the
# session's user: "not logged in", "login ended", or nothing (it has one, or nothing could be read).
aidc_claude_login() {
    command -v python3 >/dev/null 2>&1 || return 0
    # shellcheck disable=SC2016  # the session's shell expands these
    "$@" sh -c 'grep -qs claudeAiOauth "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json"; echo $?; tmux capture-pane -t main:claude -p -e -J' \
        </dev/null 2>/dev/null | python3 -B "$AIDC_SCRIPTS/claude_seen.py" 2>/dev/null || true
}
