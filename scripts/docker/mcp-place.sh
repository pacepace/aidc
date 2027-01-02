#!/usr/bin/env bash
# mcp-place.sh <question>: what scripts/mcp_connect.py and scripts/messages.py ask of the Docker server.
#   ask <args>       runs the server's own `aidc_mcp.places` with them, in its container
#   messages <args>  runs its `aidc messages` with them (scripts/messages.py)
#   address <host>   "<name> <address>" the server reaches a machine at, "" for this one
#   open|close ...   nothing: a container reaches whatever this machine does
set -euo pipefail
# shellcheck source=../lib/common.sh
. "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/lib/common.sh"
# shellcheck source=../lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
running() {
    [ "$(docker inspect -f '{{.State.Running}}' aidc-mcp 2>/dev/null)" = true ] || { err "aidc's server is not running on Docker here"; exit 7; }
}
case "${1:-}" in
    ask)
        shift; running
        exec docker exec -i aidc-mcp python -m aidc_mcp.places "$@" ;;
    messages)
        shift; running
        exec docker exec aidc-mcp /aidc/scripts/aidc messages "$@" </dev/null ;;
    address)
        # A container's own way to the machine it is on (aidc mcp start gives it the name).
        [ -n "${2:-}" ] || { echo "host.docker.internal host.docker.internal"; exit 0; }
        ip=$(aidc_egress_resolve "$2" 2>/dev/null || true); ip=${ip%%$'\n'*}
        printf '%s %s\n' "$2" "${ip:-$2}" ;;
    open|close) ;;
    *) exit 2 ;;
esac
