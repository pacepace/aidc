#!/usr/bin/env bash
# messaging.sh <session> <args>: the messaging client in a session of this machine's Docker (scripts/messages.py).
#   --way <host:port>     its way to the service, then prints which:
#                           direct  a relay (NET-15) under the service's own name. It needs no proxy
#                           proxy   the session's own proxy. An IPv4 address has no name a relay could answer to, and
#                                   the service refuses a call that names another address than its own
#   --no-way <host:port>  takes away the relay --way made, and never one a person made
#   --hooks               prints "no" when a Claude runs in it that was started without the messaging client's hooks and tools
#   anything else         the messaging client itself, with what is on stdin
# Exit 7: no session there can reach the service at the address that is set; what to set instead is said.
# 6: no such session. 5: it was made by an aidc too old for messages as they are now. 75 is the messaging client's own: later it may work.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=../lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=../lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
# shellcheck source=../lib/messages.sh
. "$AIDC_SCRIPTS/lib/messages.sh"
name="${1:?a session}"; shift
docker info >/dev/null 2>&1 || { err "Docker does not answer"; exit 1; }
docker_has_dev_container "$name" || exit 6
dev=$(container_name "$name" dev)
case "${1:-}" in
    --way)
        # test -x, not the shell's own word for it: a container that is stopped is not one without it.
        docker exec "$dev" true </dev/null >/dev/null 2>&1 || { err "${name} does not run"; exit 1; }
        docker exec "$dev" test -x /usr/local/bin/3tears-agent-messaging </dev/null || exit 5
        # A Docker session's proxy reaches whatever this machine does.
        ! aidc_egress_is_ipv4 "${2%:*}" || { echo proxy; exit 0; }
        AIDC_EGRESS_FOR=messages bash "$AIDC_SCRIPTS/cmd-egress.sh" "$name" add "$2" </dev/null >&2 || exit 1
        echo direct ;;
    --no-way)
        ! aidc_egress_is_ipv4 "${2%:*}" || exit 0
        AIDC_EGRESS_FOR=messages exec bash "$AIDC_SCRIPTS/cmd-egress.sh" "$name" rm "$2" </dev/null ;;
    --hooks) exec docker exec "$dev" sh -c "$AIDC_MESSAGES_HOOKS" </dev/null ;;
    *) exec docker exec -i -u vscode -e HOME=/home/vscode "$dev" 3tears-agent-messaging "$@" ;;
esac
