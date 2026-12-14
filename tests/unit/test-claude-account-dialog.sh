#!/usr/bin/env bash
# Unit test: the images whose Claude continues a conversation under the account broker turn off
# Claude Code's stop before a conversation goes on under another account.
#
# The broker changes the account under a running session. Without the setting Claude Code refuses
# the next turn nobody typed ("This session belongs to another account, so nothing was sent") and
# the session waits for a person (seen live, 2026-12-14). The dev image runs the session's
# Claude; the git image runs the git agent, which continues its conversation.
#
# Static: reads the Dockerfiles. No Docker, so CI's no-daemon job runs it.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PASS=0
FAIL=0

echo "=== claude account dialog off ==="

# env_value <Dockerfile> <name>: the value the image's last ENV line gives the name ("" when none).
env_value() {
    sed -nE "s/^ENV[[:space:]]+${2}=([^[:space:]]+)[[:space:]]*\$/\\1/p" "$1" | tail -n1
}

for df in .devcontainer/Dockerfile gitctl/Dockerfile; do
    got=$(env_value "$AIDC_ROOT/$df" CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG)
    if [ "$got" = 1 ]; then
        echo "  PASS: $df sets CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $df sets CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1 (got '${got}')"; FAIL=$((FAIL + 1))
    fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
