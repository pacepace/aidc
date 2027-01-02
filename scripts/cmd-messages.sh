#!/usr/bin/env bash
# desc: Messages between your sessions, and with other people's.
#
# Usage: aidc messages [service|join|leave|check|let-in|take-out|...]      (scripts/messages.py)

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
command -v python3 >/dev/null 2>&1 || { echo "[aidc] error: python3 is needed for aidc messages, and is not on your PATH" >&2; exit 1; }
if [ -n "${AIDC_ACT_AS:-}" ]; then
    echo "[aidc] error: a session of ${AIDC_ACT_AS}'s is an agent of theirs, and you are signed in to messages as yourself: drop --user" >&2
    exit 2
fi
exec python3 -B "$AIDC_SCRIPTS/messages.py" "$@"
