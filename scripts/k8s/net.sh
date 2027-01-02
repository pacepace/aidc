# shellcheck shell=bash
# A Kubernetes session's ways out besides its squid, and the names it resolves (NET-15, NET-13's
# cluster form, per-session DNS): docs/design-12-kubernetes.md, "Egress".
#
# The dev pod has no cluster DNS. Its one nameserver is the `names` container of its own proxy
# pod: dnsmasq with no upstream, answering only the names aidc writes into its hosts file (on the
# session's state claim, so a replaced proxy pod keeps them) and refusing everything else, so a
# lookup still cannot leave around squid. aidc writes there:
#   - each TCP egress relay's name (the destination's own name, so TLS hostname checks pass);
#   - the Services of each namespace the session was given with --network.
# Writing the file never restarts the dev pod: `aidc egress add` and `aidc network add` are live.
#
# A relay is one Deployment per destination host (socat from the forwarder image, one listener
# per port, every connection logged to the session's audit claim), a ClusterIP Service, and three
# NetworkPolicies: the dev pod and the session's proxy pod may open those ports on the relay, and
# the relay takes connections only from those two and may open only <ip>/32 on those ports. The
# dev pod reaches it directly, and through squid too: squid's resolver answers a relayed name
# with the relay, and squid lets a relayed name through its public-only rule (owner ruling
# 2026-12-04: an HTTP client that uses the proxy settings got squid's refusal). An IPv4 destination
# has no name squid could be sent to the relay by: with its relay, the proxy pod may open that
# address and those ports itself, and squid lets the address through, as on Docker, where a
# session's squid reaches private addresses. A domain relay
# (*.example.org) does this for the domain and every name under it.
#
# Sourced after lib.sh and manifests.sh; uses lib/egress.sh's pure helpers.

# Loads lib.sh itself when the caller has not, so it never calls a helper it has not loaded
# (tests/unit/test-lib-self-contained.sh).
# shellcheck source=lib.sh
declare -F k8s_load_settings >/dev/null || . "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/k8s/lib.sh"
# shellcheck source=manifests.sh
declare -F k8s_node_selector >/dev/null || . "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=../lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"

# k8s_relay_name <session> <host>: the relay's object name. A DNS label: the session, "-egress-"
# and the host's slug, or a hash of the host when that is longer than 63 characters.
k8s_relay_name() {
    local n
    n="${1}-egress-$(aidc_egress_slug "$2")"
    if [ "${#n}" -gt 63 ]; then
        n="${1}-egress-$(printf '%s' "$2" | cksum | cut -d' ' -f1)"
    fi
    printf '%s' "$n"
}

# k8s_relay_reach_as <session> <host>: the name the session connects to. A host name is its own
# name; an IPv4 destination has none to borrow, so the session uses the relay's name, as on
# Docker (aidc_egress_reach_as).
k8s_relay_reach_as() { aidc_egress_reach_as "$1" "$2"; }

# k8s_render_relay <session> <host> <ip> <kind> <audit-claim> <node-selector-json> <port>...:
# the relay's Deployment, Service and NetworkPolicies.
k8s_render_relay() {
    local session="$1" host="$2" ip="$3" kind="$4" audit="$5" sel="$6" ns name img labels script port
    shift 6
    local itself=""
    if aidc_egress_is_ipv4 "$host"; then itself=", {ipBlock: {cidr: ${ip}/32}}"; fi
    ns=$(k8s_user_ns "$AIDC_K8S_USER")
    name=$(k8s_relay_name "$session" "$host")
    img="${AIDC_K8S_REGISTRY_PULL}/aidc/forwarder:${AIDC_VERSION_TAG}"
    labels="${K8S_MANAGED_BY}, aidc/user: ${AIDC_K8S_USER}, aidc/session: ${session}"
    script=$(aidc_egress_script "$host" "$ip" "$@")
    local svc_ports="" pol_ports=""
    for port in "$@"; do
        svc_ports="${svc_ports}    - {name: p${port}, port: ${port}, targetPort: ${port}}
"
        pol_ports="${pol_ports}{protocol: TCP, port: ${port}}, "
    done
    pol_ports="[${pol_ports%, }]"
    cat <<EOF
---
apiVersion: v1
kind: Service
metadata:
  name: ${name}
  namespace: ${ns}
  labels: {${labels}, app: egress}
spec:
  selector: {aidc/session: ${session}, app: egress, aidc/relay: ${name}}
  ports:
${svc_ports%$'\n'}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ${name}-dev, namespace: ${ns}, labels: {${labels}, app: egress}}
spec:
  podSelector: {matchLabels: {aidc/session: ${session}, app: dev}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {aidc/relay: ${name}}}}]
      ports: ${pol_ports}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ${name}-proxy, namespace: ${ns}, labels: {${labels}, app: egress}}
spec:
  podSelector: {matchLabels: {aidc/session: ${session}, app: proxy}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {aidc/relay: ${name}}}}${itself}]
      ports: ${pol_ports}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ${name}, namespace: ${ns}, labels: {${labels}, app: egress}}
spec:
  podSelector: {matchLabels: {aidc/relay: ${name}}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {aidc/session: ${session}, app: dev}}}, {podSelector: {matchLabels: {aidc/session: ${session}, app: proxy}}}]
      ports: ${pol_ports}
  egress:
    - to: [{ipBlock: {cidr: ${ip}/32}}]
      ports: ${pol_ports}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${name}
  namespace: ${ns}
  labels: {${labels}, app: egress, aidc/relay: ${name}}
  annotations:
    aidc/egress-host: "${host}"
    aidc/egress-ip: "${ip}"
    aidc/egress-ports: "$*"
    aidc/egress-kind: "${kind}"
    aidc/egress-reach-as: "$(k8s_relay_reach_as "$session" "$host")"
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {aidc/session: ${session}, app: egress, aidc/relay: ${name}}}
  template:
    metadata: {labels: {${labels}, app: egress, aidc/relay: ${name}}}
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      nodeSelector: ${sel}
      tolerations: ${AIDC_K8S_TOLERATIONS}
      # It mounts the session's audit claim (ReadWriteOnce), which the proxy pod holds: on the
      # proxy pod's node, so a node pool with more than one node does not leave it waiting on
      # a second attach.
      affinity:
        podAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector: {matchLabels: {aidc/session: ${session}, app: proxy}}
              topologyKey: kubernetes.io/hostname
      # It connects to an address, never a name: no DNS at all.
      dnsPolicy: None
      dnsConfig: {nameservers: [192.0.2.1]}
      containers:
        - name: relay
          image: ${img}
          imagePullPolicy: Always
          command: [/bin/sh, -c, $(jq -n --arg v "$script" '$v')]
          resources: {requests: {cpu: 10m, memory: 16Mi}}
          volumeMounts: [{name: audit, mountPath: /var/aidc/audit}]
      volumes:
        - {name: audit, persistentVolumeClaim: {claimName: ${audit}}}
EOF
}

# k8s_relays <namespace> <session>: one line per relay of the session,
# "name|kind|host|ip|ports|reach-as|ready" (ports space-separated; ready the Deployment's ready
# replicas, 0 when it is not relaying). Returns 2 (kubectl's last line on stdout) when the
# cluster did not answer.
k8s_relays() {
    local out
    out=$(k8s_get "$1" deployment -l "aidc/session=${2},app=egress" -o json) || { printf '%s' "$out"; return 2; }
    [ -n "$out" ] || return 0
    printf '%s' "$out" | jq -r '.items[] | [.metadata.name,
        (.metadata.annotations["aidc/egress-kind"] // "?"), (.metadata.annotations["aidc/egress-host"] // "?"),
        (.metadata.annotations["aidc/egress-ip"] // "?"), (.metadata.annotations["aidc/egress-ports"] // ""),
        (.metadata.annotations["aidc/egress-reach-as"] // "?"), ((.status.readyReplicas // 0) | tostring)] | join("|")' | sort
}

# k8s_relays_describe <namespace> <session>: the relays as display lines,
# "kind  reach-as:port -> ip:port  [not ready]".
k8s_relays_describe() {
    local rows name kind host ip ports reach ready port flag
    rows=$(k8s_relays "$1" "$2") || { printf 'unknown (the cluster did not answer: %s)\n' "$rows"; return 0; }
    while IFS='|' read -r name kind host ip ports reach ready; do
        [ -n "$name" ] || continue
        flag=""
        [ "$ready" != 0 ] || flag="  [not ready: kubectl -n ${1} describe deployment ${name}]"
        for port in $ports; do
            printf '%-9s  %-40s  %s%s\n' "$kind" "${reach}:${port}" "${ip}:${port}" "$flag"
        done
    done <<EOF_REL
${rows}
EOF_REL
}

# k8s_relays_refresh <namespace> <session>: every relay of the session rendered again by this
# version (its forwarder image, its policies), to the address and ports it was made for, then the
# session's names written again (aidc upgrade: the proxy pod it serves is this version's). Returns
# 1, saying why on stderr, when it could not.
k8s_relays_refresh() {
    local ns="$1" s="$2" rows audit sel name kind host ip ports reach ready
    rows=$(k8s_relays "$ns" "$s") || { printf 'cannot read the relays of %s: %s\n' "$s" "$rows" >&2; return 1; }
    if [ -n "$rows" ]; then
        audit=$(k8s_get "$ns" statefulset "${s}-dev" -o jsonpath='{.metadata.annotations.aidc/audit}') \
            || { printf 'cannot read %s: the cluster did not answer (%s)\n' "$s" "$audit" >&2; return 1; }
        [ -n "$audit" ] || { printf 'cannot find the audit claim of %s\n' "$s" >&2; return 1; }
        sel=$(k8s_node_selector) || return 1
        while IFS='|' read -r name kind host ip ports reach ready; do
            [ -n "$name" ] || continue
            : "$reach" "$ready"
            # shellcheck disable=SC2086  # one port per word
            k8s_render_relay "$s" "$host" "$ip" "$kind" "$audit" "$sel" $ports | k8s_kubectl apply -f - >/dev/null \
                || { printf 'the cluster did not take the relay for %s\n' "$host" >&2; return 1; }
        done <<EOF_REFRESH
${rows}
EOF_REFRESH
    fi
    k8s_names_sync "$ns" "$s"
}

# ---- networks: another namespace's services (NET-13's cluster form) ---------------------

# k8s_network_refusal <namespace>: why <namespace> may not be given to a session (printed, and
# returns 0), or returns 1 when it may. aidc's own namespaces hold the user's GitHub login, other
# users' sessions and the image registry; the system namespaces hold the API server's Service
# and the cluster's controllers.
k8s_network_refusal() {
    local n="$1"
    if ! k8s_valid_label "$n"; then printf '%s is not a namespace name' "'$n'"; return 0; fi
    case "$n" in
        kube-system|kube-public|kube-node-lease|default)
            printf '%s is a system namespace (the API server, the cluster'"'"'s controllers)' "$n"; return 0 ;;
        "${AIDC_K8S_PREFIX}"-*)
            printf '%s is one of aidc'"'"'s own namespaces (your git login, other sessions, the registry)' "$n"; return 0 ;;
    esac
    return 1
}

# k8s_network_ungranted <namespace>: why these credentials cannot give <namespace> to a session
# (printed, and returns 0), or returns 1 when they can. The session's names responder serves that
# namespace's Services, read with the user's credentials, which may list them only where an admin
# granted it (`aidc user allow-network <user> <namespace>`): a user's credentials reach no other
# namespace by themselves. An admin's credentials may anyway.
k8s_network_ungranted() {
    local a
    a=$(k8s_kubectl auth can-i list services -n "$1" 2>/dev/null </dev/null) || true
    [ "$a" = yes ] && return 1
    printf 'your credentials may not read the Services of %s: an admin grants it with `aidc user allow-network %s %s`' \
        "$1" "$AIDC_K8S_USER" "$1"
    return 0
}

# k8s_render_network <session> <namespace>: the NetworkPolicy that lets the session's dev pod
# reach every pod of <namespace>, on any port. That namespace's own policies may still refuse.
k8s_render_network() {
    local session="$1" target="$2" ns
    ns=$(k8s_user_ns "$AIDC_K8S_USER")
    cat <<EOF
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${session}-net-${target}
  namespace: ${ns}
  labels: {${K8S_MANAGED_BY}, aidc/user: ${AIDC_K8S_USER}, aidc/session: ${session}, app: network}
  annotations: {aidc/network: "${target}"}
spec:
  podSelector: {matchLabels: {aidc/session: ${session}, app: dev}}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ${target}}}}]
EOF
}

# k8s_networks <namespace> <session>: the namespaces the session was given, one per line (from
# its NetworkPolicies). Returns 2 when the cluster did not answer.
k8s_networks() {
    local out
    out=$(k8s_get "$1" networkpolicy -l "aidc/session=${2},app=network" -o json) || { printf '%s' "$out"; return 2; }
    [ -n "$out" ] || return 0
    printf '%s' "$out" | jq -r '.items[].metadata.annotations["aidc/network"] // empty' | sort -u
}

# ---- names ------------------------------------------------------------------------------

# k8s_names_hosts <namespace> <session>: the names the session's names responder serves, "<ip>
# <name>" a line: each relay's name ("*.<domain>" for a domain relay) with a third field,
# "relay", an IPv4 destination itself with "address" there, and each given namespace's Services as <svc>.<ns>, <svc>.<ns>.svc and
# <svc>.<ns>.svc.cluster.local. k8s_names_sync splits them into the files the responder reads.
# Returns 2, saying why on stderr, when a read failed: a partial file would drop names the
# session uses.
k8s_names_hosts() {
    local ns="$1" s="$2" out target
    out=$(k8s_get "$ns" service -l "aidc/session=${s},app=egress" -o json) \
        || { printf 'cannot read the relays: %s\n' "$out" >&2; return 2; }
    if [ -n "$out" ]; then
        # The Service's address, with the name from its Deployment's annotation (same name).
        local deps
        deps=$(k8s_get "$ns" deployment -l "aidc/session=${s},app=egress" -o json) \
            || { printf 'cannot read the relays: %s\n' "$deps" >&2; return 2; }
        [ -n "$deps" ] || deps='{"items":[]}'
        jq -rn --argjson svc "$out" --argjson dep "$deps" '
            ($dep.items | map({key: .metadata.name, value: (.metadata.annotations["aidc/egress-reach-as"] // "")}) | from_entries) as $reach
            | ($dep.items | map({key: .metadata.name, value: (.metadata.annotations["aidc/egress-host"] // "")}) | from_entries) as $host
            | $svc.items[] | select(.spec.clusterIP != null and .spec.clusterIP != "None")
            | select(($reach[.metadata.name] // "") != "")
            | "\(.spec.clusterIP) \($reach[.metadata.name]) relay",
              (($host[.metadata.name] // "") | select(test("^[0-9.]+$")) as $ip | "\($ip) \($ip) address")'
    fi
    local nets
    nets=$(k8s_networks "$ns" "$s") || { printf 'cannot read the networks: %s\n' "$nets" >&2; return 2; }
    for target in $nets; do
        out=$(k8s_get "$target" service -o json) \
            || { printf 'cannot read the services of %s: %s\n' "$target" "$out" >&2; return 2; }
        [ -n "$out" ] || continue
        printf '%s' "$out" | jq -r --arg n "$target" '.items[]
            | select(.spec.clusterIP != null and .spec.clusterIP != "None")
            | "\(.spec.clusterIP) \(.metadata.name).\($n) \(.metadata.name).\($n).svc \(.metadata.name).\($n).svc.cluster.local"'
    done
}

# k8s_names_sync <namespace> <session>: write the session's names into its names responder
# (aidc-names in the forwarder image, proxy/forwarder/aidc-names.sh), which reads them again as soon as they change: the hosts
# file (every name but a domain relay's), relay/domains ("<ip> <domain>" for each domain relay)
# and relay/relays (each relayed name and IPv4 address, "*.<domain>" for a domain relay, for squid). Each is
# written aside, then renamed into place, the relays last: squid lets a name through only once it
# resolves to its relay (a name removed goes from squid's list first in the same way, its old
# answer pointing at a relay that is gone). Returns 1, saying why on stderr, when it could not.
k8s_names_sync() {
    local ns="$1" s="$2" all hosts domains relays proxy
    all=$(k8s_names_hosts "$ns" "$s") || return 1
    hosts=$(printf '%s\n' "$all" | awk 'NF >= 2 && $2 !~ /^\*\./ { if ($3 == "relay") print $1, $2; else if ($3 != "address") print }')
    domains=$(printf '%s\n' "$all" | awk 'NF >= 2 && $2 ~ /^\*\./ { print $1, substr($2, 3) }')
    relays=$(printf '%s\n' "$all" | awk '$3 == "relay" || $3 == "address" { print $2 }')
    proxy=$(k8s_get "$ns" pod -l "aidc/session=${s},app=proxy" --field-selector=status.phase=Running -o name) \
        || { printf 'cannot find the proxy pod of %s: the cluster did not answer (%s)\n' "$s" "$proxy" >&2; return 1; }
    proxy="${proxy%%$'\n'*}"
    [ -n "$proxy" ] || { printf 'the proxy pod of %s is not running\n' "$s" >&2; return 1; }
    # One stream, three files: a line "== <file>" starts each. Two that write at once each have files of their own
    # ($$) until they are whole.
    { printf '== hosts\n%s\n== domains\n%s\n== relays\n%s\n' "$hosts" "$domains" "$relays"; } \
        | k8s_kubectl -n "$ns" exec -i "$proxy" -c names -- sh -c '
            umask 022; d=/var/aidc/names; mkdir -p "$d/relay" || exit 1
            awk -v d="$d" -v n="$$" '"'"'/^== / { f = $2; o = (f == "hosts") ? d "/.hosts." n : d "/relay/." f "." n; printf "" > o; next }
                 NF { print > o }'"'"' || exit 1
            mv "$d/.hosts.$$" "$d/hosts" && mv "$d/relay/.domains.$$" "$d/relay/domains" \
                && mv "$d/relay/.relays.$$" "$d/relay/relays"' >&2 \
        || { printf 'could not write the names of %s into its proxy pod\n' "$s" >&2; return 1; }
}

# k8s_names_wait <namespace> <session> <name> [seconds]: wait until <name> resolves in the dev
# pod (the responder reloads within seconds). Returns 1 when it did not.
k8s_names_wait() {
    local end
    end=$(( $(date +%s) + ${4:-30} ))
    while [ "$(date +%s)" -lt "$end" ]; do
        k8s_kubectl -n "$1" exec "${2}-dev-0" -c dev -- getent hosts "$3" </dev/null >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}
