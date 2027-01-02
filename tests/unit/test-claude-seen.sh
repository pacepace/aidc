#!/usr/bin/env bash
# lib/claude-seen.sh: a session's container whose Claude has no login, in `aidc list` and `aidc status`. The
# screens are Claude Code's own (mcp/tests/fixtures/screens); docker is a stub.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/claude-seen-$$"
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.claude"
PASS=0 FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }
export AIDC_SCRIPTS="$AIDC_ROOT/scripts" HOME="$SCRATCH/home" SHOWN="$SCRATCH/shown"; unset CLAUDE_CONFIG_DIR
# The session's user has this HOME, and a tmux that shows $SHOWN.
printf '#!/bin/sh\ncat "$SHOWN"\n' > "$SCRATCH/bin/tmux"
cat > "$SCRATCH/bin/docker" <<'STUB_SEEN'
#!/bin/sh
case "$*" in
    ps*aidc.role=dev*) printf 'aidc-demo-dev\tUp 2 hours\n' ;;
    "exec -u vscode aidc-demo-dev "*) shift 4; exec "$@" ;;
    *State.Status*) echo running ;;
esac
exit 0
STUB_SEEN
chmod +x "$SCRATCH/bin/"*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
# shellcheck source=../../scripts/lib/claude-seen.sh
. "$AIDC_SCRIPTS/lib/claude-seen.sh"
shows() { cp "$AIDC_ROOT/mcp/tests/fixtures/screens/claude-2.1.$1.ansi" "$SHOWN"; }
seen() { aidc_claude_login docker exec -u vscode aidc-demo-dev; }
row() { AIDC_LIST_ROWS=1 bash "$AIDC_SCRIPTS/cmd-list.sh" | cut -d'|' -f2; }

shows 27x-idle-empty; eq "logged in: nothing to say" "" "$(seen)"; eq "...it runs" "running" "$(row)"
shows 358-not-logged-in; eq "no login" "not logged in" "$(seen)"; eq "...in aidc list" "not logged in" "$(row)"
eq "...in aidc status, with what to do" "claude:     not logged in: open it and type /login, aidc attach demo" "$(bash "$AIDC_SCRIPTS/cmd-status.sh" demo 2>/dev/null | grep '^claude:')"
echo '{"claudeAiOauth":{}}' > "$HOME/.claude/.credentials.json"; eq "one that came since counts" "" "$(seen)"; rm "$HOME/.claude/.credentials.json"
shows 358-login-ended; eq "one that ended" "login ended" "$(seen)"; eq "...in aidc list" "login ended" "$(row)"
: > "$SHOWN"; eq "a screen that cannot be read says nothing" "" "$(seen)"
eq "nor does a session that does not answer" "" "$(aidc_claude_login false)"

echo; echo "claude seen: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
