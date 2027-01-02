#!/usr/bin/env bash
# messaging.sh <session> <args>: the messaging client in a session on a cluster; docker/messaging.sh says what the
# arguments and the exit codes are. Here a session's proxy refuses private addresses, so an IPv4 address needs its relay
# too: with it, the proxy may go to that address and port (k8s/net.sh).
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=../lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
# shellcheck source=../lib/messages.sh
. "$AIDC_SCRIPTS/lib/messages.sh"
name="${1:?a session}"; shift
k8s_require || exit 1
ns=$(k8s_user_ns "$AIDC_K8S_USER")
found=$(k8s_get "$ns" statefulset "${name}-dev" -o name) || { err "the cluster did not answer (${found})"; exit 1; }
[ -n "$found" ] || exit 6
in_session() { k8s_kubectl -n "$ns" exec -i "${name}-dev-0" -c dev -- "$@"; }
case "${1:-}" in
    --way)
        in_session true </dev/null >/dev/null 2>&1 || { err "${name} does not run"; exit 1; }
        in_session test -x /usr/local/bin/3tears-agent-messaging </dev/null 2>/dev/null || exit 5
        # A relay may lead to this machine's other address. A call may not: the service takes only its own.
        if aidc_egress_is_ipv4 "${2%:*}"; then
            k8s_cluster_side_ip "${2%:*}"
            [ "$K8S_CLUSTER_SIDE" != moved ] || {
                err "no session on this cluster reaches the service at ${2%:*}: that is this machine, which the cluster reaches at ${K8S_CLUSTER_SIDE_IP}. Run the service under a name of this machine, or under ${K8S_CLUSTER_SIDE_IP}, and set that: aidc messages service <address>"
                exit 7; }
        fi
        AIDC_EGRESS_FOR=messages bash "$AIDC_SCRIPTS/k8s/session-egress.sh" "$name" add "$2" </dev/null >&2 || exit 1
        if aidc_egress_is_ipv4 "${2%:*}"; then echo proxy; else echo direct; fi ;;
    --no-way) AIDC_EGRESS_FOR=messages exec bash "$AIDC_SCRIPTS/k8s/session-egress.sh" "$name" rm "$2" </dev/null ;;
    --hooks) in_session sh -c "$AIDC_MESSAGES_HOOKS" </dev/null ;;
    # the pod's proxy settings with it: sudo drops them otherwise
    *) in_session sudo --preserve-env=HTTP_PROXY,HTTPS_PROXY,NO_PROXY,http_proxy,https_proxy,no_proxy -u vscode -H \
        env HOME=/home/vscode 3tears-agent-messaging "$@" ;;
esac
