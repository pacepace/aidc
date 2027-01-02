#!/usr/bin/env bash
# aidc mcp start|stop|status|logs|token rotate|token show, on Kubernetes: the user's own MCP
# server in their namespace (K8S-07; MCP-02/03/05/06 as amended). scripts/k8s/manifests.sh,
# "The user's MCP server", says what runs; cmd-mcp.sh sends `aidc mcp` here on a
# cluster.
#
# Its own token, not the Docker server's (MCP-05, amended 2026-12-04: an orchestrator tells the
# servers' callbacks apart by their tokens): ~/.config/aidc/mcp-token-kubernetes (0600), which
# an orchestrator's config reads, is its source. The server reads it from a Secret in the
# user's namespace (MCP-05), which start sets from the file (and restarts a running server when
# the Secret held another token); start never writes the file over. With no file, start writes
# it from the Secret when there is one (so a machine set up before the file was this server's
# own keeps the running server's token), else a new token. `token rotate` makes a new one in
# both.
# It is never on a command line and never printed, except by `token rotate` (as on Docker) and
# `token show`.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=tunnel.sh
. "$AIDC_SCRIPTS/k8s/tunnel.sh"
# shellcheck source=expose.sh
. "$AIDC_SCRIPTS/k8s/expose.sh"
# shellcheck source=../lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
# shellcheck source=../lib/mcp-token.sh
. "$AIDC_SCRIPTS/lib/mcp-token.sh"

# Made, read and rotated by lib/mcp-token.sh, as on Docker; this server's own file.
_AIDC_MCP_TOKEN_BACKEND=kubernetes
TOKEN_FILE=$(aidc_mcp_token_file)

usage() {
    cat <<'USAGE'
aidc mcp <verb> [--on <cluster>]

Your MCP server in the cluster, in your namespace: it keeps your sessions answering while
your machines are off.

Verbs:
  start              Start it (or apply what changed), with its token made when missing
  stop               Stop it (its state, token and transcripts are kept)
  status             Running state, token, last event
  logs [--follow]    Its log
  connect <connection> [--ssh HOST]
                     Let it use another of your machines, or sessions with no container: create,
                     list, prompt and end them, and nothing else. The cluster then lets it out to
                     that machine's ssh, and nowhere else
  disconnect <connection>
                     Take that away again
  token rotate       A new token: the server restarts, and an MCP session opened with the old
                     one is refused on its next message; prints the new token
  token show         Print the current token

The token is ~/.config/aidc/mcp-token-kubernetes (mode 0600), where an orchestrator's config
reads it; the Docker server has its own (~/.config/aidc/mcp-token), so an orchestrator can
tell their replies apart. Start puts it in a Secret in your namespace (and restarts the server
when the Secret held another), and makes the file, from that Secret when there is one, when
there is none.

It is reached in the cluster at http://aidc-mcp.<your namespace>.svc:7878/mcp, and on your
network at https://mcp-<user>.<your pages' domain>/mcp when mcp.kubernetes.expose is ingress;
always with the token. It may post replies to orchestrator.callback_url only.
USAGE
}

# mcp_token_read: the token in the Secret, on stdout; "" when there is none; returns 2 when the
# cluster did not answer (k8s_get's rule: a failed read is never "no token").
mcp_token_read() {
    local b64
    b64=$(k8s_get "$ns" secret "$K8S_MCP_TOKEN_SECRET" -o 'jsonpath={.data.token}') || {
        printf '%s' "$b64" >&2; return 2; }
    [ -n "$b64" ] || return 0
    printf '%s' "$b64" | base64 -d
}

# mcp_api_endpoints: the API server's addresses the server may reach, "<ipv4>:<port>" a line,
# the one its kubectl tries first first: kubernetes.api_endpoints when the config names them,
# else the server of the kubeconfig in use, resolved here, and, when that is a control-plane
# node's own address, every control-plane node's at the same port (so the pod has another to
# turn to). A loopback or unresolvable one is refused: the pod could not reach it. Which of them
# the pod does reach is asked from inside it once it runs (mcp_reachable_endpoint).
mcp_api_endpoints() {
    local listed ep server hostport host port ip cps
    listed=$(_k8s_cfg_json '.kubernetes.api_endpoints' '[]' | yq -p=json '.[]' 2>/dev/null || true)
    if [ -n "$listed" ]; then
        while IFS= read -r ep; do
            [ -n "$ep" ] || continue
            host="${ep%:*}" port="${ep##*:}"
            if ! aidc_egress_is_ipv4 "$host" || ! k8s_port_ok "$port"; then
                err "kubernetes.api_endpoints: ${ep} is not <ipv4>:<port>"; return 1
            fi
            printf '%s:%s\n' "$host" "$port"
        done <<<"$listed"
        return 0
    fi
    server=$(k8s_kubectl config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null) || server=""
    hostport="${server#*://}"; hostport="${hostport%%/*}"
    [ -n "$hostport" ] || { err "cannot tell the API server's address from your kubeconfig: set kubernetes.api_endpoints"; return 1; }
    case "$hostport" in
        \[*) err "the API server is an IPv6 address (${hostport}): set kubernetes.api_endpoints to its IPv4 address"; return 1 ;;
        *:*) host="${hostport%:*}" port="${hostport##*:}" ;;
        *) host="$hostport" port=443 ;;
    esac
    ip=$(aidc_egress_resolve_explained "$host") || { err "set kubernetes.api_endpoints to the API server's <ipv4>:<port>"; return 1; }
    case "$ip" in
        127.*) err "your kubeconfig reaches the API server at ${ip}, which the server's pod cannot: set kubernetes.api_endpoints to the API server's <ipv4>:<port> as the cluster sees it"; return 1 ;;
    esac
    printf '%s:%s\n' "$ip" "$port"
    cps=$(mcp_control_plane_ips)
    if printf '%s\n' "$cps" | grep -xF "$ip" >/dev/null; then
        printf '%s\n' "$cps" | grep -vxF "$ip" | sed "s/\$/:${port}/"
    fi
    return 0
}

# mcp_control_plane_ips: the InternalIP of each control-plane node, one a line, as the cluster
# itself reports them (the addresses its API Service balances over); "" when it has none to
# show (a managed control plane) or does not answer.
mcp_control_plane_ips() {
    k8s_kubectl get nodes -l node-role.kubernetes.io/control-plane \
        -o 'jsonpath={range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null \
        | while IFS= read -r a; do aidc_egress_is_ipv4 "$a" && printf '%s\n' "$a"; done
    return 0
}

# mcp_reachable_endpoint <ipv4>:<port>...: the first of them the running server's pod reaches
# the API server at, asked from inside the pod with its own kubectl (the address the pod's
# kubeconfig will name, checked where it is used, not where it was resolved), on stdout. When
# it reaches none, prints the last attempt's error on stderr instead (a refused connection, or
# an exec that failed for its own reason: the two read differently) and returns 1. /readyz is
# readable by any client, so no grant is needed for the question.
mcp_reachable_endpoint() {
    local ep errf why=""
    errf=$(mktemp) || { printf 'cannot make a temporary file\n' >&2; return 1; }
    for ep in "$@"; do
        if k8s_kubectl -n "$ns" exec "deployment/${K8S_MCP_NAME}" -c mcp -- kubectl --server "https://${ep}" \
            --tls-server-name kubernetes.default.svc --request-timeout=5s get --raw /readyz </dev/null >/dev/null 2>"$errf"; then
            rm -f "$errf"
            printf '%s' "$ep"
            return 0
        fi
        why=$(grep -v '^[[:space:]]*$' "$errf" | tail -n1)
    done
    rm -f "$errf"
    printf '%s\n' "${why:-no answer}" >&2
    return 1
}

# mcp_config_endpoint: the API server address the running server's kubeconfig names now (its
# ConfigMap's), "" when it has none or the cluster does not answer.
mcp_config_endpoint() {
    local kc server
    kc=$(k8s_get "$ns" configmap "$K8S_MCP_CONFIG" -o 'jsonpath={.data.kubeconfig}' 2>/dev/null) || return 0
    server=$(printf '%s' "$kc" | yq '.clusters[0].cluster.server // ""' 2>/dev/null) || return 0
    case "$server" in https://*) printf '%s' "${server#https://}" ;; esac
    return 0
}

# mcp_callback: K8S_MCP_CALLBACK_IP, _PORT and _HOST, where the server posts finished turns
# (orchestrator.callback_url), for its one egress rule and hosts entry. The name is resolved on
# this machine, as relays' are (NET-15), unless mcp.kubernetes.callback_address gives the
# address the cluster reaches it at. A name that is this machine is reached at the address this
# machine reaches the cluster from (k8s_cluster_side_ip), not the one it resolves to here:
# a machine on several networks resolves its own name to one the cluster may have no route to.
# No callback_url: no callback egress, said once. Returns 1, saying why, for a URL or address
# the server could not use.
mcp_callback() {
    local url rest hostport host port ip over
    K8S_MCP_CALLBACK_IP="" K8S_MCP_CALLBACK_PORT="" K8S_MCP_CALLBACK_HOST=""
    url=$(_k8s_cfg '.orchestrator.callback_url')
    if [ -z "$url" ]; then
        info "no orchestrator.callback_url: the server delivers no replies until one is set (then aidc mcp start again)"
        return 0
    fi
    case "$url" in
        http://*) port=80 ;;
        https://*) port=443 ;;
        *) err "orchestrator.callback_url ${url} is not an http(s) URL"; return 1 ;;
    esac
    rest="${url#*://}"; hostport="${rest%%/*}"; hostport="${hostport##*@}"
    case "$hostport" in
        \[*) err "orchestrator.callback_url names an IPv6 address: set mcp.kubernetes.callback_address to its IPv4 address"; return 1 ;;
        *:*) host="${hostport%:*}" port="${hostport##*:}" ;;
        *) host="$hostport" ;;
    esac
    if ! printf '%s' "$host" | grep -E '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' >/dev/null || ! k8s_port_ok "$port"; then
        err "orchestrator.callback_url ${url}: cannot read its host and port"; return 1
    fi
    over=$(_k8s_cfg '.mcp.kubernetes.callback_address')
    if [ -n "$over" ]; then
        aidc_egress_is_ipv4 "$over" || { err "mcp.kubernetes.callback_address ${over} is not an IPv4 address"; return 1; }
        ip="$over"
    elif ! ip=$(aidc_egress_resolve_explained "$host"); then
        err "set mcp.kubernetes.callback_address to the orchestrator's IPv4 address as the cluster reaches it"
        return 1
    fi
    case "$ip" in
        127.*) err "the callback host ${host} is ${ip} here, which the server's pod cannot reach: set mcp.kubernetes.callback_address"; return 1 ;;
    esac
    if [ -z "$over" ]; then
        k8s_cluster_side_ip "$ip"; ip="$K8S_CLUSTER_SIDE_IP"
        case "$K8S_CLUSTER_SIDE" in
            moved) info "the callback host ${host} is this machine: the cluster reaches it at ${ip}, the address this machine reaches the cluster from (mcp.kubernetes.callback_address sets another)" ;;
            unread) info "the callback host ${host} is this machine, and which of its addresses the cluster reaches could not be read here: ${ip} is used (mcp.kubernetes.callback_address sets another)" ;;
        esac
    fi
    K8S_MCP_CALLBACK_IP="$ip" K8S_MCP_CALLBACK_PORT="$port"
    aidc_egress_is_ipv4 "$host" || K8S_MCP_CALLBACK_HOST="$host"
    export K8S_MCP_CALLBACK_IP K8S_MCP_CALLBACK_PORT K8S_MCP_CALLBACK_HOST
}

# mcp_peer <VAR> <what> <url-setting> <url> <default port> <setting prefix>: a service the
# server's pod connects to, read from <url> (the <url-setting>'s value): K8S_MCP_<VAR>_IP, _PORT and
# _HOST, for its egress rule and hosts entry; and K8S_MCP_<VAR>_NAMESPACE and _LABEL
# (mcp.kubernetes.<prefix>_namespace, <prefix>_pod_label as <key>=<value>) when it runs in the
# cluster, since a policy may judge a connection to its Service after the address is
# translated. The name is resolved on this machine, as the callback's is, unless
# mcp.kubernetes.<prefix>_address gives the address the cluster reaches it at (a Service's
# cluster address, whose name only the cluster's DNS knows). The URL itself is never printed (a
# DSN holds a password). Returns 1, saying why.
mcp_peer() {
    local var="$1" what="$2" setting="$3" url="$4" defport="$5" prefix="$6"
    local rest hostport host port ip over nsname label
    printf -v "K8S_MCP_${var}_IP" '%s' ""; printf -v "K8S_MCP_${var}_PORT" '%s' ""
    printf -v "K8S_MCP_${var}_HOST" '%s' ""; printf -v "K8S_MCP_${var}_NAMESPACE" '%s' ""
    printf -v "K8S_MCP_${var}_LABEL" '%s' ""
    rest="${url#*://}"; hostport="${rest%%/*}"; hostport="${hostport%%\?*}"; hostport="${hostport##*@}"
    case "$hostport" in
        \[*) err "${setting} names an IPv6 address: set mcp.kubernetes.${prefix}_address to its IPv4 address"; return 1 ;;
        *:*) host="${hostport%:*}" port="${hostport##*:}" ;;
        *) host="$hostport" port="$defport" ;;
    esac
    if ! printf '%s' "$host" | grep -E '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' >/dev/null || ! k8s_port_ok "$port"; then
        err "${setting}: cannot read its host and port"; return 1
    fi
    over=$(_k8s_cfg ".mcp.kubernetes.${prefix}_address")
    if [ -n "$over" ]; then
        aidc_egress_is_ipv4 "$over" || { err "mcp.kubernetes.${prefix}_address ${over} is not an IPv4 address"; return 1; }
        ip="$over"
    elif ! ip=$(aidc_egress_resolve_explained "$host"); then
        err "set mcp.kubernetes.${prefix}_address to ${what}'s IPv4 address as the cluster reaches it (its Service's cluster address, when it runs in the cluster)"
        return 1
    fi
    case "$ip" in
        127.*) err "${what} ${host} is ${ip} here, which the server's pod cannot reach: set mcp.kubernetes.${prefix}_address"; return 1 ;;
    esac
    nsname=$(_k8s_cfg ".mcp.kubernetes.${prefix}_namespace")
    if [ -n "$nsname" ] && ! printf '%s' "$nsname" | grep -E '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' >/dev/null; then
        err "mcp.kubernetes.${prefix}_namespace ${nsname} is not a namespace name"; return 1
    fi
    label=$(_k8s_cfg ".mcp.kubernetes.${prefix}_pod_label")
    if [ -n "$label" ]; then
        [ -n "$nsname" ] || { err "mcp.kubernetes.${prefix}_pod_label needs mcp.kubernetes.${prefix}_namespace"; return 1; }
        printf '%s' "$label" | grep -E '^[A-Za-z0-9]([-A-Za-z0-9_./]*[A-Za-z0-9])?=[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$' >/dev/null \
            || { err "mcp.kubernetes.${prefix}_pod_label ${label}: expected <key>=<value>, as app=${prefix}"; return 1; }
    fi
    printf -v "K8S_MCP_${var}_IP" '%s' "$ip"; printf -v "K8S_MCP_${var}_PORT" '%s' "$port"
    printf -v "K8S_MCP_${var}_NAMESPACE" '%s' "$nsname"; printf -v "K8S_MCP_${var}_LABEL" '%s' "$label"
    aidc_egress_is_ipv4 "$host" || printf -v "K8S_MCP_${var}_HOST" '%s' "$host"
    export "K8S_MCP_${var}_IP" "K8S_MCP_${var}_PORT" "K8S_MCP_${var}_HOST" \
        "K8S_MCP_${var}_NAMESPACE" "K8S_MCP_${var}_LABEL"
}

# mcp_nats: the mesh's NATS (mcp.mesh_nats_url) as K8S_MCP_NATS_* (mcp_peer), when the mesh face
# is on (mcp.faces); its settings mcp.kubernetes.nats_address, nats_namespace, nats_pod_label.
mcp_nats() {
    # shellcheck disable=SC2034  # read by the manifests (_k8s_mcp_peer, by name)
    K8S_MCP_NATS_IP="" K8S_MCP_NATS_PORT="" K8S_MCP_NATS_HOST="" K8S_MCP_NATS_NAMESPACE="" K8S_MCP_NATS_LABEL=""
    mcp_mesh_on || return 0
    mcp_peer NATS "the mesh's NATS" mcp.mesh_nats_url "$AIDC_MCP_MESH_NATS_URL" 4222 nats
}

# mcp_otel: where the server sends its traces (mcp.otel_endpoint) as K8S_MCP_OTEL_* (mcp_peer);
# mcp.kubernetes.otel_address, otel_namespace, otel_pod_label.
mcp_otel() {
    local port=80
    # shellcheck disable=SC2034  # read by the manifests (_k8s_mcp_peer, by name)
    K8S_MCP_OTEL_IP="" K8S_MCP_OTEL_PORT="" K8S_MCP_OTEL_HOST="" K8S_MCP_OTEL_NAMESPACE="" K8S_MCP_OTEL_LABEL=""
    [ -n "${AIDC_MCP_OTEL_ENDPOINT:-}" ] || return 0
    case "$AIDC_MCP_OTEL_ENDPOINT" in https:*) port=443 ;; esac
    mcp_peer OTEL "the traces' collector" mcp.otel_endpoint "$AIDC_MCP_OTEL_ENDPOINT" "$port" otel
}

# mcp_messages: for sessions the server makes (docs/guide/messages.md): the messaging service as K8S_MCP_MESSAGES_*
# (mcp_peer; mcp.kubernetes.messages_address, messages_namespace, messages_pod_label), and the server's own key to it
# as its Secret, its digest in K8S_MCP_MESSAGES_SUM. What cannot be had is said, and the server starts without it.
mcp_messages() {
    local at key=""
    # shellcheck disable=SC2034  # read by the manifests (_k8s_mcp_peer, by name)
    K8S_MCP_MESSAGES_IP="" K8S_MCP_MESSAGES_PORT="" K8S_MCP_MESSAGES_HOST="" K8S_MCP_MESSAGES_NAMESPACE="" K8S_MCP_MESSAGES_LABEL="" K8S_MCP_MESSAGES_SUM=""
    if [ "${AIDC_MCP_SESSION_CREATE:-}" != true ] || [ -z "$(aidc_messages_env)" ]; then
        mcp_file_secret "$K8S_MCP_MESSAGES_SECRET" key "" K8S_MCP_MESSAGES_SUM "the server's key to messages"
        return
    fi
    at=$(python3 -B "$AIDC_SCRIPTS/messages.py" +address) && [ -n "$at" ] \
        && mcp_peer MESSAGES "the messaging service" "aidc messages service" "messages://${at% *}:${at#* }" "${at#* }" messages \
        || { err "sessions your MCP server makes get no messages until this is put right, and aidc mcp start again"; return 0; }
    aidc_messages_server_key
    key=$(cat "${HOME}/.config/aidc/messages-server-key.json" 2>/dev/null) || key=""
    # None here (this machine is not signed in): one another machine's start brought stays, and its server is not restarted.
    # shellcheck disable=SC2034  # read by k8s_render_mcp
    [ -n "$key" ] || K8S_MCP_MESSAGES_SUM=$(k8s_get "$ns" deployment "$K8S_MCP_NAME" \
        -o "jsonpath={.spec.template.metadata.annotations.${K8S_MCP_MESSAGES_DIGEST}}" 2>/dev/null) || K8S_MCP_MESSAGES_SUM=""
    [ -z "$key" ] || mcp_file_secret "$K8S_MCP_MESSAGES_SECRET" key "$key" K8S_MCP_MESSAGES_SUM "the server's key to messages"
}

# mcp_state_l3: the state store's Postgres (TRS-25), when mcp.state_l3_url_file names a file
# holding its postgresql:// DSN, as K8S_MCP_L3_* (mcp_peer): mcp.kubernetes.state_l3_address,
# state_l3_namespace, state_l3_pod_label. The file must be readable and hold such a DSN.
mcp_state_l3() {
    local url
    # shellcheck disable=SC2034  # read by the manifests (_k8s_mcp_peer, by name)
    K8S_MCP_L3_IP="" K8S_MCP_L3_PORT="" K8S_MCP_L3_HOST="" K8S_MCP_L3_NAMESPACE="" K8S_MCP_L3_LABEL=""
    [ -n "$AIDC_MCP_STATE_L3_URL_FILE" ] || return 0
    url=$(head -n1 "$AIDC_MCP_STATE_L3_URL_FILE" 2>/dev/null | tr -d '[:space:]')
    mcp_peer L3 "the state store's Postgres" mcp.state_l3_url_file "$url" 5432 state_l3
}

# mcp_file_secret <secret> <data-key> <value> <sum-var> <what>: one of the server's Secrets,
# replaced on every start so a changed file is the one the server reads (delete, then create from
# stdin; never on a command line), and the value's digest in <sum-var> (exported) for the pod
# template, so a changed value restarts the server onto it. An empty value only removes the
# Secret. Returns 1, saying why (<what> names the value).
mcp_file_secret() {
    local secret="$1" key="$2" value="$3" sumvar="$4" what="$5" sum
    eval "${sumvar}=''"
    k8s_kubectl -n "$ns" delete secret "$secret" --ignore-not-found >/dev/null \
        || { err "could not replace the Secret of ${what}: the cluster did not answer"; return 1; }
    [ -n "$value" ] || return 0
    k8s_render_mcp_secret "$secret" "$key" "$value" | k8s_kubectl create -f - >/dev/null \
        || { err "the cluster did not take the Secret of ${what}"; return 1; }
    # the digest of the value as a file line (with its newline): a key file's own digest
    # shellcheck disable=SC2034  # read by the eval below
    sum=$(printf '%s\n' "$value" | (sha256sum 2>/dev/null || shasum -a 256) | awk '{print $1}')
    eval "${sumvar}=\$sum"
    export "${sumvar?}"
}

# mcp_mesh_key: the mesh face's identity key as its Secret (mcp_file_secret, digest in
# K8S_MCP_MESH_KEY_SUM). With the mesh face off, the Secret is removed. Returns 1, saying why.
mcp_mesh_key() {
    local key=""
    if mcp_mesh_on; then
        key=$(cat "$AIDC_MCP_MESH_KEY_FILE") \
            || { err "could not read the mesh identity key ${AIDC_MCP_MESH_KEY_FILE}"; return 1; }
    fi
    mcp_file_secret "$K8S_MCP_MESH_SECRET" identity-key.pem "$key" K8S_MCP_MESH_KEY_SUM \
        "the mesh identity key"
}

# mcp_state_l3_secret: the state store's Postgres DSN (the file's first line) as its Secret
# (mcp_file_secret, digest in K8S_MCP_L3_SUM); removed when mcp.state_l3_url_file names none.
# Returns 1, saying why.
mcp_state_l3_secret() {
    local dsn=""
    if [ -n "$AIDC_MCP_STATE_L3_URL_FILE" ]; then
        dsn=$(head -n1 "$AIDC_MCP_STATE_L3_URL_FILE") \
            || { err "could not read the state store's Postgres DSN ${AIDC_MCP_STATE_L3_URL_FILE}"; return 1; }
    fi
    mcp_file_secret "$K8S_MCP_L3_SECRET" url "$dsn" K8S_MCP_L3_SUM \
        "the state store's Postgres DSN" || return 1
    [ -z "$dsn" ] \
        || info "state: on Postgres (mcp.state_l3_url_file; egress to ${K8S_MCP_L3_IP}:${K8S_MCP_L3_PORT})"
}

# mcp_expose_mode: "none" or "ingress" (mcp.kubernetes.expose); returns 1, saying why, otherwise.
mcp_expose_mode() {
    local m
    m=$(_k8s_cfg '.mcp.kubernetes.expose')
    case "$m" in
        ""|none|false) printf 'none' ;;
        ingress) printf 'ingress' ;;
        *) err "mcp.kubernetes.expose ${m}: expected ingress, or none (in the cluster only)"; return 1 ;;
    esac
}

# mcp_expose_remove: delete the server's Ingress. Returns 0 when it is gone (or was never
# there); otherwise says so, with the command to delete it by hand, and returns 1. The one way the
# server's Ingress is removed, so no caller reports it gone when the cluster did not answer.
mcp_expose_remove() {
    k8s_kubectl -n "$ns" delete ingress "$K8S_MCP_NAME" --ignore-not-found >/dev/null 2>&1 && return 0
    err "could not remove the server's Ingress (the cluster did not answer): kubectl -n ${ns} delete ingress ${K8S_MCP_NAME}"
    return 1
}

# mcp_expose_wait_seconds: AIDC_K8S_EXPOSE_DNS_WAIT (seconds, default 90); returns 1, saying why,
# when it is not a whole number of seconds.
mcp_expose_wait_seconds() {
    local w="${AIDC_K8S_EXPOSE_DNS_WAIT:-90}"
    case "$w" in
        ''|*[!0-9]*) err "AIDC_K8S_EXPOSE_DNS_WAIT ${w}: expected a whole number of seconds (e.g. 90)"; return 1 ;;
    esac
    printf '%s' "$w"
}

# mcp_expose_check: whether the cluster can serve the server at k8s_mcp_host (MCP-11: an
# exposure the config asks for that cannot be served is refused, not skipped). Returns 1, saying
# why.
mcp_expose_check() {
    local host taken
    [ -n "$AIDC_K8S_INGRESS_DOMAIN" ] || { err "mcp.kubernetes.expose ingress needs kubernetes.ingress.domain: the domain your pages live under"; return 1; }
    k8s_valid_domain "$AIDC_K8S_INGRESS_DOMAIN" || { err "kubernetes.ingress.domain ${AIDC_K8S_INGRESS_DOMAIN} is not a domain name"; return 1; }
    [ -n "$AIDC_K8S_INGRESS_CLASS" ] || { err "mcp.kubernetes.expose ingress needs kubernetes.ingress.class"; return 1; }
    # The IngressClass must be there (an exposure the cluster cannot serve is refused).
    k8s_ingress_controller_settle || return 1
    host=$(k8s_mcp_host)
    if [ "${#host}" -gt 253 ] || [ "$(printf '%s' "${host%%.*}" | wc -c)" -gt 63 ]; then
        err "the server's name ${host} is too long for DNS"; return 1
    fi
    if taken=$(k8s_expose_taken "$ns" "$host") && [ "$taken" != "${ns}/${K8S_MCP_NAME}" ]; then
        err "${host} is already served by ingress ${taken}"; return 1
    fi
    # On the VPN/LAN only: a session's proxy may reach any public address (and no private one),
    # so a name that leads to a public address would let every session reach the server through
    # its Squid (MCP-12, K8S-13). A name that already resolves (a public wildcard, a stale
    # record) is checked here, before anything is made. A name that does not resolve yet is the
    # usual case where the network's DNS answers for an Ingress's host only once it exists (a
    # k8s_gateway-style server): mcp_expose_verify checks it after the Ingress is applied.
    mcp_expose_wait_seconds >/dev/null || return 1
    local ip
    if ip=$(aidc_egress_resolve "$host" 2>/dev/null) && ! mcp_private_ipv4 "$ip"; then
        err "${host} resolves to ${ip}, a public address: every session could reach your MCP server through its proxy there; expose it only where the name resolves to your VPN/LAN (mcp.kubernetes.expose: none keeps it in the cluster)"
        return 1
    fi
}

# mcp_expose_verify: after the server's Ingress is applied, wait for its name to resolve where
# this machine resolves it (up to AIDC_K8S_EXPOSE_DNS_WAIT seconds, default 90) and keep the
# Ingress only when it leads to a private address; otherwise remove it and return 1, saying why
# (the server keeps running in the cluster). The order matters: a DNS server that answers for
# Ingress hosts has no record for the name until the Ingress exists.
mcp_expose_verify() {
    local host ip="" waited=0 wait_s
    host=$(k8s_mcp_host)
    wait_s=$(mcp_expose_wait_seconds) || return 1
    while :; do
        if ip=$(aidc_egress_resolve "$host" 2>/dev/null) && [ -n "$ip" ]; then break; fi
        ip=""
        [ "$waited" -lt "$wait_s" ] || break
        sleep 3; waited=$((waited + 3))
    done
    if [ -n "$ip" ] && mcp_private_ipv4 "$ip"; then
        info "on your network at https://${host}/mcp (${ip})"
        return 0
    fi
    local gone="the Ingress is removed and the server runs in the cluster only"
    mcp_expose_remove || gone="the server's Ingress could not be removed (above)"
    if [ -z "$ip" ]; then
        err "${host} did not resolve here within ${wait_s}s of its Ingress being made, so aidc cannot tell it is on your network only; ${gone} (does your network's DNS answer for names under ${AIDC_K8S_INGRESS_DOMAIN}, and does this machine ask it?)"
    else
        err "${host} resolves to ${ip}, a public address: every session could reach your MCP server through its proxy there; ${gone}"
    fi
    return 1
}

# mcp_private_ipv4 <ipv4>: 0 when the address is in the ranges the session proxy's NetworkPolicy
# keeps it from (private, shared CGNAT, loopback, link-local: manifests.sh, its egress except
# list). Squid refuses more than these, so a name here is out of every session's reach.
mcp_private_ipv4() {
    local a b
    IFS=. read -r a b _ <<<"$1"
    case "$a" in
        10|127) return 0 ;;
        172) [ "$b" -ge 16 ] && [ "$b" -le 31 ] ;;
        192) [ "$b" = 168 ] ;;
        169) [ "$b" = 254 ] ;;
        100) [ "$b" -ge 64 ] && [ "$b" -le 127 ] ;;
        *) return 1 ;;
    esac
}

# mcp_state: RUNNING, STARTING or NOT RUNNING, from the Deployment; returns 2 when the cluster
# did not answer.
mcp_state() { k8s_deployment_state "$ns" "$K8S_MCP_NAME"; }

# mcp_incluster_api: the API server's in-cluster Service address as the running server's pod
# sees it (KUBERNETES_SERVICE_HOST and _PORT), "<ipv4>:<port>"; returns 1 when it cannot be read.
mcp_incluster_api() {
    local svc host port
    svc=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_MCP_NAME}" -c mcp -- printenv KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT </dev/null 2>/dev/null) || return 1
    host=$(printf '%s\n' "$svc" | sed -n 1p) port=$(printf '%s\n' "$svc" | sed -n 2p)
    aidc_egress_is_ipv4 "$host" && k8s_port_ok "$port" || return 1
    printf '%s:%s\n' "$host" "$port"
}

# mcp_policy_endpoints: the API server addresses the server's NetworkPolicy allows now (the
# aidc-mcp policy's egress, which holds nothing else: the callback has a policy of its own),
# "<ipv4>:<port>" a line ("" when there is none); returns 1 when it cannot be read.
mcp_policy_endpoints() {
    local doc
    doc=$(k8s_get "$ns" networkpolicy "$K8S_MCP_NAME" -o json) || return 1
    [ -n "$doc" ] || return 0
    printf '%s' "$doc" | yq -p=json '.spec.egress[] | (.to[0].ipBlock.cidr | sub("/32$"; "")) + ":" + (.ports[0].port | tostring)' 2>/dev/null
}

# mcp_add_endpoints <list> <more>: <list> with each line of <more> not in it yet added.
mcp_add_endpoints() {
    local out="$1" ep
    while IFS= read -r ep; do
        [ -n "$ep" ] || continue
        printf '%s\n' "$out" | grep -xF "$ep" >/dev/null || out=$(printf '%s\n%s' "$out" "$ep")
    done <<<"$2"
    printf '%s\n' "$out"
}

mcp_start() {
    local sel tok rc=0 eps api_eps first reach target held="" state incluster="" known expose
    # shellcheck disable=SC2034  # K8S_MCP_IMAGE_DIGEST is read by k8s_render_mcp (manifests.sh)
    local image digest running_digest="" K8S_MCP_IMAGE_DIGEST="" local_tok secret_tok tok_set=""
    # A token first: the pod mounts it, and a cluster that does not say whether there is one
    # must not get a second. The file is the source (every machine's start puts it in the Secret).
    k8s_settings_ready "$ns" "aidc mcp start" || exit 1
    local_tok=$(aidc_mcp_token_file_read) || exit 1
    secret_tok=$(mcp_token_read) || rc=$?
    [ "$rc" = 0 ] || die "cannot read your MCP token in ${ns}: the cluster did not answer"
    # Several people work as another user (CLI-32), so there the server's token is the one it has:
    # a file here from before someone rotated it must not bring the old one back.
    if [ -n "${AIDC_ACT_AS:-}" ] && [ -n "$secret_tok" ] && [ "$secret_tok" != "$local_tok" ]; then
        aidc_mcp_token_file_write "$secret_tok" || exit 1
        local_tok="$secret_tok"
    fi
    tok="${local_tok:-$secret_tok}"
    # The faces (TRS-19, TRS-23): a mesh face it cannot start is refused before anything changes
    mcp_load_settings
    AIDC_MCP_REPO_ADD=$(aidc_mcp_repo_add_list) || die "cannot start with this mcp.repo_add (see above)"
    export AIDC_MCP_REPO_ADD
    mcp_state_l3_check || die "cannot keep the state on Postgres: mcp.state_l3_url_file (see above)"
    mcp_plain_settings_check || die "nothing was changed"
    mcp_faces_check || die "cannot serve mcp.faces: ${AIDC_MCP_FACES} (see above)"
    mcp_nats || exit 1
    mcp_state_l3 || exit 1
    mcp_otel || exit 1
    eps=$(mcp_api_endpoints) || exit 1
    api_eps="$eps" first="${eps%%$'\n'*}"
    mcp_callback || exit 1
    expose=$(mcp_expose_mode) || exit 1
    # One server, started from any of the user's machines: a setting this machine's config does
    # not name keeps what the running server has, so a start from a machine set up with less
    # (no expose, no session_create) never takes down what another machine's start put up. A
    # setting the config names is applied, off as much as on.
    if [ -z "$(_k8s_cfg '.mcp.kubernetes.expose')" ] && [ "$expose" = none ]; then
        held=$(k8s_get "$ns" ingress "$K8S_MCP_NAME" -o name) \
            || die "cannot tell whether your MCP server is on your network: the cluster did not answer (${held}; nothing was changed)"
    fi
    if [ "$expose" = none ] && [ -n "$held" ]; then
        # Left exactly as it is: this machine may lack the pages' settings it was made from.
        held=""
        expose=keep
        info "mcp.kubernetes.expose is not set here: the server keeps its address on your network (expose: none in this machine's config removes it)"
    fi
    # A refused exposure also removes an Ingress of the server's own left from before (a start
    # interrupted while it waited for the name), so a refusal never leaves one reachable.
    if [ "$expose" = ingress ] && ! mcp_expose_check; then
        mcp_expose_remove || true
        exit 1
    fi
    # The API server's in-cluster address too, as the pod sees it: a network policy may judge a
    # connection before or after the Service's address is translated, so both are allowed. A
    # server that runs already says it, so its policy is applied once, never narrowed for a
    # moment under the server; one that does not answer keeps what its policy allows now. A
    # new server's is read once it runs (below).
    state=$(mcp_state) || die "cannot tell whether your MCP server runs: ${state}"
    if [ "$state" != "NOT RUNNING" ]; then
        if ! incluster=$(mcp_incluster_api); then
            known=$(mcp_policy_endpoints) \
                || die "cannot read your MCP server's API address, nor its network policy: the cluster did not answer (nothing was changed)"
            incluster=$(printf '%s\n' "$known" | grep -vxF -f <(printf '%s\n' "$eps") || true)
        fi
        eps=$(mcp_add_endpoints "$eps" "$incluster")
        mcp_shared_settings_check
        if [ -z "$(_k8s_cfg '.mcp.session_create')" ] && [ "${AIDC_MCP_SESSION_CREATE:-}" != true ]; then
            known=$(k8s_get "$ns" deployment "$K8S_MCP_NAME" \
                -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="AIDC_MCP_SESSION_CREATE")].value}') \
                || die "cannot tell whether your MCP server offers session_create: the cluster did not answer (${known}; nothing was changed)"
            if [ "$known" = true ]; then
                AIDC_MCP_SESSION_CREATE=true
                export AIDC_MCP_SESSION_CREATE
                info "mcp.session_create is not set here: the server keeps offering session_create (session_create: false in this machine's config stops it)"
            fi
        fi
        known=$(k8s_get "$ns" deployment "$K8S_MCP_NAME" \
            -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="AIDC_MCP_ALLOWED_SESSIONS")].value}') \
            || die "cannot tell which sessions your MCP server serves: the cluster did not answer (${known}; nothing was changed)"
        mcp_limit_kept "$known" || exit 1
        if [ -z "$(_k8s_cfg '.mcp.repo_add')" ]; then
            known=$(k8s_get "$ns" deployment "$K8S_MCP_NAME" \
                -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="AIDC_MCP_REPO_ADD")].value}') \
                || die "cannot tell which repos your MCP server may add: the cluster did not answer (${known}; nothing was changed)"
            if [ -n "$known" ]; then
                AIDC_MCP_REPO_ADD="$known"
                info "mcp.repo_add is not set here: the server may still add ${known} (repo_add: [] in this machine's config stops it)"
            fi
        fi
    fi
    # The image. Its tag is aidc's version, so one rebuilt under it (aidc k8s build --force)
    # leaves the Deployment as it was, and a running server would keep the old one. The digest
    # aidc k8s build recorded here goes on the pod template (k8s_render_mcp): a new one replaces
    # the pod, which pulls the image; the same one changes nothing, so a start does not restart
    # a server the orchestrator is using for no reason. With no record (the image was built on
    # another machine), the running server's own annotation is kept, as is the server.
    image="aidc/mcp:${AIDC_VERSION_TAG}"
    digest=$(k8s_image_digest "$image")
    if [ "$state" != "NOT RUNNING" ]; then
        running_digest=$(k8s_get "$ns" deployment "$K8S_MCP_NAME" -o "jsonpath={.spec.template.metadata.annotations.${K8S_MCP_DIGEST_KEY}}") \
            || die "cannot read which image your MCP server runs: the cluster did not answer (${running_digest}; nothing was changed)"
    fi
    # shellcheck disable=SC2034  # read by k8s_render_mcp
    K8S_MCP_IMAGE_DIGEST="${digest:-$running_digest}"
    if [ -z "$digest" ]; then
        # A cluster user's machine never builds (that is the admin's), so it never has a record:
        # there is nothing for it to do about the image, and it is told only what runs.
        if [ "$state" = "NOT RUNNING" ] || [ "${AIDC_MCP_RECREATE:-}" = 1 ]; then
            :
        elif k8s_is_cluster_user; then
            info "image: ${image}, as your running MCP server has it (its builds are the cluster admin's)"
        else
            info "no record here of the ${image} image's last build (aidc k8s build on this machine makes one): your running MCP server keeps the image it runs; aidc mcp stop, then start, puts it on one rebuilt since"
        fi
    elif [ "$state" != "NOT RUNNING" ] && [ -z "$running_digest" ]; then
        info "your MCP server is restarted onto ${image} at ${digest} (which build it runs is not known)"
    elif [ "$state" != "NOT RUNNING" ] && [ "$digest" != "$running_digest" ]; then
        info "${image} was rebuilt (now ${digest}): your MCP server is restarted onto it"
    else
        info "image: ${image} at ${digest}"
    fi
    # The pod's kubectl goes to one API server address (docs/design-12-kubernetes.md, the MCP
    # server's "API server reach"). A server that runs already is asked which it reaches before
    # its kubeconfig is written (it is projected into the running pod, so a write is live): it
    # keeps the one it reaches, and is restarted only when that is not the one it held. A new
    # server starts on the first, until it says it reaches another only (below).
    target="$first"
    if [ "$state" != "NOT RUNNING" ]; then
        held=$(mcp_config_endpoint)
        # shellcheck disable=SC2086  # one endpoint per word
        # (Its error is not one here: the check below asks again and shows that one.)
        if reach=$(mcp_reachable_endpoint $api_eps 2>/dev/null); then target="$reach"; fi
    fi
    if [ -z "$tok" ]; then
        tok=$(aidc_mcp_token_new) || exit 1
        info "made a new MCP bearer token"
    fi
    if [ -z "$local_tok" ]; then
        # No file: this start makes it, from the Secret's token when there is one (a running
        # server, and the orchestrator's entry for it, keep theirs). One that appeared meanwhile
        # (another start here) is not written over: its token wins (below).
        aidc_mcp_token_file_create "$tok" || exit 1
        local_tok=$(aidc_mcp_token_file_read) || exit 1
        [ -n "$local_tok" ] || die "could not write ${TOKEN_FILE}"
        tok="$local_tok"
        info "token: ${TOKEN_FILE} (mode 0600)"
    fi
    if [ -z "$secret_tok" ]; then
        k8s_render_mcp_token "$tok" | k8s_kubectl create -f - >/dev/null \
            || die "the cluster did not take your MCP token"
        info "your MCP token is in Secret ${K8S_MCP_TOKEN_SECRET} in ${ns} (from ${TOKEN_FILE})"
    elif [ "$secret_tok" != "$tok" ]; then
        # The Secret held another token (another machine's start, or one from before the file
        # was the source): the file's replaces it.
        k8s_kubectl -n "$ns" delete secret "$K8S_MCP_TOKEN_SECRET" --ignore-not-found >/dev/null \
            || die "cannot replace your MCP token in ${ns}: the cluster did not answer (nothing changed)"
        k8s_render_mcp_token "$tok" | k8s_kubectl create -f - >/dev/null \
            || die "the old token in ${ns} is gone but the cluster did not take ${TOKEN_FILE}'s: run aidc mcp start again"
        info "Secret ${K8S_MCP_TOKEN_SECRET} in ${ns} held another token: it now holds ${TOKEN_FILE}'s"
        [ "$state" = "NOT RUNNING" ] || tok_set=1
    fi
    aidc_mcp_token_shared_note
    sel=$(k8s_node_selector) || exit 1
    k8s_ensure_transcripts "$ns" || exit 1
    k8s_ensure_claim "$ns" "$K8S_MCP_STATE_CLAIM" "MCP server's state" k8s_render_mcp_state || exit 1
    k8s_render_mcp_config "$target" | k8s_kubectl apply -f - >/dev/null \
        || die "could not write the MCP server's config"
    mcp_mesh_key || exit 1
    mcp_state_l3_secret || exit 1
    mcp_messages || exit 1
    if mcp_mesh_on; then
        info "faces: ${AIDC_MCP_FACES} -- on the mesh at ${AIDC_MCP_MESH_NATS_URL} as tool pod ${AIDC_MCP_MESH_POD_ID} (egress to ${K8S_MCP_NATS_IP}:${K8S_MCP_NATS_PORT})"
    else
        info "faces: local"
    fi
    if [ "${AIDC_MCP_SESSION_CREATE:-}" = true ]; then
        info "session_create: offered (mcp.session_create; sessions are made in ${ns}, in a repo already on your disk when one is named)"
    else
        info "session_create: not offered (set mcp.session_create: true to enable)"
    fi
    if [ -n "$AIDC_MCP_REPO_ADD" ]; then
        info "repo_add: offered, for ${AIDC_MCP_REPO_ADD} (mcp.repo_add); every other repo you add yourself (aidc repo add)"
    else
        info "repo_add: not offered (you add each repo yourself: aidc repo add; mcp.repo_add lists those the server may add)"
    fi
    # Never moved onto an image the cluster cannot pull: a running server would stop serving.
    k8s_images_check "$ns" "$K8S_MCP_NAME" "$sel" mcp || die "your MCP server is left as it is"
    # Last before the apply, which replaces the callback policy the guard widens for its question.
    [ "$state" = "NOT RUNNING" ] || mcp_callback_guard
    info "starting your MCP server in ${ns}"
    # AIDC_MCP_RECREATE=1 (aidc upgrade mcp): a pod the apply does not replace is restarted, so it
    # pulls an image built again under its tag, whether or not this machine has a record of it.
    local was="" now=""
    if [ "${AIDC_MCP_RECREATE:-}" = 1 ] && [ "$state" != "NOT RUNNING" ]; then
        was=$(k8s_get "$ns" deployment "$K8S_MCP_NAME" -o 'jsonpath={.metadata.generation}') \
            || die "cannot read your MCP server: the cluster did not answer (${was}; nothing was changed)"
    fi
    # shellcheck disable=SC2086  # one endpoint per word
    k8s_render_mcp "$sel" $eps | k8s_kubectl apply -f - >&2 || die "could not apply the MCP server"
    if [ -n "$was" ]; then
        now=$(k8s_get "$ns" deployment "$K8S_MCP_NAME" -o 'jsonpath={.metadata.generation}') || now="$was"
        if [ "$now" = "$was" ]; then
            k8s_kubectl -n "$ns" rollout restart "deployment/${K8S_MCP_NAME}" >&2 || die "could not restart the MCP server"
        fi
    fi
    k8s_kubectl -n "$ns" rollout status "deployment/${K8S_MCP_NAME}" --timeout=300s >&2 \
        || die "the MCP server did not become ready; see: kubectl -n ${ns} describe pod -l app=${K8S_MCP_NAME}"
    if [ "$state" = "NOT RUNNING" ]; then
        held="$target"
        incluster=$(mcp_incluster_api) \
            || die "your MCP server started, but its in-cluster API address could not be read, so it may not reach the API server: run aidc mcp start again (aidc mcp logs says more)"
        if ! printf '%s\n' "$eps" | grep -xF "$incluster" >/dev/null; then
            eps=$(mcp_add_endpoints "$eps" "$incluster")
            # shellcheck disable=SC2086  # one endpoint per word
            k8s_render_mcp "$sel" $eps | k8s_kubectl apply -f - >/dev/null \
                || die "could not let the MCP server reach the API server at ${incluster}"
        fi
    fi
    # Said once the in-cluster address is in (a new server's is known only now), so a first
    # start and a later one name the same addresses: those its policy holds.
    info "your MCP server may reach the API server at $(printf '%s' "$eps" | paste -sd' ' -) only"
    reach_err=$(mktemp) || die "cannot make a temporary file"
    # shellcheck disable=SC2086  # one endpoint per word
    reach=$(mcp_reachable_endpoint $api_eps 2>"$reach_err") \
        || die "your MCP server's pod reaches the API server at none of $(printf '%s' "$api_eps" | paste -sd' ' -) ($(cat "$reach_err"; rm -f "$reach_err")): set kubernetes.api_endpoints to the API server's <ipv4>:<port> as pods in the cluster reach it, then aidc mcp start again"
    rm -f "$reach_err"
    [ "$reach" = "$first" ] || info "your MCP server's pod does not reach the API server at ${first}: it uses ${reach}"
    if [ "$reach" != "$target" ]; then
        k8s_render_mcp_config "$reach" | k8s_kubectl apply -f - >/dev/null \
            || die "could not write the MCP server's config"
    fi
    if [ "$reach" != "$held" ] || [ -n "$tok_set" ]; then
        [ -z "$tok_set" ] || info "restarting your MCP server to take the token"
        k8s_kubectl -n "$ns" rollout restart "deployment/${K8S_MCP_NAME}" >/dev/null \
            || die "could not restart the MCP server onto ${reach}"
        k8s_kubectl -n "$ns" rollout status "deployment/${K8S_MCP_NAME}" --timeout=300s >&2 \
            || die "the MCP server did not become ready; see: kubectl -n ${ns} describe pod -l app=${K8S_MCP_NAME}"
    fi
    # A Postgres store no longer configured keeps no way out to it.
    if [ -z "${K8S_MCP_L3_IP:-}" ]; then
        k8s_kubectl -n "$ns" delete networkpolicy "${K8S_MCP_NAME}-state-l3" --ignore-not-found >/dev/null \
            || err "could not remove the server's old Postgres egress: the cluster did not answer"
    fi
    # Nor does a collector no longer sent to.
    if [ -z "${K8S_MCP_OTEL_IP:-}" ]; then
        k8s_kubectl -n "$ns" delete networkpolicy "${K8S_MCP_NAME}-otel" --ignore-not-found >/dev/null \
            || err "could not remove the server's old way out to a collector: the cluster did not answer"
    fi
    # Nor does a messaging service no longer set.
    if [ -z "${K8S_MCP_MESSAGES_IP:-}" ]; then
        k8s_kubectl -n "$ns" delete networkpolicy "${K8S_MCP_NAME}-messages" --ignore-not-found >/dev/null \
            || err "could not remove the server's old way out to a messaging service: the cluster did not answer"
    fi
    # A mesh no longer served keeps no way out to its NATS.
    if [ -z "${K8S_MCP_NATS_IP:-}" ]; then
        k8s_kubectl -n "$ns" delete networkpolicy "${K8S_MCP_NAME}-nats" --ignore-not-found >/dev/null \
            || err "could not remove the server's old NATS egress: the cluster did not answer"
    fi
    # A callback no longer configured keeps no way out.
    if [ -z "${K8S_MCP_CALLBACK_IP:-}" ]; then
        k8s_kubectl -n "$ns" delete networkpolicy "${K8S_MCP_NAME}-callback" --ignore-not-found >/dev/null \
            || err "could not remove the server's old callback egress: the cluster did not answer"
    fi
    # On the user's network when the config asks (an Ingress on the pages' class and
    # certificate); its removal when it no longer does.
    if [ "$expose" = ingress ]; then
        # Stopped (Ctrl-C, kill, a dropped ssh session) between applying the Ingress and its
        # name's check, the unchecked Ingress goes: never left up unverified.
        trap 'if mcp_expose_remove; then err "stopped before its name was checked: the server'"'"'s Ingress is removed"; fi; exit 130' INT TERM HUP
        k8s_render_mcp_expose | k8s_kubectl apply -f - >/dev/null \
            || die "the cluster did not take the server's Ingress at $(k8s_mcp_host)"
        mcp_expose_verify || exit 1
        trap - INT TERM HUP
    elif [ "$expose" != keep ]; then
        mcp_expose_remove || err "(mcp.kubernetes.expose is off, so it should not be there)"
    fi
    mcp_callback_check
    [ "${AIDC_MCP_SESSION_CREATE:-}" != true ] || aidc_messages_server_release k8s   # its pod may be the one that ran
    mcp_status
}

# _mcp_probe <ip> <port>: whether the running server's pod opens <ip>:<port>, through the egress
# its policies allow now: 0 opened, 3 refused (reached, nothing listening), 4 not reached (a
# timeout or no route), anything else the exec itself (MCP_PROBE_OUT: what the pod said).
_mcp_probe() {
    local rc=0
    MCP_PROBE_OUT=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_MCP_NAME}" -c mcp -- python -c \
        'import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), 5).close()
except ConnectionRefusedError:
    sys.exit(3)
except OSError as e:
    print(type(e).__name__, e)
    sys.exit(4)' "$1" "$2" 2>&1) || rc=$?
    return "$rc"
}

# mcp_callback_check: asks the running server's pod whether it can open the orchestrator's
# callback (K8S_MCP_CALLBACK_IP:_PORT), through the same egress rule its replies take. Unreached,
# it says so with what to set: session_send and session_invoke_async replies would never arrive,
# while every call that waits for its answer still works. Never fails the start.
mcp_callback_check() {
    local rc=0 where
    [ -n "${K8S_MCP_CALLBACK_IP:-}" ] || return 0
    # Asked of the pod this start made, not one it is replacing.
    k8s_kubectl -n "$ns" rollout status "deployment/${K8S_MCP_NAME}" --timeout=120s >/dev/null 2>&1 || true
    _mcp_probe "$K8S_MCP_CALLBACK_IP" "$K8S_MCP_CALLBACK_PORT" || rc=$?
    where="${K8S_MCP_CALLBACK_HOST:-$K8S_MCP_CALLBACK_IP} at ${K8S_MCP_CALLBACK_IP}:${K8S_MCP_CALLBACK_PORT}"
    case "$rc" in
        0) info "callback: the server reaches ${where}"; return 0 ;;
        3) err "callback: the server reaches ${where}, but nothing answers there (connection refused): the address is right, and replies cannot be delivered until your orchestrator listens there"; return 0 ;;
        4) err "callback: the server cannot reach ${where} from the cluster (${MCP_PROBE_OUT%%$'\n'*}): replies to session_send and session_invoke_async will not arrive. Set mcp.kubernetes.callback_address to the address the cluster reaches it at, then aidc mcp start again"; return 0 ;;
    esac
    err "callback: could not ask the server whether it reaches ${K8S_MCP_CALLBACK_IP}:${K8S_MCP_CALLBACK_PORT} ($(printf '%s' "$MCP_PROBE_OUT" | tail -n1))"
    return 0
}

# mcp_shared_settings_check: what the running server was started with that this machine's config
# does not name, and that a start from here would take away: its callback (every reply), its mesh
# face's NATS, its Postgres state store, its traces and its messaging service, each known by its own egress policy. Any of them:
# refused, naming each, before anything changes. The one list of such settings; expose and
# session_create are kept instead (mcp_start), as nothing about them is this machine's own.
mcp_shared_settings_check() {
    local entry suffix key have held missing=""
    for entry in "callback|orchestrator.callback_url|${K8S_MCP_CALLBACK_IP:-}" \
            "nats|mcp.faces with the mesh's mcp.mesh_* settings|${K8S_MCP_NATS_IP:-}" \
            "state-l3|mcp.state_l3_url_file|${K8S_MCP_L3_IP:-}" \
            "otel|mcp.otel_endpoint|${K8S_MCP_OTEL_IP:-}" \
            "messages|aidc messages service|$(aidc_messages_env)"; do
        suffix="${entry%%|*}" have="${entry##*|}" key="${entry#*|}" key="${key%|*}"
        [ -z "$have" ] || continue
        held=$(k8s_get "$ns" networkpolicy "${K8S_MCP_NAME}-${suffix}" -o name) \
            || die "cannot read what your MCP server runs with: the cluster did not answer (${held}; nothing was changed)"
        [ -z "$held" ] || missing="${missing:+${missing}; }${key}"
    done
    [ -z "$missing" ] && return 0
    die "your MCP server runs with what this machine's config does not set (${missing}), from the machine that started it: a start from here would take it away. Set it here as there, then aidc mcp start again (aidc mcp stop first to drop it on purpose); nothing was changed"
}

# mcp_callback_guard: a running server keeps the callback address it reaches when this start's
# (K8S_MCP_CALLBACK_IP) is one the cluster does not reach. The server is shared by every machine
# of the user, and each resolves the callback for itself, so a start from a machine that resolves
# it to an address the cluster has no route to would otherwise stop every reply, saying so only
# after. The new address is let out for the asking (its policy beside the old), asked from the
# running pod, and kept unless it times out where the old one opens; refused, or not asked, it
# stands.
mcp_callback_guard() {
    local held old oldport rc=0
    [ -n "${K8S_MCP_CALLBACK_IP:-}" ] || return 0
    # An address the config names is the user's own word for where the cluster reaches it.
    [ -z "$(_k8s_cfg '.mcp.kubernetes.callback_address')" ] || return 0
    held=$(k8s_get "$ns" networkpolicy "${K8S_MCP_NAME}-callback" \
        -o 'jsonpath={.spec.egress[0].to[0].ipBlock.cidr} {.spec.egress[0].ports[0].port}' 2>/dev/null) || return 0
    old="${held%%/*}" oldport="${held##* }"
    aidc_egress_is_ipv4 "$old" && k8s_port_ok "$oldport" || return 0
    [ "${old}:${oldport}" != "${K8S_MCP_CALLBACK_IP}:${K8S_MCP_CALLBACK_PORT}" ] || return 0
    k8s_render_mcp_callback "${old}:${oldport}" "${K8S_MCP_CALLBACK_IP}:${K8S_MCP_CALLBACK_PORT}" \
        | k8s_kubectl apply -f - >/dev/null 2>&1 || return 0
    _mcp_probe "$K8S_MCP_CALLBACK_IP" "$K8S_MCP_CALLBACK_PORT" || rc=$?
    [ "$rc" = 4 ] || return 0
    _mcp_probe "$old" "$oldport" || return 0
    err "callback: the cluster does not reach ${K8S_MCP_CALLBACK_HOST:-the callback} at ${K8S_MCP_CALLBACK_IP}:${K8S_MCP_CALLBACK_PORT}, as this machine resolves it; the server keeps ${old}:${oldport}, which it reaches (mcp.kubernetes.callback_address on this machine sets the address the cluster reaches it at)"
    K8S_MCP_CALLBACK_IP="$old" K8S_MCP_CALLBACK_PORT="$oldport"
    export K8S_MCP_CALLBACK_IP K8S_MCP_CALLBACK_PORT
}

mcp_stop() {
    local state rc=0
    state=$(mcp_state) || rc=$?
    [ "$rc" = 0 ] || die "cannot tell whether your MCP server runs: ${state}"
    if [ "$state" = "NOT RUNNING" ]; then
        info "your MCP server is not running"
        return 0
    fi
    # The Service stays: sessions' policy sidecars hold its address for the taint webhook.
    info "stopping your MCP server in ${ns} (its state, token, Service and transcripts are kept)"
    k8s_deployment_stop "$ns" "$K8S_MCP_NAME" ingress || die "could not stop the MCP server"
}

mcp_status() {
    local state rc=0 last why host
    state=$(mcp_state) || rc=$?
    printf 'aidc-mcp (kubernetes, %s): %s\n' "$ns" "$state"
    [ "$rc" = 0 ] || return 0
    printf '  token file:  %s (start sets Secret %s from it)\n' "$TOKEN_FILE" "$K8S_MCP_TOKEN_SECRET"
    aidc_mcp_token_shared_note
    printf '  state:       claim %s\n' "$K8S_MCP_STATE_CLAIM"
    [ "$state" = "NOT RUNNING" ] && return 0
    printf '  in cluster:  http://%s.%s.svc:%s/mcp (from any namespace but %s)\n' \
        "$K8S_MCP_NAME" "$ns" "$K8S_MCP_PORT" "$ns"
    if host=$(k8s_get "$ns" ingress "$K8S_MCP_NAME" -o 'jsonpath={.spec.rules[0].host}'); then
        [ -z "$host" ] || printf '  network:     https://%s/mcp\n' "$(printf '%s' "$host" | aidc_printable)"
    fi
    if [ "$state" = STARTING ]; then
        # Not ready: a pod still starting, or one that cannot (an image not built yet, a crash).
        why=$(k8s_get "$ns" pod -l "app=${K8S_MCP_NAME}" \
            -o 'jsonpath={range .items[*]}{.status.containerStatuses[0].state.waiting.reason}{" "}{end}' 2>/dev/null || true)
        why=$(printf '%s' "$why" | tr -s ' ' | sed 's/^ //; s/ $//' | aidc_printable)
        [ -z "$why" ] || printf '  waiting:     %s (see: aidc mcp logs)\n' "$why"
        return 0
    fi
    [ "$state" = RUNNING ] || return 0
    # The store and the access log share the claim; a full claim stops delivery, not only logging.
    k8s_claim_use "$ns" "$K8S_MCP_NAME" mcp "$K8S_MCP_STATE_DIR" "state claim" "a full claim stops replies; raise kubernetes.mcp_state_size, then aidc mcp start"
    python3 -B "$AIDC_SCRIPTS/mcp_connect.py" status || true
    # What the server says of itself: its faces, the mesh face's state, failed audit publishes
    # and deliveries (its /status, read in its pod with its own token)
    local said
    if said=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_MCP_NAME}" -c mcp -- sh -c "$MCP_STATUS_SCRIPT" sh "$(mcp_status_jq)" </dev/null 2>/dev/null); then
        printf '%s\n' "$said" | aidc_printable
    else
        printf '  faces:       (the server did not answer /status)\n'
    fi
    if last=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_MCP_NAME}" -c mcp -- tail -n1 "${K8S_MCP_STATE_DIR}/access.log" </dev/null 2>/dev/null); then
        [ -z "$last" ] || printf '  last event:  %s\n' "$(printf '%s' "$last" | head -c 200 | aidc_printable)"
    fi
}

mcp_logs() { k8s_deployment_logs "$ns" "$K8S_MCP_NAME" mcp "${1:-}"; }

mcp_token() {
    local tok rc=0
    case "${1:-}" in
        rotate)
            tok=$(aidc_mcp_token_new) || exit 1
            k8s_kubectl -n "$ns" delete secret "$K8S_MCP_TOKEN_SECRET" --ignore-not-found >/dev/null \
                || die "could not remove the old token: the cluster did not answer (nothing changed)"
            k8s_render_mcp_token "$tok" | k8s_kubectl create -f - >/dev/null \
                || die "the old token is gone but the cluster did not take the new one: run aidc mcp token rotate again"
            aidc_mcp_token_file_write "$tok" || exit 1
            info "wrote the new token to ${TOKEN_FILE}"
            if [ "$(mcp_state 2>/dev/null || true)" != "NOT RUNNING" ]; then
                info "restarting your MCP server to take the new token"
                k8s_kubectl -n "$ns" rollout restart "deployment/${K8S_MCP_NAME}" >/dev/null \
                    || die "could not restart the MCP server: it takes the new token within a minute, from its Secret"
                k8s_kubectl -n "$ns" rollout status "deployment/${K8S_MCP_NAME}" --timeout=300s >&2 \
                    || err "the MCP server did not come back ready; see: aidc mcp logs"
            fi
            printf '%s\n' "$tok"
            ;;
        show)
            # The token file is the source (a cluster start puts it into the Secret), so it is
            # what callers use; the Secret can lag it until the next start (a file copied in).
            # (Another user's, CLI-32: the Secret, since anyone who works as them may have rotated it.)
            tok=""
            [ -n "${AIDC_ACT_AS:-}" ] || tok=$(aidc_mcp_token_file_read) || exit 1
            if [ -n "$tok" ]; then printf '%s\n' "$tok"; return 0; fi
            tok=$(mcp_token_read) || rc=$?
            [ "$rc" = 0 ] || die "cannot read your MCP token in ${ns}: the cluster did not answer"
            [ -n "$tok" ] || die "no MCP token in ${ns}: run 'aidc mcp start' first"
            printf '%s\n' "$tok"
            ;;
        ""|help|-h|--help)
            printf 'aidc mcp token rotate   - a new token, the server restarted, the token printed\n'
            printf 'aidc mcp token show     - print the current token\n' ;;
        *) die "unknown 'aidc mcp token' verb: ${1}" ;;
    esac
}

VERB="${1:-}"
shift || true
case "$VERB" in ""|help|-h|--help) usage; exit 0 ;; esac
k8s_require || exit 1
TOKEN_FILE=$(aidc_mcp_token_file)
ns=$(k8s_user_ns "$AIDC_K8S_USER")
case "$VERB" in
    start)  mcp_start "$@" ;;
    stop)   mcp_stop "$@" ;;
    status) mcp_status "$@" ;;
    logs)   mcp_logs "$@" ;;
    token)  mcp_token "$@" ;;
    connect|disconnect) exec python3 -B "$AIDC_SCRIPTS/mcp_connect.py" "$VERB" "$@" ;;
    *) err "unknown 'aidc mcp' verb: ${VERB} (try: aidc mcp help)"; exit 2 ;;
esac
