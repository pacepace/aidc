#!/usr/bin/env bash
# on.sh <connection> <command> [args]: aidc_on (lib/connections.sh), for a caller that is not a shell.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/connections.sh
. "$AIDC_SCRIPTS/lib/connections.sh"
aidc_on_exec "$@"
