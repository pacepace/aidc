#!/usr/bin/env bash
# desc: The places your sessions run: add one, list them, choose the default.
#
# Usage: aidc connection <list|add|use|remove|log>      (scripts/connections.py)

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/connections.sh
. "$AIDC_SCRIPTS/lib/connections.sh"
case "${1:-}" in
    ""|help|-h|--help|add|list|use|remove|log) ;;
    *) printf '[aidc] error: unknown connection subcommand: %s (aidc connection --help)\n' "$1" >&2; exit 2 ;;
esac
_aidc_conn_py "$@"
