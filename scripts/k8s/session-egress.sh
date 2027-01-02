#!/usr/bin/env bash
# aidc egress <session> add|rm|ls|clear (a Kubernetes session): TCP relays, live (NET-15).
#
# The cluster form of Docker's `aidc egress` (scripts/k8s/net.sh says how a relay is made). Live
# changes never touch the dev pod: a relay is its own Deployment, Service and NetworkPolicies, and
# its name goes into the session's names responder, which reloads within seconds (owner's Q-K9
# call: no restart). Changing a host's ports re-makes its relay, dropping its open connections,
# as on Docker. Unlike Docker, a relay declared at create can be changed here too: nothing has to
# be recreated for it.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=net.sh
. "$AIDC_SCRIPTS/k8s/net.sh"

usage() {
    cat <<'EOF'
aidc egress <session> <subcommand> [args]     (on a cluster)

Let the session reach one TCP destination this machine can reach -- a database on
the LAN or a VPN -- without giving it a route out. The session connects to the same
host:port it would outside, directly or through its proxy (HTTPS_PROXY); a relay in the
cluster forwards to that one address and port, and every connection is logged to the
session's audit trail.

Subcommands:
  add   <host:port>   relay a destination (resolved on this machine now);
                      '*.<domain>:<port>' relays the domain and every name under it
                      to its own name's address
  rm    <host:port>   stop relaying it
  ls                  list the session's relays
  clear               remove every relay of the session

Changes are live: the session keeps running, and the name resolves in it within seconds.
EOF
}

NAME="${1:-}"
case "$NAME" in ''|-h|--help) usage; exit 0 ;; esac
shift
SUBVERB="${1:-}"
[ -n "$SUBVERB" ] || { usage >&2; exit 2; }
shift
validate_session_name "$NAME"
k8s_require || exit 1
k8s_is_git_session "$NAME" && die "git is your git agent (the git container), not a session with relays"
ns=$(k8s_user_ns "$AIDC_K8S_USER")
k8s_require_session "$ns" "$NAME"

# relay_for <host>: the relay row of the session for <host> (k8s_relays), or nothing.
relay_for() {
    local rows
    rows=$(k8s_relays "$ns" "$NAME") || die "cannot read ${NAME}'s relays: the cluster did not answer (${rows})"
    printf '%s\n' "$rows" | awk -F'|' -v h="$1" '$3 == h { print; exit }'
}

# names_now: write the names, saying so when it could not (the relay works by address meanwhile).
names_now() {
    k8s_names_sync "$ns" "$NAME" \
        || die "the relay is in place, but its name could not be written into ${NAME}'s names responder; run the command again"
}

# proxy_relays: whether the session's squid takes its relays (a proxy made from 2.0.0-beta.13 on,
# or brought along by aidc upgrade). An older one serves relayed names to direct clients only, and
# no domain relay at all. Unknown (the cluster did not answer) counts as yes: nothing to advise.
proxy_relays() {
    local v
    v=$(k8s_get "$ns" deployment "${NAME}-proxy" \
        -o 'jsonpath={.spec.template.spec.containers[?(@.name=="squid")].env[?(@.name=="AIDC_SQUID_RELAYS")].value}' 2>/dev/null) \
        || return 0
    [ -n "$v" ]
}

# apply_relay <host> <ip> <kind> <port>...: make or re-make the relay.
apply_relay() {
    local host="$1" ip="$2" kind="$3" audit sel made said try
    shift 3
    audit=$(k8s_get "$ns" statefulset "${NAME}-dev" -o jsonpath='{.metadata.annotations.aidc/audit}') \
        || die "cannot read ${NAME}: the cluster did not answer (${audit})"
    [ -n "$audit" ] || die "cannot find ${NAME}'s audit claim (its StatefulSet has no aidc/audit annotation)"
    sel=$(k8s_node_selector) || exit 1
    made=$(k8s_render_relay "$NAME" "$host" "$ip" "$kind" "$audit" "$sel" "$@") || exit 1
    for try in 1 2 3; do
        if said=$(printf '%s\n' "$made" | k8s_kubectl apply -f - 2>&1); then
            printf '%s\n' "$said" >&2; said=""; break
        fi
        # Another command made it at the same moment (messages that join by themselves, another machine).
        case "$said" in *"(AlreadyExists)"*) [ "$try" = 3 ] || sleep 1 ;; *) break ;; esac
    done
    [ -z "$said" ] || die "the cluster did not take the relay for ${host}: $(printf '%s\n' "$said" | tail -n 1)"
    k8s_kubectl -n "$ns" rollout status "deployment/$(k8s_relay_name "$NAME" "$host")" --timeout=120s >&2 \
        || die "the relay for ${host} did not become ready; see kubectl -n ${ns} describe deployment $(k8s_relay_name "$NAME" "$host")"
}

# remove_relay <host>: the relay's Deployment, Service and policies.
remove_relay() {
    local n
    n=$(k8s_relay_name "$NAME" "$1")
    k8s_kubectl -n "$ns" delete "deployment/${n}" "service/${n}" "networkpolicy/${n}" "networkpolicy/${n}-dev" "networkpolicy/${n}-proxy" \
        --ignore-not-found >&2 || die "the cluster did not remove the relay for ${1}"
}

# What aidc adds for messages by itself (k8s/connector.sh) is marked with its port, as on Docker (cmd-egress.sh). The
# mark is set beside what is applied, so a relay made again keeps it.
FOR="${AIDC_EGRESS_FOR:-}"
messages_port() {
    k8s_get "$ns" deployment "$(k8s_relay_name "$NAME" "$1")" -o 'jsonpath={.metadata.annotations.aidc/egress-messages}' 2>/dev/null || true
}
# mark_messages <host> <port, or nothing to take it away>
mark_messages() {
    local mark="aidc/egress-messages${2:+=}${2:--}"
    k8s_kubectl -n "$ns" annotate --overwrite "deployment/$(k8s_relay_name "$NAME" "$1")" \
        "$mark" </dev/null >/dev/null || die "the cluster did not take whose relay ${1} is"
}

do_add() {
    local spec="${1:-}" row kind ports ip why port moved=""
    [ -n "$spec" ] || die "add requires host:port (e.g. db.internal.example:5432)"
    k8s_untainted "$ns" "$NAME" || exit 1
    aidc_egress_parse "$spec" || die "invalid destination: ${spec}"
    local host="$AIDC_EGRESS_HOST" want="$AIDC_EGRESS_PORT"
    row=$(relay_for "$host")
    kind=$(printf '%s' "$row" | cut -d'|' -f2)
    ports=$(printf '%s' "$row" | cut -d'|' -f5)
    for port in $ports; do
        [ "$port" = "$want" ] || continue
        if [ "$FOR" != messages ] && [ "$(messages_port "$host")" = "$want" ]; then
            mark_messages "$host"
            info "${host}:${want} was there for messages only: it is yours now"
        fi
        # It follows its name to another address.
        if ! ip=$(aidc_egress_resolve "$host") \
                || { k8s_cluster_side_ip "$ip"; [ "$K8S_CLUSTER_SIDE_IP" = "$(printf '%s' "$row" | cut -d'|' -f4)" ]; }; then
            info "${host}:${want} is already relayed (${kind})"
            return 0
        fi
        info "${host} is at another address now"
        ports=$(printf '%s\n' $ports | grep -vx -- "$want" | tr '\n' ' ') || true
        moved=1
    done
    ip=$(aidc_egress_resolve_explained "$host") || die "egress: ${host} has no address to relay to"
    # A host that is this machine is relayed to the address the cluster reaches it at.
    k8s_cluster_side_ip "$ip"; ip="$K8S_CLUSTER_SIDE_IP"
    case "$K8S_CLUSTER_SIDE" in
        moved) info "egress: ${host} is this machine: the cluster reaches it at ${ip}, the address this machine reaches the cluster from" ;;
        unread) info "egress: ${host} is this machine, and which of its addresses the cluster reaches could not be read here: ${ip} is used" ;;
    esac
    if why=$(aidc_egress_refusal "$ip" "$want" ""); then die "refusing ${spec}: ${why}"; fi
    [ -z "$row" ] || info "adding port ${want} to the relay for ${host}: its open connections will drop"
    # shellcheck disable=SC2086  # one port per word
    apply_relay "$host" "$ip" "${kind:-live}" $ports "$want"
    if [ "$FOR" = messages ] && [ -z "$moved" ]; then mark_messages "$host" "$want"; fi
    names_now
    info "egress: $(k8s_relay_reach_as "$NAME" "$host"):${want} -> ${ip}:${want} (live; every connection logged to the audit trail)"
    if ! proxy_relays; then
        info "WARNING: ${NAME}'s proxy is from before aidc 2.0.0-beta.13: it is reached directly only (not through the proxy settings)$(aidc_egress_is_wild "$host" && printf ', and a domain relay not at all'); aidc upgrade ${NAME} brings its proxy along"
        return 0
    fi
    if ! k8s_names_wait "$ns" "$NAME" "$(aidc_egress_apex "$(k8s_relay_reach_as "$NAME" "$host")")" 30; then
        info "WARNING: $(aidc_egress_apex "$(k8s_relay_reach_as "$NAME" "$host")") does not resolve in ${NAME} yet; it should within a minute"
    fi
}

do_rm() {
    local spec="${1:-}" row kind ip ports left="" port found=0 mark
    [ -n "$spec" ] || die "rm requires host:port"
    aidc_egress_parse "$spec" || die "invalid destination: ${spec}"
    local host="$AIDC_EGRESS_HOST" want="$AIDC_EGRESS_PORT"
    row=$(relay_for "$host")
    [ -n "$row" ] || { info "${host}:${want} is not relayed (already gone?)"; return 0; }
    kind=$(printf '%s' "$row" | cut -d'|' -f2)
    ip=$(printf '%s' "$row" | cut -d'|' -f4)
    ports=$(printf '%s' "$row" | cut -d'|' -f5)
    for port in $ports; do
        if [ "$port" = "$want" ]; then found=1; else left="${left:+${left} }${port}"; fi
    done
    [ "$found" = 1 ] || { info "${host}:${want} is not relayed (already gone?)"; return 0; }
    mark=$(messages_port "$host")
    if [ "$FOR" = messages ] && [ "$mark" != "$want" ]; then return 0; fi   # a person's
    # A tainted session gets no way out back (SEC-06): re-making its relay with the ports left
    # would undo the freeze that cut it, so the whole relay goes.
    if [ -n "$left" ] && ! k8s_untainted "$ns" "$NAME" 2>/dev/null; then
        info "${NAME} is tainted (or its taint cannot be read): the whole relay for ${host} is removed, not re-made with port(s) ${left}"
        left=""
    fi
    if [ -n "$left" ]; then
        info "keeping ${host} port(s) ${left}: the relay restarts and its open connections will drop"
        # shellcheck disable=SC2086  # one port per word
        apply_relay "$host" "$ip" "$kind" $left
        if [ "$mark" = "$want" ]; then mark_messages "$host"; fi
    else
        remove_relay "$host"
    fi
    names_now
    info "removed relay for ${host}:${want}"
}

do_ls() {
    local lines
    lines=$(k8s_relays_describe "$ns" "$NAME")
    [ -n "$lines" ] || { printf 'no TCP egress relays for session %s\n' "$NAME"; return 0; }
    printf '%-9s  %-40s  %s\n' KIND "REACH AS" "FORWARDS TO"
    printf '%s\n' "$lines"
}

do_clear() {
    local rows n=0 name kind host rest
    rows=$(k8s_relays "$ns" "$NAME") || die "cannot read ${NAME}'s relays: the cluster did not answer (${rows})"
    while IFS='|' read -r name kind host rest; do
        [ -n "$name" ] || continue
        remove_relay "$host"
        n=$((n + 1))
        : "$kind" "$rest"
    done <<<"$rows"
    [ "$n" -gt 0 ] || { printf 'no relays to clear for session %s\n' "$NAME"; return 0; }
    names_now
    info "removed ${n} relay(s) for session ${NAME}"
}

case "$SUBVERB" in
    add) do_add "$@" ;;
    rm) do_rm "$@" ;;
    ls) do_ls ;;
    clear) do_clear ;;
    -h|--help) usage ;;
    *) err "unknown subverb: ${SUBVERB}"; usage >&2; exit 2 ;;
esac
