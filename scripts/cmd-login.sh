#!/usr/bin/env bash
# desc: Log in wherever a login is missing or ended: clusters, GitHub, Claude accounts.
#
# Usage: aidc login [<connection>] [--check]      (scripts/login.py)

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
command -v python3 >/dev/null 2>&1 || { echo "[aidc] error: python3 is needed for aidc login, and is not on your PATH" >&2; exit 1; }
exec python3 -B "$AIDC_SCRIPTS/login.py" ${AIDC_CONNECTION:+"$AIDC_CONNECTION"} "$@"
