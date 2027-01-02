#!/usr/bin/env bash
# Unit tests for a Kubernetes session's ports and ways out (W-K2): tunnels (K8S-14), LAN pages
# (K8S-15), TCP egress relays and the names responder (NET-15), --gpu (K8S-11), --dns and
# --network (K8S-01's cluster forms), clean-env.
#
# What these guard is the sandbox's edge: a relay that could reach more than its one address and
# port, a names responder that forwarded lookups, a page any pod could open, a login silently
# dropped, a tunnel that did not come back. kubectl is a PATH stub; HOME holds the config. Needs
# yq and jq; skips without them.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-net-$$"
PASS=0
FAIL=0
cleanup() {
    # Any supervisor a test left running.
    pkill -f "tunnel-supervisor.sh aidc-u-alice" 2>/dev/null || true
    rm -rf "$SCRATCH"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/state"

for t in yq jq; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done

assert_eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc (want '$want', got '$got')"; FAIL=$((FAIL + 1))
    fi
}
# names_in DIR PREFIX: the names in DIR that start with PREFIX, one per line (none: nothing).
names_in() { local f; for f in "$1/$2"*; do [ -e "$f" ] && basename "$f"; done; return 0; }
assert_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: $desc (no '$needle' in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
    esac
}
assert_not_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  FAIL: $desc ('$needle' present in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

# kubectl stub. Logs every call to $K_LOG; apply appends stdin to $K_APPLIED. State in $K_STATE:
#   uid           the dev pod's uid (the supervisor watches it)
#   relays.json   what `get deployment -l ...app=egress -o json` answers
#   names         what the names responder was last given (exec -i ... -c names), names.sh the script that took it
#   pf.<n>        each port-forward the supervisor started
#   sts_gone      present: the dev StatefulSet is not found (the session was killed elsewhere)
#   pod_fail      present: reading the dev pod fails (the cluster not answering)
#   expose_fail   n: the next n reads of the session's pages (Ingresses) fail
# K_SECRET_FAIL=1 deleting a page's certificate Secret fails.
# K_EXISTS=1 the session demo exists (its dev StatefulSet). K_RELAY_LEFT=1 a relay Deployment of
# demo is left (app=egress). The workload lookup honours the selector's `app in (...)` clause, as
# the API does. K_LEFT what clean-env's listing answers. K_EXPOSE_JSON what the session's pages
# read answers. K_PF_BUSY=1 port-forward cannot listen. K_INGRESS_HOSTS: a host an Ingress
# serves, in namespace K_INGRESS_NS (default other); K_INGRESS_A=forbidden: listing Ingresses in
# every namespace is refused (a user's credentials). K_CANI_SVC=no: the credentials may not
# list another namespace's Services (no aidc user allow-network).
cat > "$SCRATCH/bin/kubectl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$K_LOG"
# pick: print the rows ("<app> <kind/name>" on stdin) whose app the -l selector's
# `app in (...)` clause admits; every row when it has none.
pick() {
    apps=$(printf '%s\n' "$ARGS" | sed -n 's/.*,app in (\([^)]*\)).*/\1/p' | tr ',' ' ')
    while read -r a n; do
        [ -n "$n" ] || continue
        if [ -z "$apps" ]; then echo "$n"; else case " $apps " in *" $a "*) echo "$n" ;; esac; fi
    done
}
ARGS="$*"
ingress_json() {
    if [ -n "${K_INGRESS_HOSTS:-}" ]; then
        echo "{\"items\":[{\"metadata\":{\"namespace\":\"${K_INGRESS_NS:-other}\",\"name\":\"site\"},\"spec\":{\"rules\":[{\"host\":\"${K_INGRESS_HOSTS}\"}]}}]}"
    else echo '{"items":[]}'; fi
}
case "$*" in
    # the kubeconfig's API server (the route a this-machine destination is asked from)
    *"config view --minify -o jsonpath={.clusters[0].cluster.server}"*) printf 'https://192.0.2.10:6443'; exit 0 ;;
    *"auth can-i list services -n "*) echo "${K_CANI_SVC:-yes}"; [ "${K_CANI_SVC:-yes}" = yes ] ;;
    *"-A get ingress"*) [ "${K_INGRESS_A:-}" = forbidden ] && { echo 'Error from server (Forbidden): ingresses.networking.k8s.io is forbidden' >&2; exit 1; }
        ingress_json ;;
    *"-n ${K_INGRESS_NS:-other} get ingress -o json"*) ingress_json ;;
    *"get statefulset demo-dev --ignore-not-found -o name"*|*"get statefulset demo-dev -o name --ignore-not-found"*)
        [ -e "$K_STATE/sts_fail" ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ -e "$K_STATE/sts_gone" ] || echo "statefulset.apps/demo-dev" ;;
    *"get ingressclass"*) [ "${K_IC:-}" = fail ] && { echo 'Error from server (Forbidden): ingressclasses' >&2; exit 1; }
        printf '%s' "${K_IC:-traefik.io/ingress-controller}" ;;
    *"get runtimeclass"*"-o json"*) echo '{"scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    *"apply -f -"*)
        # refused-applies: how often an apply fails from here on, with the words of K_APPLY_SAYS
        left=$(cat "$K_STATE/refused-applies" 2>/dev/null || echo 0)
        if [ "$left" -gt 0 ]; then echo $((left - 1)) > "$K_STATE/refused-applies"; cat >/dev/null; [ -z "$K_APPLY_SAYS" ] || printf 'one line\n%s\n' "$K_APPLY_SAYS" >&2; exit 1; fi
        cat >> "$K_APPLIED" ;;
    *"rollout status"*) : ;;
    *"get deployment,statefulset -l aidc/session=demo"*)
        { [ "${K_EXISTS:-}" = 1 ] && echo "dev statefulset.apps/demo-dev"
          [ "${K_RELAY_LEFT:-}" = 1 ] && echo "egress deployment.apps/demo-egress-db-lan-example-org"; } | pick ;;
    *"get deployment,service,networkpolicy,configmap,ingress,pvc -l aidc/session=demo "*) printf '%s' "${K_LEFT:-}" ;;
    *"get pvc -l aidc/session=demo,aidc/kept=audit -o name"*) echo "persistentvolumeclaim/demo-audit-20261124050000" ;;
    *"get ingress -l aidc/session=demo,app=expose -o json"*)
        n=$(cat "$K_STATE/expose_fail" 2>/dev/null || echo 0)
        if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$K_STATE/expose_fail"; echo 'Unable to connect to the server' >&2; exit 1; fi
        printf '%s' "${K_EXPOSE_JSON:-}" ;;
    *"delete secret demo-expose-"*) [ "${K_SECRET_FAIL:-}" = 1 ] && { echo 'Error from server (Forbidden)' >&2; exit 1; } ;;
    *"get ingress demo-expose-"*"loadBalancer"*) printf '%s' "${K_LB:-}" ;;
    *"get deployment,statefulset -l"*) : ;;
    # Whether the session's squid takes its relays: an older proxy (K_OLD_PROXY=1) does not.
    *"get deployment demo-proxy -o jsonpath="*"AIDC_SQUID_RELAYS"*) [ "${K_OLD_PROXY:-}" = 1 ] || printf '/var/aidc/names/relay/relays' ;;
    *"get statefulset demo-dev -o jsonpath={.metadata.annotations.aidc/audit}"*) printf 'demo-audit-20261124050000' ;;
    *"get statefulset demo-dev -o jsonpath={.metadata.annotations.aidc/ports}"*) printf '%s' "${K_PORTS:-}" ;;
    *"get deployment -l aidc/session=demo,app=egress -o json"*) cat "$K_STATE/relays.json" 2>/dev/null ;;
    *"get service -l aidc/session=demo,app=egress -o json"*)
        [ -s "$K_STATE/relays.json" ] && jq '{items: [.items[] | {metadata: {name: .metadata.name}, spec: {clusterIP: "10.45.7.7"}}]}' "$K_STATE/relays.json" ;;
    *"get networkpolicy -l aidc/session=demo,app=network -o json"*) cat "$K_STATE/nets.json" 2>/dev/null ;;
    *"-n shop get service -o json"*) echo '{"items":[{"metadata":{"name":"db"},"spec":{"clusterIP":"10.45.8.8"}},{"metadata":{"name":"headless"},"spec":{"clusterIP":"None"}}]}' ;;
    *"get pod -l aidc/session=demo,app=proxy"*) echo "pod/demo-proxy-abc" ;;
    *"exec -i pod/demo-proxy-abc -c names"*) cat > "$K_STATE/names"; for last; do :; done; printf '%s\n' "$last" > "$K_STATE/names.sh" ;;
    # The taint flag in the policy sidecar: clean unless K_TAINTED=1; K_POLICY_DOWN=1: no answer.
    *"exec pod/demo-proxy-abc -c policy -- sh -c"*)
        [ "${K_POLICY_DOWN:-}" = 1 ] && { echo 'error: container not found' >&2; exit 1; }
        if [ "${K_TAINTED:-}" = 1 ]; then echo 'yes {"trigger":"malware_domains"}'; else echo no; fi ;;
    *"exec demo-dev-0 -c dev -- getent hosts"*) exit 0 ;;
    # K_MESSAGES_PORT: the port of a relay that aidc added for messages by itself
    *"get deployment demo-egress-"*"aidc/egress-messages"*) printf '%s' "${K_MESSAGES_PORT:-}" ;;
    *"exec -i demo-dev-0 -c dev -- sh -c"*) echo "${K_HOOKS:-}" ;;
    # K_NO_MESSAGING=1: a session made by an aidc without messages
    *"exec -i demo-dev-0 -c dev -- test -x /usr/local/bin/3tears-agent-messaging"*) [ "${K_NO_MESSAGING:-}" != 1 ]; exit ;;
    *"exec -i demo-dev-0 -c dev -- sudo --preserve-env=HTTP_PROXY,HTTPS_PROXY,NO_PROXY,http_proxy,https_proxy,no_proxy -u vscode -H env HOME=/home/vscode 3tears-agent-messaging "*) cat > "$K_STATE/messaging.in" ;;
    *"get pod demo-dev-0"*"jsonpath="*)
        [ -e "$K_STATE/pod_fail" ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        u=$(cat "$K_STATE/uid" 2>/dev/null || echo uid1)
        [ "$u" = none ] || printf '%s|Running|' "$u" ;;
    *"port-forward pod/demo-dev-0"*)
        n=$(ls "$K_STATE" | grep -c '^pf\.')
        printf '%s\n' "$*" > "$K_STATE/pf.$n"
        if [ "${K_PF_BUSY:-}" = 1 ]; then
            echo "Unable to listen on port 18080: Listeners failed to create with the following errors: [unable to create listener: Error listen tcp4 127.0.0.1:18080: bind: address already in use]" >&2
            echo "error: unable to listen on any of the requested ports: [{18080 8080}]" >&2
            exit 1
        fi
        echo "Forwarding from 127.0.0.1:18080 -> 8080"
        exec sleep 300 ;;
    *"get pvc disk"*) printf 'Bound' ;;
    *"get networkpolicy default-deny"*) echo "networkpolicy.networking.k8s.io/default-deny" ;;
    *"get ingress"*) echo '{"items":[]}' ;;
esac
exit 0
STUB
chmod +x "$SCRATCH/bin/kubectl"
# ip: this machine's addresses are $K_LOCAL_ADDRS (none by default) and it reaches every address
# from $K_ROUTE_SRC (none by default), so a destination is not this machine unless a case says.
cat > "$SCRATCH/bin/ip" <<'IP_K8S_NET_x7'
#!/bin/sh
case "$*" in
    "-4 -o addr show") n=1; for a in ${K_LOCAL_ADDRS:-}; do echo "$n: eth$n    inet $a/24 brd x scope global eth$n"; n=$((n + 1)); done ;;
    "-4 route get "*) echo "ip route get $4" >> "$K_LOG"; [ -z "${K_ROUTE_SRC:-}" ] || echo "$4 via 10.255.0.1 dev eth9 src ${K_ROUTE_SRC} uid 1000" ;;
esac
exit 0
IP_K8S_NET_x7
# getent: sites.example.org (a domain relay's own name) is 192.0.2.80; every other name has none.
printf '#!/bin/sh\n[ "$2" = sites.example.org ] && echo "192.0.2.80 STREAM sites.example.org"\n' > "$SCRATCH/bin/getent"
chmod +x "$SCRATCH/bin/ip" "$SCRATCH/bin/getent"
# curl stub: the status the page answers without a login, from $K_STATE/codes (one per call, the
# last one repeating), logging each URL to $K_STATE/curl.log.
cat > "$SCRATCH/bin/curl" <<'STUB'
#!/bin/sh
r=""
for a in "$@"; do case "$a" in *:443:*) r="$a " ;; https://*) echo "${r}${a}" >> "$K_STATE/curl.log" ;; esac; done
n=$(wc -l < "$K_STATE/curl.log")
code=$(sed -n "${n}p" "$K_STATE/codes"); [ -n "$code" ] || code=$(tail -n1 "$K_STATE/codes")
printf '%s' "$code"
STUB
chmod +x "$SCRATCH/bin/curl"

export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_LOG="$SCRATCH/kubectl.log" \
    K_APPLIED="$SCRATCH/applied.yaml" K_STATE="$SCRATCH/state" XDG_STATE_HOME="$SCRATCH/xdg"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
# The `ip` stub above is asked only where the CLI takes this for Linux (scripts/lib/common.sh).
stub_uname_linux "$SCRATCH/bin"
AIDC_VERSION_TAG=$(head -n1 "$AIDC_ROOT/VERSION" | tr -d '\r' | tr '+' '_')
export AIDC_VERSION_TAG
cat > "$HOME/.config/aidc/config.yaml" <<'EOF'
kubernetes:
  user: alice
  storage_class: shared-disk
  ingress: {domain: pages.example.org, class: traefik}
EOF

# The libraries, for the renders.
# shellcheck source=../../scripts/k8s/lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=../../scripts/k8s/manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=../../scripts/k8s/net.sh
. "$AIDC_SCRIPTS/k8s/net.sh"
# shellcheck source=../../scripts/k8s/tunnel.sh
. "$AIDC_SCRIPTS/k8s/tunnel.sh"
# shellcheck source=../../scripts/k8s/expose.sh
. "$AIDC_SCRIPTS/k8s/expose.sh"
k8s_load_settings
k8s_ingress_controller_settle
SEL='{"kubernetes.io/hostname":"n1"}'
yj() { printf '%s\n' "$2" | yq -N ea "$1" -o=json -I=0 -; }

echo "=== a TCP egress relay (NET-15) ==="
r=$(k8s_render_relay demo db.lan.example.org 192.168.5.20 declared demo-audit-1 "$SEL" 5432 6432)
assert_eq "one relay per host, named for the session and the host" "demo-egress-db-lan-example-org" \
    "$(yj 'select(.kind == "Deployment") | .metadata.name' "$r" | tr -d '"')"
assert_eq "its Service carries each port" '[5432,6432]' "$(yj 'select(.kind == "Service") | [.spec.ports[].port]' "$r")"
assert_eq "the relay may open only the destination's /32, on those ports" \
    '[{"to":[{"ipBlock":{"cidr":"192.168.5.20/32"}}],"ports":[{"protocol":"TCP","port":5432},{"protocol":"TCP","port":6432}]}]' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress-db-lan-example-org") | .spec.egress' "$r")"
assert_eq "and takes connections only from the session's dev pod and its proxy pod (squid, owner ruling 2026-12-04)" \
    '[{"from":[{"podSelector":{"matchLabels":{"aidc/session":"demo","app":"dev"}}},{"podSelector":{"matchLabels":{"aidc/session":"demo","app":"proxy"}}}],"ports":[{"protocol":"TCP","port":5432},{"protocol":"TCP","port":6432}]}]' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress-db-lan-example-org") | .spec.ingress' "$r")"
assert_eq "the dev pod may open the relay on those ports, and nothing else by this policy" \
    '[{"to":[{"podSelector":{"matchLabels":{"aidc/relay":"demo-egress-db-lan-example-org"}}}],"ports":[{"protocol":"TCP","port":5432},{"protocol":"TCP","port":6432}]}]' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress-db-lan-example-org-dev") | .spec.egress' "$r")"
assert_eq "the session's proxy pod (squid) may open the relay on those ports, and nothing else by this policy" \
    '{"podSelector":{"matchLabels":{"aidc/session":"demo","app":"proxy"}},"policyTypes":["Egress"],"egress":[{"to":[{"podSelector":{"matchLabels":{"aidc/relay":"demo-egress-db-lan-example-org"}}}],"ports":[{"protocol":"TCP","port":5432},{"protocol":"TCP","port":6432}]}]}' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress-db-lan-example-org-proxy") | .spec' "$r")"
cmd=$(yj 'select(.kind == "Deployment") | .spec.template.spec.containers[0].command[2]' "$r")
assert_has "socat forwards to the address, not the name" "TCP:192.168.5.20:5432" "$cmd"
assert_has "and logs every connection to the session's audit trail" "/var/aidc/audit/egress-db-lan-example-org-6432.log" "$cmd"
assert_eq "on the session's audit claim" '"demo-audit-1"' \
    "$(yj 'select(.kind == "Deployment") | .spec.template.spec.volumes[0].persistentVolumeClaim.claimName' "$r")"
assert_eq "the relay has no DNS, no API token" '["None",["192.0.2.1"],false]' \
    "$(yj 'select(.kind == "Deployment") | .spec.template.spec | [.dnsPolicy, .dnsConfig.nameservers, .automountServiceAccountToken]' "$r")"
assert_eq "the session reaches it by the destination's own name" '"db.lan.example.org"' \
    "$(yj 'select(.kind == "Deployment") | .metadata.annotations["aidc/egress-reach-as"]' "$r")"
assert_eq "it runs on the node of the session's proxy pod, which holds the audit claim (RWO)" \
    '{"podAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":[{"labelSelector":{"matchLabels":{"aidc/session":"demo","app":"proxy"}},"topologyKey":"kubernetes.io/hostname"}]}}' \
    "$(yj 'select(.kind == "Deployment") | .spec.template.spec.affinity' "$r")"
r=$(k8s_render_relay demo 192.168.5.21 192.168.5.21 live demo-audit-1 "$SEL" 22)
assert_eq "an IPv4 destination is reached by the relay's name, as on Docker" '"aidc-demo-egress-192-168-5-21"' \
    "$(yj 'select(.kind == "Deployment") | .metadata.annotations["aidc/egress-reach-as"]' "$r")"
assert_eq "...and through the session's proxy at its own address: squid's pod may open that /32, on that port" \
    '[{"to":[{"podSelector":{"matchLabels":{"aidc/relay":"demo-egress-192-168-5-21"}}},{"ipBlock":{"cidr":"192.168.5.21/32"}}],"ports":[{"protocol":"TCP","port":22}]}]' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress-192-168-5-21-proxy") | .spec.egress' "$r")"
assert_eq "...which the dev pod may not" \
    '[{"to":[{"podSelector":{"matchLabels":{"aidc/relay":"demo-egress-192-168-5-21"}}}],"ports":[{"protocol":"TCP","port":22}]}]' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress-192-168-5-21-dev") | .spec.egress' "$r")"
long="a$(printf 'b%.0s' $(seq 1 60)).example.org"
n=$(k8s_relay_name demo "$long")
assert_eq "a long host name still makes a valid object name (63 at most)" "yes" "$([ "${#n}" -le 63 ] && echo yes)"
assert_eq "  and a stable one" "$n" "$(k8s_relay_name demo "$long")"

echo "=== the session: names responder, DNS, GPU, ports ==="
s=$(AIDC_K8S_PORTS="18080:8080" k8s_render_session demo /home/alice/code/p multi "$SEL" demo-audit-1 10.45.9.9)
names=$(yj 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "names")' "$s")
assert_has "the proxy pod runs the names responder (aidc-names: tests/unit/test-aidc-names.sh)" '"command":["/usr/local/bin/aidc-names"]' "$names"
assert_has "  serving the dev pod as well as squid" '{"name":"AIDC_NAMES_SESSION","value":"1"}' "$names"
assert_has "  squid's side passing other names on to Quad9" '{"name":"AIDC_RESOLVER_UPSTREAM","value":"9.9.9.9 149.112.112.112"}' "$names"
squid=$(yj 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "squid")' "$s")
assert_has "squid resolves through it, on the pod's loopback" '{"name":"AIDC_SQUID_RESOLVER","value":"127.0.0.1"}' "$squid"
assert_has "  and lets the session's relayed names through, from its relays file" '{"name":"AIDC_SQUID_RELAYS","value":"/var/aidc/names/relay/relays"}' "$squid"
assert_has "  which it reads from the names folder, read-only" '{"name":"state","mountPath":"/var/aidc/names","subPath":"names","readOnly":true}' "$squid"
assert_has "  serving the folder aidc writes, on the session's state claim" \
    '{"name":"state","mountPath":"/var/aidc/names","subPath":"names"}' "$names"
assert_eq "the dev pod's only nameserver is that responder, through its proxy's address" '["10.45.9.9"]' \
    "$(yj 'select(.kind == "StatefulSet") | .spec.template.spec.dnsConfig.nameservers' "$s")"
assert_eq "the proxy Service carries squid and DNS" '[[3128,"TCP"],[53,"UDP"],[53,"TCP"]]' \
    "$(yj 'select(.kind == "Service") | [.spec.ports[] | [.port, .protocol]]' "$s")"
assert_eq "no GPU unless asked" "null" \
    "$(yj 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].resources.limits["nvidia.com/gpu"]' "$s")"
assert_eq "the declared ports are recorded on the StatefulSet (metadata: changing it restarts nothing)" '"18080:8080"' \
    "$(yj 'select(.kind == "StatefulSet") | .metadata.annotations["aidc/ports"]' "$s")"
assert_eq "squid and the proxy pod resolve through Quad9 by default" '["9.9.9.9","149.112.112.112"]' \
    "$(yj 'select(.kind == "Deployment") | .spec.template.spec.dnsConfig.nameservers' "$s")"
s=$(AIDC_K8S_GPU=1 AIDC_K8S_DNS_SERVERS="10.0.0.53 1.1.1.1" k8s_render_session demo /home/alice/code/p multi "$SEL" demo-audit-1 10.45.9.9)
assert_eq "--gpu: one GPU in the dev container's limits" '1' \
    "$(yj 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].resources.limits["nvidia.com/gpu"]' "$s")"
assert_eq "  and the node selector is the same" "$SEL" \
    "$(yj 'select(.kind == "StatefulSet") | .spec.template.spec.nodeSelector' "$s")"
assert_eq "--dns: the proxy pod resolves through the user's servers" '["10.0.0.53","1.1.1.1"]' \
    "$(yj 'select(.kind == "Deployment") | .spec.template.spec.dnsConfig.nameservers' "$s")"
sq=$(yj 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "squid") | .env' "$s")
assert_has "  squid is told so" '{"name":"AIDC_DNS_SERVERS","value":"10.0.0.53 1.1.1.1"}' "$sq"
assert_has "  as the user's own choice (the public-only squid takes it, still refusing private answers)" \
    '{"name":"AIDC_DNS_USER_CHOSEN","value":"1"}' "$sq"
assert_has "  and the proxy may reach each server on 53, a private one included" \
    '{"to":[{"ipBlock":{"cidr":"10.0.0.53/32"}}],"ports":[{"protocol":"UDP","port":53},{"protocol":"TCP","port":53}]}' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-proxy-public-only") | .spec.egress' "$s")"
assert_eq "  and nothing else private" '["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","100.64.0.0/10","127.0.0.0/8"]' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-proxy-public-only") | .spec.egress[] | select(.to[0].ipBlock.cidr == "0.0.0.0/0") | .to[0].ipBlock.except' "$s")"

echo "=== networks: another namespace (NET-13's cluster form) ==="
for bad in kube-system kube-public default aidc-system aidc-u-bob aidc-u-alice "Bad_NS"; do
    if why=$(k8s_network_refusal "$bad"); then
        echo "  PASS: ${bad} is refused (${why})"; PASS=$((PASS + 1))
    else
        echo "  FAIL: ${bad} is refused"; FAIL=$((FAIL + 1))
    fi
done
if k8s_network_refusal shop >/dev/null; then echo "  FAIL: an ordinary namespace is taken"; FAIL=$((FAIL + 1)); else echo "  PASS: an ordinary namespace is taken"; PASS=$((PASS + 1)); fi
p=$(k8s_render_network demo shop)
assert_eq "the dev pod may reach every pod of that namespace, any port" \
    '[{"to":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"shop"}}}]}]' \
    "$(yj '.spec.egress' "$p")"

echo "=== the names the responder serves ==="
rm -f "$K_STATE/relays.json" "$K_STATE/nets.json"
k8s_render_relay demo db.lan.example.org 192.168.5.20 declared a "$SEL" 5432 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: .}' > "$K_STATE/relays.json"
echo '{"items":[{"metadata":{"annotations":{"aidc/network":"shop"}}}]}' > "$K_STATE/nets.json"
hosts=$(k8s_names_hosts aidc-u-alice demo)
assert_has "a relay's name, at its Service's address" "10.45.7.7 db.lan.example.org" "$hosts"
assert_has "a --network namespace's Services, by <svc>.<ns> and the cluster forms" \
    "10.45.8.8 db.shop db.shop.svc db.shop.svc.cluster.local" "$hosts"
assert_not_has "a headless Service has no address to give" "headless" "$hosts"
: > "$K_LOG"
k8s_names_sync aidc-u-alice demo 2>/dev/null
assert_eq "sync writes that into the responder: the hosts file, no domains, and the relayed name for squid" "== hosts
10.45.7.7 db.lan.example.org
10.45.8.8 db.shop db.shop.svc db.shop.svc.cluster.local
== domains

== relays
db.lan.example.org" "$(cat "$K_STATE/names")"
cp "$K_STATE/relays.json" "$K_STATE/relays.was"
k8s_render_relay demo 192.168.5.21 192.168.5.21 live a "$SEL" 8080 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: .}' > "$K_STATE/relays.json"
k8s_names_sync aidc-u-alice demo 2>/dev/null
assert_eq "an IPv4 destination: squid lets the address through too, and no name is made of it" "== hosts
10.45.7.7 aidc-demo-egress-192-168-5-21
10.45.8.8 db.shop db.shop.svc db.shop.svc.cluster.local
== domains

== relays
aidc-demo-egress-192-168-5-21
192.168.5.21" "$(cat "$K_STATE/names")"
mv "$K_STATE/relays.was" "$K_STATE/relays.json"
assert_has "  through the proxy pod's names container" "exec -i pod/demo-proxy-abc -c names" "$(cat "$K_LOG")"

echo "=== a domain relay: the domain and every name under it (owner ruling 2026-12-04) ==="
r=$(k8s_render_relay demo '*.sites.example.org' 192.0.2.80 live demo-audit-1 "$SEL" 443)
assert_eq "its objects are named for the domain, apart from a relay of the domain's own name" \
    "demo-egress--sites-example-org" "$(yj 'select(.kind == "Deployment") | .metadata.name' "$r" | tr -d '"')"
assert_eq "...which is another relay" "demo-egress-sites-example-org" "$(k8s_relay_name demo sites.example.org)"
assert_eq "it forwards to the one address and port" '[{"to":[{"ipBlock":{"cidr":"192.0.2.80/32"}}],"ports":[{"protocol":"TCP","port":443}]}]' \
    "$(yj 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress--sites-example-org") | .spec.egress' "$r")"
assert_eq "the session reaches it as the domain's names" '"*.sites.example.org"' \
    "$(yj 'select(.kind == "Deployment") | .metadata.annotations["aidc/egress-reach-as"]' "$r")"
{ k8s_render_relay demo db.lan.example.org 192.168.5.20 declared a "$SEL" 5432; printf '%s\n' "$r"; } \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: .}' > "$K_STATE/relays.json"
rm -f "$K_STATE/nets.json"
k8s_names_sync aidc-u-alice demo 2>/dev/null
assert_eq "sync: a host relay in the hosts file, the domain in domains, both relayed names for squid" "== hosts
10.45.7.7 db.lan.example.org
== domains
10.45.7.7 sites.example.org
== relays
db.lan.example.org
*.sites.example.org" "$(cat "$K_STATE/names")"

echo "=== LAN pages (K8S-15) ==="
assert_eq "the first page is <session>-<user>.<domain>" "demo-alice.pages.example.org" "$(k8s_expose_host demo 8080 1)"
assert_eq "a further one names its port" "demo-3000-alice.pages.example.org" "$(k8s_expose_host demo 3000 0)"
e=$(k8s_render_expose demo "" 8080)
assert_eq "only the ingress controller's pods may open the port" \
    '[{"from":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"kube-system"}},"podSelector":{"matchLabels":{"app.kubernetes.io/name":"traefik"}}}],"ports":[{"protocol":"TCP","port":8080}]}]' \
    "$(yj 'select(.kind == "NetworkPolicy") | .spec.ingress' "$e")"
assert_eq "an Ingress at the page's name, on the configured class" '["traefik","demo-alice.pages.example.org","demo-dev",8080]' \
    "$(yj 'select(.kind == "Ingress") | [.spec.ingressClassName, .spec.rules[0].host, .spec.rules[0].http.paths[0].backend.service.name, .spec.rules[0].http.paths[0].backend.service.port.number]' "$e")"
assert_eq "TLS with the controller's default certificate when the config names none" '[{"hosts":["demo-alice.pages.example.org"]}]' \
    "$(yj 'select(.kind == "Ingress") | .spec.tls' "$e")"
assert_eq "no login unless asked" "" "$(yj 'select(.kind == "Secret" or .kind == "Middleware") | .kind' "$e")"
line=$(k8s_htpasswd_line u1 s3cret)
case "$line" in 'u1:$apr1$'*) echo "  PASS: the login is kept as an apr1 hash"; PASS=$((PASS + 1)) ;; *) echo "  FAIL: apr1 hash ($line)"; FAIL=$((FAIL + 1)) ;; esac
assert_not_has "  never the password" "s3cret" "$line"
e=$(k8s_render_expose demo "$line" 8080)
l=$(k8s_render_expose_login demo "$line")
assert_eq "Traefik: a basicAuth Middleware on the login Secret" '{"secret":"demo-login","realm":"demo"}' \
    "$(yj 'select(.kind == "Middleware") | .spec.basicAuth' "$l")"
assert_eq "  the Ingress goes through it" '"aidc-u-alice-demo-login@kubernetescrd"' \
    "$(yj 'select(.kind == "Ingress") | .metadata.annotations["traefik.ingress.kubernetes.io/router.middlewares"]' "$e")"
assert_eq "  the Secret holds the hash" "\"$line\"" "$(yj 'select(.kind == "Secret") | .stringData.users' "$l" | sed 's/\\\$/$/g')"
assert_eq "  the login is made apart from the pages (create, not apply: a user may not read Secrets)" "" \
    "$(yj 'select(.kind == "Secret" or .kind == "Middleware") | .kind' "$e")"
e=$(AIDC_K8S_INGRESS_CONTROLLER=ingress-nginx AIDC_K8S_INGRESS_TLS_SECRET=wild k8s_render_expose demo "$line" 8080)
l=$(AIDC_K8S_INGRESS_CONTROLLER=ingress-nginx k8s_render_expose_login demo "$line")
assert_eq "ingress-nginx: its auth annotations on the login Secret" '["basic","demo-login"]' \
    "$(yj 'select(.kind == "Ingress") | [.metadata.annotations["nginx.ingress.kubernetes.io/auth-type"], .metadata.annotations["nginx.ingress.kubernetes.io/auth-secret"]]' "$e")"
assert_eq "  the Secret holds the hash under auth" "\"$line\"" "$(yj 'select(.kind == "Secret") | .stringData.auth' "$l" | sed 's/\\\$/$/g')"
assert_eq "  and no Traefik Middleware" "" "$(yj 'select(.kind == "Middleware") | .kind' "$l")"
assert_eq "a TLS Secret named in the config is used" '[{"hosts":["demo-alice.pages.example.org"],"secretName":"wild"}]' \
    "$(yj 'select(.kind == "Ingress") | .spec.tls' "$e")"
e=$(AIDC_K8S_INGRESS_CLUSTER_ISSUER=letsencrypt k8s_render_expose demo "" 8080)
assert_eq "a cert-manager ClusterIssuer gets a certificate per page" '["letsencrypt","demo-expose-8080-tls"]' \
    "$(yj 'select(.kind == "Ingress") | [.metadata.annotations["cert-manager.io/cluster-issuer"], .spec.tls[0].secretName]' "$e")"
out=$(AIDC_K8S_INGRESS_CONTROLLER=other k8s_expose_check demo 1 8080 2>&1); rc=$?
assert_has "--login on a controller aidc cannot put a login in front of is refused, not dropped" "puts a login in front of a page with Traefik or ingress-nginx" "$out"
assert_eq "  (refused)" 1 "$rc"
out=$(AIDC_K8S_INGRESS_DOMAIN="" k8s_expose_check demo 0 8080 2>&1)
assert_has "--expose without a domain in the config says where it goes" "kubernetes.ingress.domain" "$out"
out=$(k8s_expose_check "s$(printf 'x%.0s' $(seq 1 60))" 0 8080 2>&1)
assert_has "a page name longer than a DNS label is refused" "longer than 63" "$out"

echo "=== which controller, and is the login really there ==="
# settle_as <IngressClass controller> [config controller]: the controller aidc settles on.
settle_as() {
    ( AIDC_K8S_INGRESS_CONTROLLER="${2:-}" AIDC_K8S_INGRESS_CONTROLLER_NS="" AIDC_K8S_INGRESS_CONTROLLER_LABELS=""
      K_IC="$1" k8s_ingress_controller_settle || exit 1
      printf '%s %s' "$AIDC_K8S_INGRESS_CONTROLLER" "$AIDC_K8S_INGRESS_CONTROLLER_NS" )
}
assert_eq "an IngressClass of Traefik's is Traefik" "traefik kube-system" "$(settle_as traefik.io/ingress-controller)"
assert_eq "one of k8s.io/ingress-nginx is ingress-nginx" "ingress-nginx ingress-nginx" "$(settle_as k8s.io/ingress-nginx)"
assert_eq "F5's NGINX (nginx.org/ingress-controller) is not: other" "other " "$(settle_as nginx.org/ingress-controller)"
assert_eq "the class's name is never the evidence (the config's class here is traefik)" "other " "$(settle_as example.com/ingress)"
assert_eq "the config's controller wins over the class" "ingress-nginx ingress-nginx" "$(settle_as traefik.io/ingress-controller ingress-nginx)"
out=$(settle_as x nginx 2>&1); rc=$?
assert_has "a config that says just nginx is refused as ambiguous" "nginx is ambiguous" "$out"
assert_eq "  (refused)" 1 "$rc"
out=$(settle_as fail 2>&1); rc=$?
assert_has "an IngressClass aidc cannot read is said, not guessed" "cannot read IngressClass traefik" "$out"
assert_eq "  (refused)" 1 "$rc"
out=$( export AIDC_K8S_INGRESS_CONTROLLER="" AIDC_K8S_INGRESS_CONTROLLER_NS=nginx-ingress AIDC_K8S_INGRESS_CONTROLLER_LABELS='{"app":"nginx-ingress"}'
       K_IC=nginx.org/ingress-controller k8s_expose_check demo 1 8080 2>&1 ); rc=$?
assert_has "--login on an F5 NGINX class (its pods configured) is refused, not published without its login" "puts a login in front of a page with Traefik or ingress-nginx" "$out"
assert_eq "  (refused)" 1 "$rc"
: > "$K_STATE/curl.log"; echo 401 > "$K_STATE/codes"
k8s_expose_login_probe aidc-u-alice demo 8080 3000; rc=$?
assert_eq "the probe passes when each page answers 401 without the login" 0 "$rc"
assert_eq "  each page opened once, by its https name" "https://demo-alice.pages.example.org/ https://demo-3000-alice.pages.example.org/" \
    "$(paste -sd' ' "$K_STATE/curl.log")"
: > "$K_STATE/curl.log"
K_LB=192.168.5.80 k8s_expose_login_probe aidc-u-alice demo 8080
assert_eq "  at its Ingress's load balancer address when the cluster gives one (not this machine's DNS)" \
    "demo-alice.pages.example.org:443:192.168.5.80 https://demo-alice.pages.example.org/" "$(cat "$K_STATE/curl.log")"
: > "$K_STATE/curl.log"; printf '404\n503\n401\n' > "$K_STATE/codes"
k8s_expose_login_probe aidc-u-alice demo 8080; rc=$?
assert_eq "a controller still picking the Ingress up (404, 503) is waited for" 0 "$rc"
: > "$K_STATE/curl.log"; printf '404\n200\n' > "$K_STATE/codes"
out=$(k8s_expose_login_probe aidc-u-alice demo 8080); rc=$?
assert_eq "a page that answers 200 without the login fails the probe" 1 "$rc"
assert_eq "  at once, saying which and what it answered" "demo-alice.pages.example.org 200" "$out"
: > "$K_STATE/curl.log"; echo 000 > "$K_STATE/codes"
out=$(AIDC_K8S_LOGIN_PROBE_WAIT=1 k8s_expose_login_probe aidc-u-alice demo 8080); rc=$?
assert_eq "no 401 within the wait (here no answer) fails too" "1 demo-alice.pages.example.org 000" "${rc} ${out}"

echo "=== tunnels (K8S-14) ==="
# set_uid <uid>: the dev pod's uid, written whole (aside, then renamed) so a supervisor reading
# it at that moment never sees an empty file, which would be "no pod".
set_uid() { printf '%s\n' "$1" > "$K_STATE/uid.new" && mv "$K_STATE/uid.new" "$K_STATE/uid"; }
assert_eq "N is N:N" "3000 3000" "$(k8s_port_spec 3000)"
assert_eq "H:C" "18080 8080" "$(k8s_port_spec 18080:8080)"
for bad in 0 70000 abc 1:2:3 :80 080; do
    if k8s_port_spec "$bad" >/dev/null 2>&1; then echo "  FAIL: '$bad' is refused"; FAIL=$((FAIL + 1)); else echo "  PASS: '$bad' is refused"; PASS=$((PASS + 1)); fi
done
export AIDC_K8S_TUNNEL_CHECK=1 AIDC_K8S_TUNNEL_WAIT=10
set_uid uid1; rm -f "$K_STATE"/pf.*
k8s_tunnel_start aidc-u-alice demo 18080 8080 2>&1
pid=$(k8s_tunnel_pid aidc-u-alice demo 18080) || pid=""
assert_eq "a tunnel's supervisor runs, detached" "yes" "$([ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo yes)"
assert_has "it runs kubectl port-forward on 127.0.0.1 only" "port-forward pod/demo-dev-0 --address 127.0.0.1 18080:8080" "$(cat "$K_STATE/pf.0" 2>/dev/null)"
assert_eq "it is listed" "18080 8080 ${pid}" "$(k8s_tunnels aidc-u-alice demo)"
# A new dev pod (restart, upgrade, node reboot): the forward is started again on it.
set_uid uid2
for _ in $(seq 1 20); do [ -e "$K_STATE/pf.1" ] && break; sleep 0.5; done
assert_eq "a new dev pod gets a new port-forward" "yes" "$([ -e "$K_STATE/pf.1" ] && echo yes)"
log=$(cat "$(k8s_tunnel_dir aidc-u-alice)/demo-18080.log")
assert_has "  and the log says why" "the dev pod changed (uid1 -> uid2); reconnecting" "$log"
# The port-forward exits by itself (a dropped connection): started again.
pkill -f "sleep 300" 2>/dev/null
for _ in $(seq 1 20); do [ -e "$K_STATE/pf.2" ] && break; sleep 0.5; done
assert_eq "a port-forward that ends is started again" "yes" "$([ -e "$K_STATE/pf.2" ] && echo yes)"
# The dev pod cannot be read for a while (the cluster not answering): that is not a pod change,
# and the working forward is kept.
for _ in $(seq 1 20); do pgrep -f 'sleep 300' >/dev/null && break; sleep 0.5; done
fwd=$(pgrep -f 'sleep 300' | head -n1)
touch "$K_STATE/pod_fail"; sleep 3
assert_eq "a failed read of the dev pod keeps the forward (no new port-forward)" "no|running" \
    "$([ -e "$K_STATE/pf.3" ] && echo yes || echo no)|$(kill -0 "$fwd" 2>/dev/null && echo running || echo gone)"
TD=$(k8s_tunnel_dir aidc-u-alice)
assert_has "  and the log says so, once" "the dev pod could not be read; keeping the forward" "$(cat "$TD/demo-18080.log")"
assert_eq "  ..." "1" "$(grep -c 'could not be read' "$TD/demo-18080.log")"
rm -f "$K_STATE/pod_fail"; sleep 2
assert_eq "  when it can be read again (the same pod), still the same forward" "no|running" \
    "$([ -e "$K_STATE/pf.3" ] && echo yes || echo no)|$(kill -0 "$fwd" 2>/dev/null && echo running || echo gone)"
k8s_tunnel_stop aidc-u-alice demo 18080
assert_eq "stop ends the supervisor" "gone" "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
assert_eq "  and deletes its log" "" "$(names_in "$TD" demo-18080.)"
sleep 0.5
assert_eq "  and its port-forward" "" "$(pgrep -f 'sleep 300' || true)"
assert_eq "  and forgets the tunnel" "" "$(k8s_tunnels aidc-u-alice demo)"
# The log is capped while the tunnel runs: a busy port's "Handling connection" lines do not
# pile up. And a new supervisor starts a fresh log, the last one kept once.
set_uid uid1; rm -f "$K_STATE"/pf.*
printf 'an old line\n' > "$TD/demo-18080.log"
AIDC_K8S_TUNNEL_LOG_BYTES=2000 k8s_tunnel_start aidc-u-alice demo 18080 8080 2>&1
assert_eq "a new supervisor's log starts fresh; the last one is kept as .log.1" "0|an old line" \
    "$(grep -c 'an old line' "$TD/demo-18080.log")|$(cat "$TD/demo-18080.log.1")"
head -c 5000 /dev/zero | tr '\0' 'x' >> "$TD/demo-18080.log"
for _ in $(seq 1 20); do grep -q 'log capped' "$TD/demo-18080.log" 2>/dev/null && break; sleep 0.5; done
assert_has "past the cap the log is emptied, saying so" "log capped at 2000 bytes" "$(cat "$TD/demo-18080.log")"
assert_eq "  well under the cap now; the older lines are in .log.1" "yes|yes" \
    "$([ "$(wc -c < "$TD/demo-18080.log")" -lt 2000 ] && echo yes)|$(grep -q xxxxx "$TD/demo-18080.log.1" && echo yes)"
k8s_tunnel_stop aidc-u-alice demo 18080
assert_eq "  stop deletes both" "" "$(names_in "$TD" demo-18080.)"
out=$(K_PF_BUSY=1 k8s_tunnel_start aidc-u-alice demo 18080 8080 2>&1); rc=$?
assert_has "a host port in use here is said so" "localhost:18080 is taken on this machine" "$out"
assert_eq "  start fails" 1 "$rc"
assert_eq "  and leaves no supervisor" "" "$(k8s_tunnels aidc-u-alice demo)"

echo "=== a tunnel whose session was killed elsewhere ==="
export AIDC_K8S_TUNNEL_GONE_CHECKS=2
set_uid uid1; rm -f "$K_STATE"/pf.* "$K_STATE/sts_gone" "$K_STATE/sts_fail"
k8s_tunnel_start aidc-u-alice demo 18080 8080 2>&1
pid=$(k8s_tunnel_pid aidc-u-alice demo 18080) || pid=""
# The dev pod goes (a restart replacing it, or a kill): while its StatefulSet is there, the
# supervisor waits for the next pod.
set_uid none
sleep 4
assert_eq "no dev pod but its StatefulSet there (a restart): the supervisor waits" "running" "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
# The cluster not answering is never "the session is gone".
touch "$K_STATE/sts_fail"; sleep 4
assert_eq "a read of the StatefulSet that fails is not 'gone'" "running" "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
rm -f "$K_STATE/sts_fail"; touch "$K_STATE/sts_gone"
for _ in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
assert_eq "the StatefulSet not found (aidc kill on another machine): the supervisor stops by itself" "gone" \
    "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
assert_eq "  and the tunnel is forgotten" "" "$(k8s_tunnels aidc-u-alice demo)"
assert_eq "  its pid, spec and log all deleted (the session is gone: nothing left to read)" "" \
    "$(names_in "$(k8s_tunnel_dir aidc-u-alice)" demo-18080.)"
rm -f "$K_STATE/sts_gone"; unset AIDC_K8S_TUNNEL_GONE_CHECKS

run() { : > "$K_APPLIED"; : > "$K_LOG"; (cd "$HOME" && "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null); echo "exit=$?"; }

echo "=== aidc proxy on Kubernetes ==="
set_uid uid1; rm -f "$K_STATE"/pf.*
out=$(K_EXISTS=1 run proxy demo add 18080:8080)
assert_has "add starts a tunnel" "tunnel: localhost:18080 -> demo:8080" "$out"
out=$(K_EXISTS=1 K_PORTS=18080:8080 run proxy demo ls)
assert_has "ls shows the declared ports" "declared (aidc create --port): 18080:8080" "$out"
assert_has "and this machine's tunnel, with its supervisor" "localhost:18080 -> demo:8080" "$out"
out=$(K_EXISTS=1 run status demo)
assert_has "status lists the tunnel" "localhost:18080 -> demo:8080  tunnel up" "$out"
out=$(K_EXISTS=1 run proxy demo rm 18080)
assert_has "rm stops it" "stopped the tunnel on localhost:18080" "$out"
out=$(K_EXISTS=1 K_PORTS=18080:8080 run proxy demo up)
assert_has "up starts the declared ports on this machine" "tunnel: localhost:18080 -> demo:8080" "$out"
out=$(K_EXISTS=1 run proxy demo clear)
assert_has "clear stops every tunnel of the session" "stopped the tunnels on localhost:18080" "$out"
out=$(K_EXISTS=1 run proxy demo add 99999)
assert_has "a bad port is refused" "invalid host port" "$out"

echo "=== aidc egress on Kubernetes (live, no restart) ==="
rm -f "$K_STATE/relays.json" "$K_STATE/nets.json" "$K_STATE/names"
out=$(K_EXISTS=1 run egress demo add 192.168.5.21:22)
assert_has "add makes the relay" "egress: aidc-demo-egress-192-168-5-21:22 -> 192.168.5.21:22 (live" "$out"
assert_has "  its Deployment, Service and policies" "kind: Deployment" "$(cat "$K_APPLIED")"
assert_has "  writes its name into the responder" "exec -i pod/demo-proxy-abc -c names" "$(cat "$K_LOG")"
assert_not_has "  and never touches the dev pod" "demo-dev-0 --" "$(grep -E 'delete|patch|rollout restart' "$K_LOG")"
assert_not_has "  (no StatefulSet change)" "statefulset" "$(grep -E 'apply|patch' "$K_LOG")"
assert_not_has "  a proxy that takes its relays: nothing to advise" "from before aidc 2.0.0-beta.13" "$out"
rm -f "$K_STATE/relays.json"
# What writes the names in the pod, run for real in a folder of this test. The first writer's input stays open
# while a second one writes all of its own.
N="$SCRATCH/names"; sed "s#/var/aidc/names#$N#g" "$K_STATE/names.sh" > "$SCRATCH/names.sh"
names_of() { printf '== hosts\n10.0.0.%s host%s\n== domains\n10.0.0.%s dom%s\n== relays\nrelay%s\n' "$1" "$1" "$1" "$1" "$1"; }
written() { tr '\n' ' ' < "$N/hosts"; tr '\n' ' ' < "$N/relay/domains"; tr '\n' ' ' < "$N/relay/relays"; find "$N" -type f | wc -l | tr -d ' '; }
rc=0; sh "$SCRATCH/names.sh" < "$K_STATE/names" || rc=$?
assert_eq "what aidc sends is written in the pod, whole" "0 $(grep -v '^== ' "$K_STATE/names" | grep .)" "$rc $(cat "$N/hosts" "$N/relay/domains" "$N/relay/relays")"
mkfifo "$SCRATCH/slow"; sh "$SCRATCH/names.sh" < "$SCRATCH/slow" & first=$!
exec 7> "$SCRATCH/slow"; names_of 1 | head -n 2 >&7
for _ in $(seq 50); do [ -z "$(find "$N" -name '.hosts*')" ] || break; sleep 0.1; done
rc=0; names_of 2 | sh "$SCRATCH/names.sh" || rc=$?
assert_eq "a second writer at the same moment writes all of its own" "0 10.0.0.2 host2 10.0.0.2 dom2 relay2 " "$rc $(written | sed 's/[0-9]*$//')"
names_of 1 | tail -n +3 >&7; exec 7>&-; rc=0; wait "$first" || rc=$?
assert_eq "  and so does the first, and nothing else is left" "0 10.0.0.1 host1 10.0.0.1 dom1 relay1 3" "$rc $(written)"
there='Error from server (AlreadyExists): error when creating "STDIN": services "demo-egress-192-168-5-21" already exists'
echo 1 > "$K_STATE/refused-applies"; out=$(K_EXISTS=1 K_APPLY_SAYS="$there" run egress demo add 192.168.5.21:22)
assert_has "a relay that another command made at the same moment is taken" "exit=0" "$out"
assert_not_has "  without a word of it" "AlreadyExists" "$out"
rm -f "$K_STATE/relays.json"
echo 9 > "$K_STATE/refused-applies"; out=$(K_EXISTS=1 K_APPLY_SAYS="Error from server (Forbidden): not yours" run egress demo add 192.168.5.21:22)
assert_has "one the cluster refuses fails" "exit=1" "$out"
assert_has "  with the cluster's reason" "did not take the relay for 192.168.5.21: Error from server (Forbidden): not yours" "$out"
assert_eq "  and is not asked for again" 8 "$(cat "$K_STATE/refused-applies")"
out=$(K_EXISTS=1 K_APPLY_SAYS="" run egress demo add 192.168.5.21:22)
assert_has "  one that fails without a word fails too" "exit=1" "$out"
rm -f "$K_STATE/relays.json" "$K_STATE/refused-applies"
out=$(K_EXISTS=1 K_OLD_PROXY=1 run egress demo add '*.sites.example.org:443' 2>&1)
assert_has "a proxy from before: the relay is made, and it says it is reached directly only, a domain relay not at all, and what to run" \
    "proxy is from before aidc 2.0.0-beta.13: it is reached directly only (not through the proxy settings), and a domain relay not at all; aidc upgrade demo brings its proxy along" "$out"
rm -f "$K_STATE/relays.json"

echo "=== aidc upgrade's relay refresh ==="
: > "$K_APPLIED"; : > "$K_LOG"; rm -f "$K_STATE/names"
k8s_render_relay demo db.lan.example.org 192.168.5.20 declared demo-audit-1 "$SEL" 5432 6432 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: .}' > "$K_STATE/relays.json"
k8s_relays_refresh aidc-u-alice demo 2>/dev/null; rc=$?
assert_eq "it succeeds" 0 "$rc"
assert_eq "each relay is rendered again by this version, to its address and ports, with the proxy's policy" \
    "demo-egress-db-lan-example-org-proxy" \
    "$(yq -N ea 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-egress-db-lan-example-org-proxy") | .metadata.name' "$K_APPLIED")"
assert_eq "...on its audit claim, read from the session" '"demo-audit-20261124050000"' \
    "$(yq -N ea 'select(.kind == "Deployment") | .spec.template.spec.volumes[0].persistentVolumeClaim.claimName' -o=json "$K_APPLIED")"
assert_has "...to the same address and ports" "TCP:192.168.5.20:6432" "$(cat "$K_APPLIED")"
assert_has "then the names are written as this version's names container reads them" "== relays
db.lan.example.org" "$(cat "$K_STATE/names" 2>/dev/null)"
rm -f "$K_STATE/relays.json"
rm -f "$K_STATE/relays.json"
out=$(K_EXISTS=1 K_LOCAL_ADDRS=192.168.5.21 K_ROUTE_SRC=10.0.23.7 run egress demo add 192.168.5.21:443)
assert_has "a destination that is this machine: relayed to the address the cluster reaches it at" \
    "egress: 192.168.5.21 is this machine: the cluster reaches it at 10.0.23.7, the address this machine reaches the cluster from" "$out"
assert_has "...the relay goes there" "-> 10.0.23.7:443 (live" "$out"
assert_has "...the route asked is to the API server's address" "ip route get" "$(cat "$K_LOG")"
out=$(K_EXISTS=1 K_LOCAL_ADDRS=192.168.5.21 run egress demo add 192.168.5.21:444)
assert_has "this machine's, but the route unread: kept, said so" "which of its addresses the cluster reaches could not be read here: 192.168.5.21 is used" "$out"
rm -f "$K_STATE/relays.json"
out=$(K_EXISTS=1 K_ROUTE_SRC=10.0.23.7 run egress demo add 127.0.1.1:443)
assert_has "a loopback address is this machine (a name for it in /etc/hosts): relayed to where the cluster reaches it" \
    "-> 10.0.23.7:443 (live" "$out"
rm -f "$K_STATE/relays.json"
out=$(K_EXISTS=1 run egress demo add 127.0.0.1:5432)
assert_has "a loopback destination whose route cannot be read is refused" "is loopback" "$out"
assert_eq "  and nothing is made" "" "$(cat "$K_APPLIED")"
k8s_render_relay demo 192.168.5.21 192.168.5.21 live a "$SEL" 22 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: [.[] | .status = {readyReplicas: 1}]}' > "$K_STATE/relays.json"
out=$(K_EXISTS=1 run egress demo ls)
assert_has "ls lists it" "aidc-demo-egress-192-168-5-21:22" "$out"
out=$(K_EXISTS=1 run egress demo add 192.168.5.21:2222)
assert_has "a second port on the same host re-makes its relay with both" "aidc/egress-ports: \"22 2222\"" "$(cat "$K_APPLIED")"
k8s_render_relay demo 192.168.5.21 192.168.5.21 live a "$SEL" 22 2222 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: [.[] | .status = {readyReplicas: 1}]}' > "$K_STATE/relays.json"
: > "$K_APPLIED"
out=$(K_EXISTS=1 K_TAINTED=1 run egress demo rm 192.168.5.21:22)
assert_has "on a tainted session, rm of one of two ports removes the whole relay (re-making it would undo the freeze)" \
    "the whole relay for 192.168.5.21 is removed, not re-made with port(s) 2222" "$out"
assert_eq "  (nothing re-applied)" "" "$(cat "$K_APPLIED")"
assert_has "  (the relay deleted)" "delete deployment/demo-egress-192-168-5-21" "$(cat "$K_LOG")"
k8s_render_relay demo 192.168.5.21 192.168.5.21 live a "$SEL" 22 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: [.[] | .status = {readyReplicas: 1}]}' > "$K_STATE/relays.json"
out=$(K_EXISTS=1 run egress demo rm 192.168.5.21:22)
assert_has "rm of its only port removes the relay" "delete deployment/demo-egress-192-168-5-21 service/demo-egress-192-168-5-21 networkpolicy/demo-egress-192-168-5-21 networkpolicy/demo-egress-192-168-5-21-dev" "$(cat "$K_LOG")"
assert_has "  and writes the names again" "exec -i pod/demo-proxy-abc -c names" "$(cat "$K_LOG")"

: > "$K_APPLIED"
out=$(K_EXISTS=1 K_TAINTED=1 run egress demo add 192.168.5.21:5432)
assert_has "a tainted session gets no new relay (SEC-06: never cleaned, no new way out)" "demo is tainted: it gets no new way out" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
out=$(K_EXISTS=1 K_POLICY_DOWN=1 run egress demo add 192.168.5.21:5432)
assert_has "a session whose taint cannot be read gets none either" "cannot tell whether demo is tainted" "$out"

echo "=== a relay whose name is at another address now, and a session's messages (k8s/messaging.sh) ==="
k8s_render_relay demo sites.example.org 192.0.2.80 live a "$SEL" 443 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: [.[] | .status = {readyReplicas: 1}]}' > "$K_STATE/relays.json"
: > "$K_APPLIED"
out=$(K_EXISTS=1 run egress demo add sites.example.org:443)
assert_eq "at the same address: nothing is made" "" "$(cat "$K_APPLIED")"
k8s_render_relay demo sites.example.org 192.0.2.79 live a "$SEL" 443 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: [.[] | .status = {readyReplicas: 1}]}' > "$K_STATE/relays.json"
in_cluster() { : > "$K_LOG"; AIDC_K8S_USER=alice bash "$AIDC_SCRIPTS/k8s/messaging.sh" demo "$@"; }
: > "$K_APPLIED"
out=$(K_EXISTS=1 in_cluster --way sites.example.org:443 </dev/null 2>/dev/null)
assert_eq "a session's way to its messaging service is its own, past the proxy" "direct" "$out"
assert_has "...a relay to where the name is now" "TCP:192.0.2.80:443" "$(cat "$K_APPLIED")"
echo '{"code": "c0de"}' | in_cluster join --stdin
assert_eq "what it joins with goes over standard input" '{"code": "c0de"}' "$(cat "$K_STATE/messaging.in")"
assert_has "...as the session's user" "-u vscode -H env HOME=/home/vscode 3tears-agent-messaging join --stdin" "$(cat "$K_LOG")"
assert_has "...with the proxy of its session, which sudo would drop" "sudo --preserve-env=HTTP_PROXY,HTTPS_PROXY,NO_PROXY," "$(cat "$K_LOG")"
assert_not_has "...and in no command line" "c0de" "$(cat "$K_LOG")"
K_NO_MESSAGING=1 in_cluster --way sites.example.org:443 </dev/null >/dev/null 2>&1; assert_eq "made before messages were: said so" 5 "$?"
touch "$K_STATE/sts_gone"; in_cluster status </dev/null >/dev/null 2>&1; assert_eq "no such session" 6 "$?"; rm "$K_STATE/sts_gone"
touch "$K_STATE/sts_fail"; in_cluster status </dev/null >/dev/null 2>&1; assert_eq "a cluster that does not answer is not a session that is gone" 1 "$?"; rm "$K_STATE/sts_fail"

assert_eq "whether its Claude has the hooks is asked in the session" no "$(K_HOOKS=no in_cluster --hooks)"
echo "--- a service at an IPv4 address"
rm -f "$K_STATE/relays.json"; : > "$K_APPLIED"
out=$(K_EXISTS=1 in_cluster --way 192.168.5.30:8080 </dev/null 2>/dev/null)
assert_eq "the session calls it through its proxy: no relay has that address" "proxy" "$out"
assert_has "...which may go there" "cidr: 192.168.5.30/32" "$(sed -n '/name: demo-egress-192-168-5-30-proxy/,/^---/p' "$K_APPLIED")"
rm -f "$K_STATE/relays.json"; : > "$K_APPLIED"
out=$(K_EXISTS=1 K_LOCAL_ADDRS=192.168.5.30 K_ROUTE_SRC=10.0.23.7 in_cluster --way 192.168.5.30:8080 </dev/null 2>&1); rc=$?
assert_eq "this machine, which the cluster reaches at another address: refused, not tried for days" 7 "$rc"
assert_has "...and it says which to set" "which the cluster reaches at 10.0.23.7" "$out"
assert_eq "...with nothing opened" "" "$(cat "$K_APPLIED")"
out=$(K_EXISTS=1 K_LOCAL_ADDRS=10.0.23.7 K_ROUTE_SRC=10.0.23.7 in_cluster --way 10.0.23.7:8080 </dev/null 2>/dev/null)
assert_eq "that one works" proxy "$out"
out=$(K_EXISTS=1 in_cluster --way 192.168.5.30:8080 </dev/null 2>/dev/null)
echo "--- whose relay it is"
assert_has "what aidc adds for messages is marked so" "annotate --overwrite deployment/demo-egress-192-168-5-30 aidc/egress-messages=8080" "$(cat "$K_LOG")"
k8s_render_relay demo sites.example.org 192.0.2.80 live a "$SEL" 443 \
    | yq -N ea 'select(.kind == "Deployment")' -o=json - | jq -s '{items: [.[] | .status = {readyReplicas: 1}]}' > "$K_STATE/relays.json"
K_EXISTS=1 in_cluster --way sites.example.org:443 </dev/null >/dev/null 2>&1
assert_not_has "one a person added is not taken over" "annotate" "$(cat "$K_LOG")"
K_EXISTS=1 in_cluster --no-way sites.example.org:443 2>/dev/null; assert_not_has "...nor taken away with the messages" "delete" "$(cat "$K_LOG")"
K_EXISTS=1 K_MESSAGES_PORT=443 in_cluster --no-way sites.example.org:443 2>/dev/null; assert_has "aidc's own is" "delete deployment/demo-egress-sites-example-org" "$(cat "$K_LOG")"
: > "$K_LOG"; out=$(K_EXISTS=1 K_MESSAGES_PORT=443 run egress demo add sites.example.org:443)
assert_has "a person who adds the same one has it from then on" "annotate --overwrite deployment/demo-egress-sites-example-org aidc/egress-messages-" "$(cat "$K_LOG")"

echo "=== aidc network on Kubernetes ==="
rm -f "$K_STATE/relays.json" "$K_STATE/nets.json"
out=$(K_EXISTS=1 run network demo add kube-system)
assert_has "a system namespace is refused" "refusing kube-system" "$out"
out=$(K_EXISTS=1 run network demo add aidc-u-alice)
assert_has "the user's own namespace (the git login, other sessions) is refused" "refusing aidc-u-alice" "$out"
: > "$K_APPLIED"
out=$(K_EXISTS=1 K_CANI_SVC=no run network demo add shop)
assert_has "add of a namespace the credentials may not read is refused, naming the admin's grant" \
    "your credentials may not read the Services of shop: an admin grants it with \`aidc user allow-network alice shop\`" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
out=$(K_EXISTS=1 run network demo add shop)
assert_has "add lets the session reach the namespace" "network: demo -> every pod of shop, any port" "$out"
assert_has "  says it bypasses squid" "NOT proxied by squid" "$out"
assert_has "  by its own policy" "name: demo-net-shop" "$(cat "$K_APPLIED")"
# A Service made in shop later: the names are read again on sync, and on add of shop again.
echo '{"items":[{"metadata":{"annotations":{"aidc/network":"shop"}}}]}' > "$K_STATE/nets.json"
rm -f "$K_STATE/names"
out=$(K_EXISTS=1 run network demo sync)
assert_has "sync reads the given namespaces' Services again" "-n shop get service -o json" "$(cat "$K_LOG")"
assert_has "  and writes them into the responder" "10.45.8.8 db.shop db.shop.svc db.shop.svc.cluster.local" "$(cat "$K_STATE/names" 2>/dev/null)"
assert_has "  saying so" "as they are now" "$out"
rm -f "$K_STATE/names"
out=$(K_EXISTS=1 run network demo add shop)
assert_has "add of a namespace already given reads its Services again" "reading its Services again" "$out"
assert_has "  into the responder" "10.45.8.8 db.shop" "$(cat "$K_STATE/names" 2>/dev/null)"
assert_eq "  and changes no policy" "" "$(cat "$K_APPLIED")"
: > "$K_APPLIED"
out=$(K_EXISTS=1 K_TAINTED=1 run network demo add shop)
assert_has "a tainted session is given no namespace" "demo is tainted: it gets no new way out" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
out=$(K_EXISTS=1 run network demo --help)
assert_has "help says the names are read on create, add, rm, sync and egress changes" "resolves after the next sync" "$out"
rm -f "$K_STATE/nets.json"

echo "=== aidc create: the new flags ==="
mkdir -p "$HOME/code/p"
crun() { : > "$K_APPLIED"; : > "$K_LOG"; (cd "$HOME/code/p" && "$AIDC_ROOT/scripts/aidc" create demo --on cluster "$@" 2>&1 </dev/null); echo "exit=$?"; }
out=$(crun --port 70000)
assert_has "a bad --port is refused before anything is made" "invalid --port/ports: entry: 70000" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
out=$(crun --login)
assert_has "--login with nothing exposed is refused" "give --expose <port> too" "$out"
out=$(crun --dns 1.1.1.1 --dns 1.0.0.1 --dns 9.9.9.9 --dns 8.8.8.8)
assert_has "more than three DNS servers is refused (a pod takes three)" "at most 3 DNS servers" "$out"
out=$(crun --dns fd00::53)
assert_has "an IPv6 DNS server is refused on this backend" "an IPv4 address on a cluster" "$out"
out=$(crun --network kube-system)
assert_has "a refused --network is refused before anything is made" "refusing --network kube-system" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
out=$(crun --egress-tcp 127.0.0.1:22)
assert_has "a loopback --egress-tcp is refused before anything is made" "is loopback" "$out"
out=$(K_INGRESS_HOSTS=demo-alice.pages.example.org crun --expose 8080)
assert_has "a page name another Ingress serves is refused, saying which" "already served by ingress other/site" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
# The clash check with a user's own credentials, which may not list other namespaces' Ingresses
# (not granted: it would show every user's page names). Their own namespace is still read; the
# admission policy keeps other users' Ingresses off their names.
: > "$K_LOG"
got=$(K_INGRESS_HOSTS=demo-alice.pages.example.org K_INGRESS_NS=aidc-u-alice K_INGRESS_A=forbidden k8s_expose_taken aidc-u-alice demo-alice.pages.example.org); rc=$?
assert_eq "user credentials: a clash in their own namespace is found" "0 aidc-u-alice/site" "$rc $got"
got=$(K_INGRESS_HOSTS=demo-alice.pages.example.org K_INGRESS_A=forbidden k8s_expose_taken aidc-u-alice demo-alice.pages.example.org 2>&1); rc=$?
assert_eq "user credentials: every namespace cannot be read, so the check skips it without failing" "1 " "$rc $got"
assert_has "  (it was asked)" "-A get ingress" "$(cat "$K_LOG")"
got=$(K_INGRESS_HOSTS=demo-alice.pages.example.org k8s_expose_taken aidc-u-alice demo-alice.pages.example.org); rc=$?
assert_eq "admin credentials: a clash in another namespace is found" "0 other/site" "$rc $got"
out=$(K_CANI_SVC=no crun --network shop)
assert_has "a --network namespace the credentials may not read is refused, naming the admin's grant" \
    "aidc user allow-network alice shop" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
sed -i '/ingress:/d' "$HOME/.config/aidc/config.yaml"
out=$(crun --expose 8080)
assert_has "--expose with no ingress in the config is refused" "kubernetes.ingress.domain" "$out"

echo "=== clean-env on Kubernetes ==="
out=$(K_EXISTS=1 run clean-env demo --yes --on cluster)
assert_has "a running session is refused (aidc kill is for that)" "is running: aidc kill demo" "$out"
out=$(run clean-env demo --project /x --on cluster)
assert_has "--project is Docker's" "--project is about Docker" "$out"

# What a session left behind: a relay (app=egress, so not the session), a page with a
# cert-manager certificate, a claim; and a tunnel on this machine.
export K_EXPOSE_JSON='{"items":[{"metadata":{"annotations":{"cert-manager.io/cluster-issuer":"le"}},"spec":{"tls":[{"hosts":["demo-alice.pages.example.org"],"secretName":"demo-expose-8080-tls"}]}}]}'
export K_LEFT='Deployment/demo-egress-db-lan-example-org
Ingress/demo-expose-8080
PersistentVolumeClaim/demo-home
'
set_uid uid1; rm -f "$K_STATE"/pf.*
k8s_tunnel_start aidc-u-alice demo 18080 8080 2>&1
pid=$(k8s_tunnel_pid aidc-u-alice demo 18080) || pid=""
for answer in n "" yes; do
    : > "$K_LOG"
    out=$( (cd "$HOME" && printf '%s\n' "$answer" | K_RELAY_LEFT=1 "$AIDC_ROOT/scripts/aidc" clean-env demo --on cluster 2>&1); echo "exit=$?")
    assert_has "clean-env lists what is left before asking (answer '${answer}')" "Ingress/demo-expose-8080" "$out"
    assert_has "  this machine's tunnel too" "tunnel localhost:18080 (this machine)" "$out"
    assert_has "  any answer but y removes nothing" "aborted" "$out"
    assert_eq "  (no delete issued)" "" "$(grep ' delete ' "$K_LOG")"
    assert_eq "  (the tunnel still runs)" "running" "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
done
: > "$K_LOG"
out=$( (cd "$HOME" && printf 'y\n' | K_RELAY_LEFT=1 "$AIDC_ROOT/scripts/aidc" clean-env demo --on cluster 2>&1); echo "exit=$?")
assert_has "a session whose relay alone is left is not 'running': y removes what is left" "removed what demo left behind" "$out"
assert_eq "  exactly these deletes: the pages, login, certificate, then the session's objects, then its claims but the kept audit one" \
"-n aidc-u-alice delete ingress -l aidc/session=demo,app=expose --ignore-not-found
-n aidc-u-alice delete middlewares.traefik.io demo-login --ignore-not-found --wait=false
-n aidc-u-alice delete secret demo-login --ignore-not-found --wait=false
-n aidc-u-alice delete secret demo-expose-8080-tls --ignore-not-found --wait=false
-n aidc-u-alice delete deployment,service,networkpolicy,configmap -l aidc/session=demo --ignore-not-found
-n aidc-u-alice delete pvc -l aidc/session=demo,aidc/kept!=audit --ignore-not-found --wait=false" \
    "$(grep ' delete ' "$K_LOG")"
assert_eq "  this machine's tunnel is stopped" "gone" "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
assert_eq "  and forgotten" "" "$(k8s_tunnels aidc-u-alice demo)"

echo "=== kill on Kubernetes: the pages and this machine's tunnels ==="
set_uid uid1; rm -f "$K_STATE"/pf.*
k8s_tunnel_start aidc-u-alice demo 18080 8080 2>&1
pid=$(k8s_tunnel_pid aidc-u-alice demo 18080) || pid=""
# A log left by a supervisor that ended without a stop (a reboot), and another session's
# (demo-x) whose name starts with this one's.
printf 'left\n' > "$TD/demo-19090.log"; printf 'theirs\n' > "$TD/demo-x-18080.log"
out=$(K_EXISTS=1 run kill demo --on cluster)
assert_has "kill says which tunnels it stopped" "stopped this machine's tunnels on localhost:18080" "$out"
assert_eq "  the supervisor is gone" "gone" "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
assert_eq "  and forgotten" "" "$(k8s_tunnels aidc-u-alice demo)"
assert_eq "  every tunnel file of the session deleted, a leftover log too; demo-x's kept" "demo-x-18080.log" \
    "$(names_in "$TD" demo-)"
rm -f "$TD/demo-x-18080.log"
assert_eq "kill removes the pages, login and certificate, then the session, then its claims but the kept audit one, then its Claude token Secret (if any)" \
"-n aidc-u-alice delete ingress -l aidc/session=demo,app=expose --ignore-not-found
-n aidc-u-alice delete middlewares.traefik.io demo-login --ignore-not-found --wait=false
-n aidc-u-alice delete secret demo-login --ignore-not-found --wait=false
-n aidc-u-alice delete secret demo-expose-8080-tls --ignore-not-found --wait=false
-n aidc-u-alice delete statefulset,deployment,service,networkpolicy,configmap -l aidc/session=demo --wait=true
-n aidc-u-alice delete pvc -l aidc/session=demo,aidc/kept!=audit --wait=false
-n aidc-u-alice delete secret demo-claude-token --ignore-not-found" \
    "$(grep ' delete ' "$K_LOG")"

echo "=== removing pages when the cluster does not answer: no certificate left unsaid ==="
export AIDC_K8S_READ_WAIT=0
echo 1 > "$K_STATE/expose_fail"; : > "$K_LOG"
out=$(k8s_expose_remove aidc-u-alice demo 2>&1); rc=$?
assert_eq "one failed read of the pages is tried again, then all is removed" "0|2" \
    "${rc}|$(grep -c 'get ingress -l aidc/session=demo,app=expose -o json' "$K_LOG")"
assert_has "  the certificate the pages name included" "delete secret demo-expose-8080-tls" "$(cat "$K_LOG")"
echo 3 > "$K_STATE/expose_fail"; : > "$K_LOG"
out=$(k8s_expose_remove aidc-u-alice demo 2>&1); rc=$?
assert_eq "a read that keeps failing: returns 1, and removes nothing (the pages are how the certificates are found)" "1|" \
    "${rc}|$(grep ' delete ' "$K_LOG" || true)"
assert_has "  saying so" "cannot read demo's pages" "$out"
echo 3 > "$K_STATE/expose_fail"; : > "$K_LOG"
out=$(K_EXISTS=1 run kill demo --on cluster)
assert_has "aidc kill says the pages were not removed" "WARNING: the session's pages could not be removed" "$out"
assert_has "  and why" "left them all in place" "$out"
assert_not_has "  their Ingresses kept for a later kill or clean-env" "delete ingress" "$(cat "$K_LOG")"
rm -f "$K_STATE/expose_fail"; : > "$K_LOG"
out=$(K_SECRET_FAIL=1 k8s_expose_remove aidc-u-alice demo 2>&1); rc=$?
assert_eq "a certificate that cannot be deleted: returns 1" "1" "$rc"
assert_has "  naming it" "could not delete demo's page certificate(s): demo-expose-8080-tls" "$out"
unset AIDC_K8S_READ_WAIT
unset K_EXPOSE_JSON K_LEFT

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
