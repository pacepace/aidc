#!/usr/bin/env bash
# mcp-place.sh <question>: what scripts/mcp_connect.py and scripts/messages.py ask of the user's server in a cluster.
#   ask <args>               runs the server's own `aidc_mcp.places` with them, in its pod
#   messages <args>          runs its `aidc messages` with them (scripts/messages.py)
#   address <host>           "- <ipv4>" the cluster reaches a machine at, "" for this one; the pod has no DNS
#   open <name> <ip> <port>  lets the server out to that address and port, and no other (NetworkPolicy
#                            aidc-mcp-place-<name>)
#   close <name>             takes that away
set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=../lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
k8s_require
ns=$(k8s_user_ns "$AIDC_K8S_USER")
running() {
    state=$(k8s_deployment_state "$ns" "$K8S_MCP_NAME") || die "cannot tell whether your MCP server runs: ${state}"
    [ "$state" = RUNNING ] || { err "your MCP server in the cluster is not running"; exit 7; }
}
case "${1:-}" in
    messages)
        shift; running
        k8s_kubectl -n "$ns" exec "deployment/${K8S_MCP_NAME}" -c mcp -- /aidc/scripts/aidc messages "$@" --on cluster </dev/null ;;
    ask)
        shift; running
        k8s_kubectl -n "$ns" exec -i "deployment/${K8S_MCP_NAME}" -c mcp -- python -m aidc_mcp.places "$@" ;;
    address)
        ip=127.0.0.1
        if [ -n "${2:-}" ]; then
            ip=$(aidc_egress_resolve "$2" 2>/dev/null || true); ip=${ip%%$'\n'*}
            aidc_egress_is_ipv4 "$ip" || die "$2 has no IPv4 address this machine can find: give one the cluster reaches, with --ssh"
        fi
        k8s_cluster_side_ip "$ip"
        case "$K8S_CLUSTER_SIDE_IP" in 127.*) die "cannot tell at which address the cluster reaches this machine: give it with --ssh" ;; esac
        printf -- '- %s\n' "$K8S_CLUSTER_SIDE_IP" ;;
    open)
        k8s_render_mcp_place "$2" "$3" "$4" | k8s_kubectl apply -f - >/dev/null || die "the cluster did not let the server out to $3:$4" ;;
    close)
        k8s_kubectl -n "$ns" delete networkpolicy "${K8S_MCP_NAME}-place-$2" --ignore-not-found >/dev/null \
            || die "the cluster did not answer: the server may still reach the address of $2" ;;
    *) exit 2 ;;
esac
