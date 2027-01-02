#!/usr/bin/env bash
# connector.sh <session> <args>: the messages connector in a session on a cluster; docker/connector.sh says what the
# arguments and the exit codes are.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
name="${1:?a session}"; shift
k8s_require || exit 1
ns=$(k8s_user_ns "$AIDC_K8S_USER")
found=$(k8s_get "$ns" statefulset "${name}-dev" -o name) || { err "the cluster did not answer (${found})"; exit 1; }
[ -n "$found" ] || exit 4
in_session() { k8s_kubectl -n "$ns" exec -i "${name}-dev-0" -c dev -- "$@"; }
case "${1:-}" in
    --way)
        in_session true </dev/null >/dev/null 2>&1 || { err "${name} does not run"; exit 1; }
        in_session test -x /usr/local/bin/3tears-connector </dev/null 2>/dev/null || exit 5
        bash "$AIDC_SCRIPTS/k8s/session-egress.sh" "$name" add "$2" </dev/null >&2 || exit 1
        echo direct ;;
    --no-way) exec bash "$AIDC_SCRIPTS/k8s/session-egress.sh" "$name" rm "$2" </dev/null ;;
    *) in_session sudo -u vscode -H env HOME=/home/vscode 3tears-connector "$@" ;;
esac
