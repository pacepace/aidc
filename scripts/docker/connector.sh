#!/usr/bin/env bash
# connector.sh <session> <args>: the messages connector in a session of this machine's Docker (scripts/messages.py).
#   --way <host:port>     its way to the service, a relay (NET-15), then prints "direct": it needs no proxy
#   --no-way <host:port>  takes that away
#   anything else         the connector itself, with what is on stdin
# Exit 4: no such session. 5: it was made by an aidc without messages.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=../lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
name="${1:?a session}"; shift
docker info >/dev/null 2>&1 || { err "Docker does not answer"; exit 1; }
docker_has_dev_container "$name" || exit 4
dev=$(container_name "$name" dev)
case "${1:-}" in
    --way)
        # test -x, not the shell's own word for it: a container that is stopped is not one without it.
        docker exec "$dev" true </dev/null >/dev/null 2>&1 || { err "${name} does not run"; exit 1; }
        docker exec "$dev" test -x /usr/local/bin/3tears-connector </dev/null || exit 5
        bash "$AIDC_SCRIPTS/cmd-egress.sh" "$name" add "$2" </dev/null >&2 || exit 1
        echo direct ;;
    --no-way) exec bash "$AIDC_SCRIPTS/cmd-egress.sh" "$name" rm "$2" </dev/null ;;
    *) exec docker exec -i -u vscode -e HOME=/home/vscode "$dev" 3tears-connector "$@" ;;
esac
