#!/usr/bin/env bash
# Unit tests for the user's MCP server in the cluster: `aidc mcp start|stop|status|logs|token`
# with the kubernetes backend (scripts/k8s/mcp.sh) and its manifests (scripts/k8s/manifests.sh,
# k8s_render_mcp, k8s_render_mcp_state, k8s_render_mcp_token, k8s_mcp_config).
#
# kubectl and docker are PATH stubs; HOME holds the config. Needs yq and jq; skips without them.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-mcp-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"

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

# kubectl stub: logs each call's argv (one line) to $K_LOG; apply and create -f - append their
# stdin to $K_APPLIED, each a document of its own.
#   config view               the kubeconfig's server: $K_SERVER (default https://192.0.2.10:6443)
#   config view ... certificate-authority-data   its cluster CA, base64: $K_CA (default none)
#   get secret aidc-mcp-token  base64 of $K_TOKEN when set; K_SECRET_READ_FAIL=1: no answer
#   get pvc transcripts|aidc-mcp-state  there unless K_NO_TRANSCRIPTS / K_NO_STATE
#   get deployment aidc-mcp   "aidc-mcp|1" when K_RUNNING=1, "aidc-mcp|" when K_STARTING=1
#   exec ... printenv         the API server's in-cluster Service address, 10.43.0.1 / 443
#   exec ... tail             the access log's last line
#   get nodes -l ...control-plane  the control-plane nodes' InternalIPs: $K_CP_NODES, one a line
#   exec ... kubectl --server https://<ep>  the pod asking the API server there: fails for each
#                             <ep> in $K_UNREACHABLE (space-separated)
#                             (every one with K_EXEC_FAIL=1, as an exec that fails itself)
#   get configmap aidc-mcp-config  the running server's kubeconfig, at $K_HELD when set
#   get deployment aidc-mcp ... image-digest  the running pod template's image digest:
#                             $K_RUNNING_DIGEST (K_DIGEST_READ_FAIL=1: no answer)
cat > "$SCRATCH/bin/kubectl" <<'STUB_K8S_MCP_x41'
#!/bin/sh
printf '%s\n' "$*" >> "$K_LOG"
case "$*" in
    # K_IMG_MISSING: the image check finds this version's image missing (lib.sh, k8s_images_check).
    # K_IMG_PENDING: the check's pod is still pulling (the check waits).
    *"app=image-check"*) [ -n "${K_IMG_PENDING:-}" ] && { printf '%s\n' '{"items":[{"metadata":{},"status":{"containerStatuses":[{"name":"mcp","state":{"waiting":{"reason":"ContainerCreating"}}}]}}]}'; exit 0; }
        [ -n "${K_IMG_MISSING:-}" ] && printf '%s\n' '{"items":[{"metadata":{},"status":{"containerStatuses":[{"name":"mcp","state":{"waiting":{"reason":"ErrImagePull","message":"not found"}}}]}}]}'; exit 0 ;;
    # Another aidc user's settings (CLI-32): $K_SETTINGS, as YAML.
    *"get configmap aidc-settings"*) [ -z "${K_SETTINGS:-}" ] || jq -n -c --arg c "$K_SETTINGS" '{metadata:{resourceVersion:"1"},data:{"config.yaml":$c}}' ;;
    *"config view"*"certificate-authority-data"*) printf '%s' "${K_CA:-}" ;;
    *"config view"*) printf '%s' "${K_SERVER-https://192.0.2.10:6443}" ;;
    # auth can-i create pods (in the system namespace): ${K_CAN_BUILD:-yes}; no is a cluster user
    *"auth can-i create pods -n aidc-system"*) echo "${K_CAN_BUILD:-yes}"; [ "${K_CAN_BUILD:-yes}" = yes ]; exit ;;
    *"get runtimeclass"*) echo '{"scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    *"get secret aidc-mcp-token"*)
        [ "${K_SECRET_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ -z "${K_TOKEN:-}" ] || printf '%s' "$K_TOKEN" | base64 | tr -d '\n' ;;
    *"get pvc disk"*storageClassName*) printf '%s' "${K_DISK_CLASS:-}" ;;
    *"get configmap storage-state"*) printf '%s %s' "${K_STORAGE_KEY:-}" "$(date +%s)" ;;
    *"get pvc transcripts"*) [ "${K_NO_TRANSCRIPTS:-}" = 1 ] || echo "persistentvolumeclaim/transcripts" ;;
    *"get pvc aidc-mcp-state"*) [ "${K_NO_STATE:-}" = 1 ] || echo "persistentvolumeclaim/aidc-mcp-state" ;;
    # the running server's session_create (K_HELD_SC), read when this machine's config names none
    *"get deployment aidc-mcp"*"AIDC_MCP_ALLOWED_SESSIONS"*)
        printf '%s' "${K_ALLOWED:-}"; exit 0 ;;
    *"get deployment aidc-mcp"*"AIDC_MCP_SESSION_CREATE"*)
        [ "${K_SC_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        printf '%s' "${K_HELD_SC:-}" ;;
    # the repos the running server may add (K_HELD_RA), read when this machine's config names none
    *"get deployment aidc-mcp"*"AIDC_MCP_REPO_ADD"*)
        [ "${K_RA_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        printf '%s' "${K_HELD_RA:-}" ;;
    # the Deployment's generation: an apply that changes its template raises it (K_GEN_MOVES=1)
    *"get deployment aidc-mcp"*"metadata.generation"*)
        if [ "${K_GEN_MOVES:-}" = 1 ] && grep -q 'aidc/image-digest' "$K_APPLIED"; then printf 8; else printf 7; fi ;;
    *"get deployment aidc-mcp"*"image-digest"*)
        [ "${K_DIGEST_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        printf '%s' "${K_RUNNING_DIGEST:-}" ;;
    *"get deployment aidc-mcp"*)
        [ "${K_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        if [ "${K_RUNNING:-}" = 1 ]; then printf 'aidc-mcp|1'; elif [ "${K_STARTING:-}" = 1 ]; then printf 'aidc-mcp|'; fi ;;
    *"create configmap"*)
        jq -Rs '{apiVersion: "v1", kind: "ConfigMap", metadata: {name: "aidc-mcp-config", namespace: "aidc-u-alice"}, data: {"config.yaml": .}}' ;;
    *"apply -f -"*|*"create -f -"*)
        [ "${K_CREATE_FAIL:-}" = 1 ] && case "$*" in *"create -f -"*) cat >/dev/null; exit 1 ;; esac
        { echo '---'; cat; } >> "$K_APPLIED" ;;
    *"rollout status"*) [ "${K_ROLLOUT_FAIL:-}" = 1 ] && { echo 'timed out' >&2; exit 1; } ;;
    # the callback reachability check (mcp_callback_check): K_CB_UNREACHABLE=1 the connection
    # times out in the pod; K_CB_REFUSED=1 it is refused; K_CB_EXEC_FAIL=1 the exec itself fails.
    *"exec deployment/aidc-mcp -c mcp -- python -c"*)
        [ "${K_CB_EXEC_FAIL:-}" = 1 ] && { echo 'error: unable to upgrade connection: container not found ("mcp")' >&2; exit 1; }
        # as kubectl exec does: the pod's own exit code, and a line of its own after the pod's
        [ "${K_CB_UNREACHABLE:-}" = 1 ] && { echo 'TimeoutError timed out'; echo 'command terminated with exit code 4' >&2; exit 4; }
        [ "${K_CB_REFUSED:-}" = 1 ] && { echo 'command terminated with exit code 3' >&2; exit 3; }
        # K_CB_DOWN: addresses the pod times out on (the callback guard asks two)
        for d in ${K_CB_DOWN:-}; do
            case "$*" in *" $d "[0-9]*) echo 'TimeoutError timed out'; echo 'command terminated with exit code 4' >&2; exit 4 ;; esac
        done
        exit 0 ;;
    *"exec deployment/aidc-mcp -c mcp -- /aidc/scripts/aidc messages"*) ;;
    *"exec deployment/aidc-mcp -c mcp -- printenv"*)
        [ "${K_PRINTENV_FAIL:-}" = 1 ] && { echo 'error: unable to upgrade connection: container not found ("mcp")' >&2; exit 1; }
        printf '%s\n%s\n' "${K_SVC_HOST:-10.43.0.1}" "${K_SVC_PORT:-443}" ;;
    *"get nodes -l node-role.kubernetes.io/control-plane"*) [ -z "${K_CP_NODES:-}" ] || printf '%s\n' $K_CP_NODES ;;
    *"exec deployment/aidc-mcp -c mcp -- kubectl --server"*)
        [ "${K_EXEC_FAIL:-}" = 1 ] && { echo 'error: unable to upgrade connection: container not found ("mcp")' >&2; exit 1; }
        for u in ${K_UNREACHABLE:-}; do
            case "$*" in *"--server https://$u "*) echo "Unable to connect to the server: dial tcp $u: i/o timeout" >&2; exit 1 ;; esac
        done ;;
    *"exec deployment/aidc-mcp -c mcp -- tail"*) echo '{"event": "tool_call", "tool": "session_list"}' ;;
    *"exec deployment/aidc-mcp -c mcp -- sh -c"*)
        # the server's /status through jq, in its pod (aidc mcp status)
        # (K_STATUS_FAIL=1: the real script runs, its curl failing as curl does: exit 22, no output)
        if [ "${K_STATUS_FAIL:-}" = 1 ]; then
            while [ "$1" != "--" ]; do shift; done; shift
            PATH="$K_FAILING_CURL:$PATH" exec "$@"
        fi
        printf '  faces:       both\n  mesh:        registered (pod 0000000a-0000-4000-8000-00000000000a)\n  mesh audit:  2 failed publish(es) since the server started\n' ;;
    *"exec deployment/aidc-mcp -c mcp -- df"*) printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 5000 4000 1000 %s%% /var/lib/aidc-mcp\n' "${K_DF:-12}" ;;
    *"get configmap aidc-mcp-config"*) [ -z "${K_HELD:-}" ] || printf 'clusters:\n  - cluster: {server: "https://%s"}\n' "$K_HELD" ;;
    # the running server's callback policy, read by the callback guard: "<cidr> <port>"
    *"get networkpolicy aidc-mcp-callback -o jsonpath"*) printf '%s' "${K_CB_HELD:-}" ;;
    # the running server's own egress policies (K_HELD_POLICIES: callback nats state-l3), read by
    # the shared-settings check; K_SHARED_READ_FAIL=1 the cluster does not answer
    *"get networkpolicy aidc-mcp-"*" -o name"*)
        [ "${K_SHARED_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        for p in ${K_HELD_POLICIES:-}; do
            case "$*" in *"get networkpolicy aidc-mcp-${p} "*) echo "networkpolicy.networking.k8s.io/aidc-mcp-${p}" ;; esac
        done ;;
    *"get networkpolicy aidc-mcp"*)
        [ "${K_POLICY_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ -z "${K_POLICY:-}" ] || printf '%s' "$K_POLICY" ;;
    *"get pod -l app=aidc-mcp"*) printf '%s' "${K_WAITING:-}" ;;
    *"get ingressclass"*) [ "${K_NO_IC:-}" = 1 ] && { echo 'Error from server (NotFound): ingressclasses.networking.k8s.io "web" not found' >&2; exit 1; }
        printf 'traefik.io/ingress-controller' ;;
    *"get ingress aidc-mcp"*) [ "${K_INGRESS_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        printf '%s' "${K_EXPOSED:-}" ;;
    *"get ingress -o json"*) printf '%s' "${K_INGRESSES:-{\"items\":[]\}}" ;;
    *"delete secret"*) [ "${K_DELETE_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; } ;;
    *"delete ingress"*) [ "${K_INGRESS_DELETE_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; } ;;
    *" logs "*) echo "the server's log" ;;
esac
exit 0
STUB_K8S_MCP_x41
# docker stub: logs each call to $K_LOG and fails; with K_DOCKER_OK=1 it answers as a daemon
# with no aidc-mcp container yet and the server's image built, so `aidc mcp start --on
# local` starts one (its `run` arguments one a line in $K_DOCKER_RUN).
cat > "$SCRATCH/bin/docker" <<'STUB_K8S_MCP_DOCKER_x41'
#!/bin/sh
printf 'docker %s\n' "$*" >> "$K_LOG"
[ "${K_DOCKER_OK:-}" = 1 ] || exit 1
case "$1" in
    ps) exit 0 ;;
    run) shift; for a in "$@"; do printf '%s\n' "$a"; done > "$K_DOCKER_RUN"; echo cid ;;
    exec) exit 1 ;;
esac
exit 0
STUB_K8S_MCP_DOCKER_x41
# getent: api.cluster.test is 192.0.2.20, orchestrator.example.org 198.51.100.40, local.test
# 127.0.0.1; every other name has no address.
cat > "$SCRATCH/bin/getent" <<'GETENT_K8S_MCP_x41'
#!/bin/sh
case "$2" in
    api.cluster.test) echo "192.0.2.20      STREAM api.cluster.test" ;;
    orchestrator.example.org) echo "198.51.100.40   STREAM orchestrator.example.org" ;;
    local.test) echo "127.0.0.1       STREAM local.test" ;;
    # K_MCP_IP=after: no record until the server's Ingress is applied (a DNS server that answers
    # for Ingress hosts), then 10.9.9.9.
    mcp-alice.pages.example.org)
        case "${K_MCP_IP:-192.168.1.50}" in
            none) : ;;
            after) grep -q 'kind: Ingress' "$K_APPLIED" 2>/dev/null && echo "10.9.9.9   STREAM mcp-alice.pages.example.org" ;;
            after-public) grep -q 'kind: Ingress' "$K_APPLIED" 2>/dev/null && echo "203.0.113.9   STREAM mcp-alice.pages.example.org" ;;
            *) echo "${K_MCP_IP:-192.168.1.50}   STREAM mcp-alice.pages.example.org" ;;
        esac ;;
esac
GETENT_K8S_MCP_x41
# ip: this machine's addresses are $K_LOCAL_ADDRS (none by default), and it reaches every
# address from $K_ROUTE_SRC (none by default), so a machine is not the callback unless a test says.
cat > "$SCRATCH/bin/ip" <<'IP_K8S_MCP_x41'
#!/bin/sh
case "$*" in
    "-4 -o addr show") n=1; for a in ${K_LOCAL_ADDRS:-}; do echo "$n: eth$n    inet $a/24 brd x scope global eth$n"; n=$((n + 1)); done ;;
    "-4 route get "*) echo "ip route get $4" >> "$K_LOG"; [ -z "${K_ROUTE_SRC:-}" ] || echo "$4 via 10.255.0.1 dev eth9 src ${K_ROUTE_SRC} uid 1000" ;;
esac
exit 0
IP_K8S_MCP_x41
# uname -s is $K_UNAME (Linux by default). On Darwin aidc asks macOS's own tools, stubbed here
# from the same K_LOCAL_ADDRS and K_ROUTE_SRC: ifconfig, route -n get (interface en7), ipconfig.
cat > "$SCRATCH/bin/uname" <<'UNAME_K8S_MCP_x41'
#!/bin/sh
[ "$1" = -s ] && { echo "${K_UNAME:-Linux}"; exit 0; }
exec /usr/bin/env -i PATH=/usr/bin:/bin uname "$@"
UNAME_K8S_MCP_x41
cat > "$SCRATCH/bin/ifconfig" <<'IFCONFIG_K8S_MCP_x41'
#!/bin/sh
echo "lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384"
echo "	inet 127.0.0.1 netmask 0xff000000"
for a in ${K_LOCAL_ADDRS:-}; do echo "en7: flags=8863<UP> mtu 2800"; echo "	inet $a netmask 0xffffff00 broadcast x"; done
IFCONFIG_K8S_MCP_x41
cat > "$SCRATCH/bin/route" <<'ROUTE_K8S_MCP_x41'
#!/bin/sh
echo "route -n get $3" >> "$K_LOG"
[ -z "${K_ROUTE_SRC:-}" ] || printf '   route to: %s\ndestination: default\n  interface: en7\n' "$3"
ROUTE_K8S_MCP_x41
cat > "$SCRATCH/bin/ipconfig" <<'IPCONFIG_K8S_MCP_x41'
#!/bin/sh
[ "$1 $2" = "getifaddr en7" ] && [ -n "${K_ROUTE_SRC:-}" ] && echo "$K_ROUTE_SRC"
exit 0
IPCONFIG_K8S_MCP_x41
chmod +x "$SCRATCH/bin/kubectl" "$SCRATCH/bin/docker" "$SCRATCH/bin/getent" "$SCRATCH/bin/ip" \
    "$SCRATCH/bin/uname" "$SCRATCH/bin/ifconfig" "$SCRATCH/bin/route" "$SCRATCH/bin/ipconfig"

# a curl that fails as a server that does not answer makes it fail: no output, exit 22
mkdir -p "$SCRATCH/failing-curl"
printf '#!/bin/sh\necho "curl: (22) The requested URL returned error: 404" >&2\nexit 22\n' \
    > "$SCRATCH/failing-curl/curl"
chmod +x "$SCRATCH/failing-curl/curl"

export HOME="$SCRATCH/home" K_LOG="$SCRATCH/kubectl.log" K_APPLIED="$SCRATCH/applied.yaml" \
    K_FAILING_CURL="$SCRATCH/failing-curl" XDG_STATE_HOME="$SCRATCH/home/.local/state"
# docker and kubectl first on PATH are the stubs above, or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
# The image check before moving a service (lib.sh, k8s_images_check) gets no answer from the
# stand-in cluster here: it goes on at once (its own tests: test-k8s-session.sh).
export AIDC_K8S_IMAGE_CHECK_WAIT=0
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
CFG="$HOME/.config/aidc/config.yaml"
mkdir -p "$HOME/.kube"; : > "$HOME/.kube/alice.yaml"   # a login is there; the kubectl stub does not read it
write_config() {
    cat > "$CFG" <<'CFG_K8S_MCP_x41'
connection: cluster
profile: multi
ports: ["8080:8080"]
kubernetes:
  context: lab
  kubeconfig: ~/.kube/alice.yaml
  user: alice
  storage_class: shared-disk
  session_storage_class: scratch
orchestrator:
  callback_url: "https://orchestrator.example.org:8443"
CFG_K8S_MCP_x41
    [ -z "${1:-}" ] || printf '%s\n' "$1" >> "$CFG"
}
write_config
# The cluster server's own token file; the Docker server's is another (MCP-05, amended 2026-12-04).
TOKEN_FILE="$HOME/.config/aidc/mcp-token-kubernetes"
DOCKER_TOKEN_FILE="$HOME/.config/aidc/mcp-token"
run() { : > "$K_APPLIED"; : > "$K_LOG"; ("$AIDC_ROOT/scripts/aidc" mcp "$@" 2>&1 </dev/null); echo "exit=$?"; }
q() { yq -N e "$1" -o=json -I=0 "$K_APPLIED"; }
dep() { q "select(.kind == \"Deployment\") | $1" | tail -1; }
# pols: each NetworkPolicy applied, its egress addresses, one line per apply.
pols() { q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp") | [.spec.egress[].to[0].ipBlock.cidr]' | grep -vx '\[\]'; }
# cpol: the callback's own policy's egress, as <cidr>:<port>.
cpol() { q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-callback") | [.spec.egress[] | .to[0].ipBlock.cidr + ":" + (.ports[0].port | tostring)]' | grep -vx '\[\]' | tail -1; }
pod() { dep ".spec.template.spec | $1"; }
pod_meta() { dep ".spec.template.metadata | $1"; }
VERSION_TAG=$(head -n1 "$AIDC_ROOT/VERSION" | tr '+' '_')

echo "=== aidc mcp start: a first start ==="
rm -f "$TOKEN_FILE"
out=$(K_NO_STATE=1 run start)
assert_has "it starts and says so" "aidc-mcp (kubernetes, aidc-u-alice):" "$out"
assert_has "exit 0" "exit=0" "$out"
assert_eq "every object goes in the user's namespace" "aidc-u-alice" "$(q '.metadata.namespace' | sort -u | tr -d '"')"
secret_tok=$(q 'select(.kind == "Secret") | .stringData.token' | tr -d '"')
assert_eq "a token is made, as the Docker server's (32 random bytes, base64url)" yes \
    "$(printf '%s' "$secret_tok" | grep -E '^[A-Za-z0-9_-]{43}$' >/dev/null && echo yes || echo no)"
assert_eq "it is a Secret (MCP-05), labelled for the user's server" \
    '{"name":"aidc-mcp-token","namespace":"aidc-u-alice","labels":{"app.kubernetes.io/managed-by":"aidc","aidc/user":"alice","app":"aidc-mcp"}}' \
    "$(q 'select(.kind == "Secret") | .metadata')"
assert_not_has "the token is never on a command line" "$secret_tok" "$(cat "$K_LOG")"
assert_not_has "and never printed by start" "$secret_tok" "$out"
assert_eq "this machine has it at ~/.config/aidc/mcp-token-kubernetes, the Secret's own" "$secret_tok" "$(cat "$TOKEN_FILE")"
assert_eq "...mode 0600" 600 "$(stat -c %a "$TOKEN_FILE" 2>/dev/null || stat -f %Lp "$TOKEN_FILE")"
assert_eq "the token is in no ConfigMap" "" "$(q 'select(.kind == "ConfigMap") | .data[]' | grep -F "$secret_tok")"
cfg=$(q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .data["config.yaml"]' | jq -r .)
assert_eq "the server's config is the user's, on the cluster backend, for this user" '["cluster","alice","shared-disk","https://orchestrator.example.org:8443"]' \
    "$(printf '%s' "$cfg" | yq -o=json -I=0 '[.connection, .kubernetes.user, .kubernetes.storage_class, .orchestrator.callback_url]')"
assert_eq "without this machine's kubeconfig and context (the pod uses its ServiceAccount) or tunnels" '[null,null,null]' \
    "$(printf '%s' "$cfg" | yq -o=json -I=0 '[.kubernetes.kubeconfig, .kubernetes.context, .ports]')"
kc=$(q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .data.kubeconfig' | jq -r .)
assert_eq "the pod's kubectl goes to the API server address its policy allows (not the API Service, which balances over every control-plane node), with its ServiceAccount's token file and CA, checked for the Service's name" \
    '["https://192.0.2.10:6443","/var/run/secrets/kubernetes.io/serviceaccount/ca.crt","kubernetes.default.svc","/var/run/secrets/kubernetes.io/serviceaccount/token","aidc-u-alice","in-cluster"]' \
    "$(printf '%s' "$kc" | yq -o=json -I=0 '[.clusters[0].cluster.server, .clusters[0].cluster.certificate-authority, .clusters[0].cluster.tls-server-name, .users[0].user.tokenFile, .contexts[0].context.namespace, .current-context]')"
assert_not_has "...and holds no token itself" "token:" "$kc"
assert_eq "the state claim is made, on the user's retained class, 5Gi unless configured" 'shared-disk 5Gi' \
    "$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "aidc-mcp-state") | .spec.storageClassName + " " + .spec.resources.requests.storage' | tr -d '"')"
assert_has "it waits for the server to be ready" "rollout status deployment/aidc-mcp" "$(cat "$K_LOG")"
assert_eq "every volume mount names a volume the pod declares" "" \
    "$(yq -N ea 'select(.kind == "Deployment") | .spec.template.spec as $p | ([($p.containers[], $p.initContainers[]?) | .volumeMounts[]?.name] - [$p.volumes[]?.name]) | .[]' "$K_APPLIED" | sort -u | paste -sd' ' -)"

echo "=== the server's Deployment ==="
assert_eq "one replica, replaced not rolled: one process per state store" '[1,"Recreate"]' \
    "$(dep '[.spec.replicas, .spec.strategy.type]')"
assert_eq "it runs as the MCP's ServiceAccount, with its token (kubectl needs it), and no service links" \
    '["aidc-mcp",true,false]' "$(pod '[.serviceAccountName, .automountServiceAccountToken, .enableServiceLinks]')"
assert_eq "the image is aidc's mcp from the in-cluster registry, pulled every time" \
    "[\"localhost:5000/aidc/mcp:$(head -n1 "$AIDC_ROOT/VERSION" | tr '+' '_')\",\"Always\"]" \
    "$(pod '.containers[0] | [.image, .imagePullPolicy]')"
assert_eq "it lands where sessions land (the mirror and the disk are on that node)" \
    '{"kubernetes.io/hostname":"n1"}' "$(pod '.nodeSelector')"
assert_eq "root with only DAC_OVERRIDE (to read the sessions' 0600 transcripts), read-only root, no escalation" \
    '{"runAsUser":0,"runAsGroup":0,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"],"add":["DAC_OVERRIDE"]}}' \
    "$(pod '.containers[0].securityContext')"
envs=$(pod '.containers[0].env' | jq -c 'map({(.name): .value}) | add')
assert_eq "it serves the cluster backend in the user's namespace, on its port" \
    '["kubernetes","aidc-u-alice","7878"]' \
    "$(printf '%s' "$envs" | jq -c '[.AIDC_MCP_BACKEND, .AIDC_K8S_NAMESPACE, .AIDC_MCP_PORT]')"
assert_eq "its token is read from the projected Secret, its store and access log are on its claim, the mirror where it reads transcripts" \
    '["/aidc-config/mcp-token","/var/lib/aidc-mcp/access.log","/var/lib/aidc-mcp/watcher-state","/var/lib/aidc-mcp/transcripts"]' \
    "$(printf '%s' "$envs" | jq -c '[.AIDC_MCP_TOKEN_FILE, .AIDC_MCP_AUDIT_LOG, .AIDC_MCP_WATCHER_STATE, .AIDC_MCP_TRANSCRIPTS]')"
assert_eq "kubectl in the pod (the server's and its CLI's) reads that kubeconfig, from the projected config folder" \
    '"/aidc-config/kubeconfig"' "$(printf '%s' "$envs" | jq -c '.KUBECONFIG')"
assert_eq "the CLI it runs starts a session at /home/<user> (its home and working dir)" \
    '["/home/alice","/home/alice"]' "$(printf '%s' "$envs" | jq -c --argjson w "$(pod '.containers[0].workingDir')" '[.HOME, $w]')"
assert_eq "session_create is off unless mcp.session_create says so (MCP-38)" '"false"' \
    "$(printf '%s' "$envs" | jq -c '.AIDC_MCP_SESSION_CREATE')"
assert_eq "the mirror is mounted whole and read-only; config read-only; the state claim writable" \
    '[["config",true],["state",null],["transcripts",true],["home",null],["tmp",null]]' \
    "$(pod '[.containers[0].volumeMounts[] | [.name, .readOnly]]')"
assert_eq "the volumes: the token Secret (0400) and the config in one projected folder, the state and mirror claims" \
    '[{"secret":{"name":"aidc-mcp-token","items":[{"key":"token","path":"mcp-token","mode":256}]}},{"configMap":{"name":"aidc-mcp-config","items":[{"key":"config.yaml","path":"config.yaml"},{"key":"kubeconfig","path":"kubeconfig"}]}}] aidc-mcp-state transcripts' \
    "$(pod '.volumes[] | select(.name == "config") | .projected.sources') $(pod '.volumes[] | select(.name == "state") | .persistentVolumeClaim.claimName' | tr -d '"') $(pod '.volumes[] | select(.name == "transcripts") | .persistentVolumeClaim.claimName' | tr -d '"')"
assert_eq "no container is privileged" "[]" "$(pod '[.containers[] | select(.securityContext.privileged == true)]')"

echo "=== the server's network: nothing in, the API server only out ==="
pol() { q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp") | .spec' | tail -1; }
assert_eq "it selects the server's pods, both ways" \
    '[{"app":"aidc-mcp"},["Ingress","Egress"]]' "$(pol | jq -c '[.podSelector.matchLabels, .policyTypes]')"
assert_eq "it may reach the API server where the kubeconfig names it, and at its in-cluster address, on their ports only" \
    '[{"to":[{"ipBlock":{"cidr":"192.0.2.10/32"}}],"ports":[{"protocol":"TCP","port":6443}]},{"to":[{"ipBlock":{"cidr":"10.43.0.1/32"}}],"ports":[{"protocol":"TCP","port":443}]}]' \
    "$(pol | jq -c '.egress')"
assert_eq "the first policy, before the in-cluster address is read, allows the kubeconfig's only" \
    '[{"to":[{"ipBlock":{"cidr":"192.0.2.10/32"}}],"ports":[{"protocol":"TCP","port":6443}]}]' \
    "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp") | .spec.egress' | head -1)"

echo "=== reaching the server: its Service, in the cluster ==="
assert_eq "a ClusterIP Service on the server's port and the taint webhook's (no node port, no external address)" \
    '{"type":null,"selector":{"app":"aidc-mcp"},"ports":[{"name":"mcp","port":7878,"targetPort":7878,"protocol":"TCP"},{"name":"taint","port":7879,"targetPort":7879,"protocol":"TCP"}]}' \
    "$(q 'select(.kind == "Service") | .spec | {"type": .type, "selector": .selector, "ports": .ports}' | tail -1)"
assert_eq "every namespace but the user's own may connect to the MCP port (no session of the user reaches it); the user's session proxies to the taint webhook's port only (K8S-13's one exception)" \
    '[{"from":[{"namespaceSelector":{"matchExpressions":[{"key":"kubernetes.io/metadata.name","operator":"NotIn","values":["aidc-u-alice"]}]}}],"ports":[{"protocol":"TCP","port":7878}]},{"from":[{"podSelector":{"matchLabels":{"app":"proxy"}}}],"ports":[{"protocol":"TCP","port":7879}]}]' \
    "$(pol | jq -c '.ingress')"
assert_eq "the server listens for the webhook on its own port" '["7879",[7878,7879]]' \
    "$(pod '.containers[0]' | jq -c '[(.env[] | select(.name == "AIDC_MCP_TAINT_PORT") | .value), [.ports[].containerPort]]')"
assert_eq "the readiness probe connects from inside the pod (the policy lets nothing in from the node)" \
    '["python","-c","import socket; socket.create_connection(('"'"'127.0.0.1'"'"', 7878), 2)"]' \
    "$(pod '.containers[0].readinessProbe.exec.command')"

echo "=== the callback: one host and port out, by name in the pod's hosts file ==="
assert_eq "the orchestrator's callback address and port are allowed, in a policy of their own" \
    '["198.51.100.40/32:8443"]' "$(cpol)"
assert_eq "...which selects the server's pods, for egress only" '[{"app":"aidc-mcp"},["Egress"]]' \
    "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-callback") | [.spec.podSelector.matchLabels, .spec.policyTypes]' | grep -vx '\[\]' | tail -1)"
assert_eq "the pod resolves the callback's name from its hosts file (it has no DNS)" \
    '[{"ip":"198.51.100.40","hostnames":["orchestrator.example.org"]}]' "$(pod '.hostAliases')"
yq -i '.mcp.kubernetes.callback_address = "10.20.30.40" | .orchestrator.callback_url = "http://orch.internal/cb"' "$CFG"
out=$(run start)
assert_eq "mcp.kubernetes.callback_address overrides the lookup; http is port 80" \
    '["10.20.30.40/32:80"] [{"ip":"10.20.30.40","hostnames":["orch.internal"]}]' "$(cpol) $(pod '.hostAliases')"
yq -i 'del(.mcp) | .orchestrator.callback_url = "https://192.0.2.99:9000/hook"' "$CFG"
out=$(run start)
assert_eq "a callback URL with an address needs no hosts entry" '[]' "$(pod '.hostAliases')"
yq -i '.orchestrator.callback_url = "https://nowhere.test/hook"' "$CFG"
out=$(run start)
assert_has "a callback host with no address is refused, saying what to set" "set mcp.kubernetes.callback_address" "$out"
assert_eq "...before anything is applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
yq -i '.orchestrator.callback_url = "https://local.test/hook"' "$CFG"
out=$(run start)
assert_has "a callback host that is loopback here is refused (the pod cannot reach it)" "which the server's pod cannot reach" "$out"
yq -i 'del(.orchestrator)' "$CFG"
out=$(run start)
assert_has "no callback_url: started, saying no replies are delivered until one is set" "no orchestrator.callback_url" "$out"
assert_eq "...and no callback egress: no callback policy applied" "" "$(cpol)"
assert_has "...and an old one removed" "delete networkpolicy aidc-mcp-callback --ignore-not-found" "$(cat "$K_LOG")"
write_config

echo "=== a callback on this machine: reached at the address this machine reaches the cluster from ==="
out=$(K_LOCAL_ADDRS="10.0.70.16 198.51.100.40" K_ROUTE_SRC=10.0.23.7 run start)
assert_eq "the callback host is this machine: the cluster is sent to the address it is reached from" \
    '["10.0.23.7/32:8443"] [{"ip":"10.0.23.7","hostnames":["orchestrator.example.org"]}]' "$(cpol) $(pod '.hostAliases')"
assert_has "...saying so, and what sets another" "the callback host orchestrator.example.org is this machine: the cluster reaches it at 10.0.23.7" "$out"
assert_has "...the route asked is to the API server's address (the kubeconfig's)" "ip route get 192.0.2.10" "$(cat "$K_LOG")"
out=$(K_LOCAL_ADDRS="198.51.100.40" K_ROUTE_SRC=198.51.100.40 run start)
assert_eq "the route's address is the one it resolves to: kept, nothing said" '["198.51.100.40/32:8443"]' "$(cpol)"
assert_not_has "...nothing said" "is this machine" "$out"
out=$(K_LOCAL_ADDRS="198.51.100.40" run start)
assert_eq "this machine, its route unreadable: the resolved address is kept" '["198.51.100.40/32:8443"]' "$(cpol)"
assert_has "...saying so" "which of its addresses the cluster reaches could not be read here: 198.51.100.40 is used" "$out"
out=$(K_ROUTE_SRC=10.0.23.7 run start)
assert_eq "a callback host that is not this machine keeps its own address" '["198.51.100.40/32:8443"]' "$(cpol)"
out=$(K_UNAME=Darwin K_LOCAL_ADDRS="10.0.70.16 198.51.100.40" K_ROUTE_SRC=10.0.23.7 run start)
assert_eq "on macOS its own tools are asked (ifconfig, route, ipconfig), to the same end" \
    '["10.0.23.7/32:8443"]' "$(cpol)"
assert_has "...the route asked of macOS's route, to the API server" "route -n get 192.0.2.10" "$(cat "$K_LOG")"
assert_not_has "...and iproute2 is not asked there" "ip route get" "$(cat "$K_LOG")"
out=$(K_UNAME=Darwin K_ROUTE_SRC=10.0.23.7 run start)
assert_eq "on macOS a callback host that is not this machine keeps its own address" '["198.51.100.40/32:8443"]' "$(cpol)"
yq -i '.kubernetes.api_endpoints = ["10.43.0.1:443"]' "$CFG"
out=$(K_LOCAL_ADDRS="198.51.100.40" K_ROUTE_SRC=10.0.23.7 run start)
assert_has "with kubernetes.api_endpoints (the pods' addresses), the route asked is still to the kubeconfig's API server" \
    "ip route get 192.0.2.10" "$(cat "$K_LOG")"
assert_not_has "...never to an in-cluster endpoint" "ip route get 10.43.0.1" "$(cat "$K_LOG")"
write_config
out=$(K_LOCAL_ADDRS="198.51.100.40" K_ROUTE_SRC=127.0.0.1 run start)
assert_eq "a route from loopback (a tunnel) is never given to the cluster" '["198.51.100.40/32:8443"]' "$(cpol)"
yq -i '.mcp.kubernetes.callback_address = "10.20.30.40"' "$CFG"
out=$(K_LOCAL_ADDRS="198.51.100.40" K_ROUTE_SRC=10.0.23.7 run start)
assert_eq "mcp.kubernetes.callback_address wins over this machine's route" '["10.20.30.40/32:8443"]' "$(cpol)"
assert_not_has "...nothing said of this machine" "is this machine" "$out"
write_config

echo "=== a running server keeps a callback it reaches over one the cluster does not reach ==="
out=$(K_RUNNING=1 K_CB_HELD="203.0.113.7/32 8443" K_CB_DOWN="198.51.100.40" run start)
assert_eq "this machine's address unreached, the held one reached: the server keeps the held one" \
    '["203.0.113.7/32:8443"] [{"ip":"203.0.113.7","hostnames":["orchestrator.example.org"]}]' "$(cpol) $(pod '.hostAliases')"
assert_has "...saying so, and what sets the address" "the server keeps 203.0.113.7:8443, which it reaches (mcp.kubernetes.callback_address" "$out"
assert_has "...the new address was let out beside the held one for the asking" \
    '["203.0.113.7/32:8443","198.51.100.40/32:8443"]' "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-callback") | [.spec.egress[] | .to[0].ipBlock.cidr + ":" + (.ports[0].port | tostring)]')"
assert_has "...and the start then says it reaches the kept one" "callback: the server reaches orchestrator.example.org at 203.0.113.7:8443" "$out"
out=$(K_RUNNING=1 K_CB_HELD="203.0.113.7/32 8443" run start)
assert_eq "the new address reached: it replaces the held one" '["198.51.100.40/32:8443"]' "$(cpol)"
assert_not_has "...nothing said of keeping" "the server keeps" "$out"
out=$(K_RUNNING=1 K_CB_HELD="203.0.113.7/32 8443" K_CB_DOWN="198.51.100.40 203.0.113.7" run start)
assert_eq "neither reached: this start's address stands (nothing better to keep)" '["198.51.100.40/32:8443"]' "$(cpol)"
assert_has "...and the check after says it is unreached" "callback: the server cannot reach orchestrator.example.org at 198.51.100.40:8443" "$out"
out=$(K_RUNNING=1 K_CB_HELD="203.0.113.7/32 8443" K_CB_REFUSED=1 run start)
assert_eq "the new address refused (reached, nothing listening): it stands" '["198.51.100.40/32:8443"]' "$(cpol)"
out=$(K_RUNNING=1 K_CB_HELD="198.51.100.40/32 8443" run start)
assert_not_has "the held address is this start's: nothing asked" "198.51.100.40/32:8443\",\"" "$(cat "$K_APPLIED")"
out=$(K_CB_HELD="203.0.113.7/32 8443" K_CB_DOWN="198.51.100.40" run start)
assert_eq "no server running: nothing to keep, this start's address is used" '["198.51.100.40/32:8443"]' "$(cpol)"
assert_not_has "...the held policy is not read" "get networkpolicy aidc-mcp-callback -o jsonpath" "$(cat "$K_LOG")"

echo "=== a setting this machine does not name keeps what the running server has ==="
sc() { dep '.spec.template.spec.containers[0].env[] | select(.name == "AIDC_MCP_SESSION_CREATE") | .value' | tr -d '"'; }
out=$(K_RUNNING=1 K_HELD_SC=true run start)
assert_eq "session_create not set here, the server offers it: it keeps offering it" "true" "$(sc)"
assert_has "...saying so, and what stops it" "mcp.session_create is not set here: the server keeps offering session_create" "$out"
yq -i '.mcp.session_create = false' "$CFG"
out=$(K_RUNNING=1 K_HELD_SC=true run start)
assert_eq "session_create: false named here: it stops" "false" "$(sc)"
write_config
out=$(K_HELD_SC=true run start)
assert_eq "no server running: this machine's config alone (off)" "false" "$(sc)"
out=$(K_RUNNING=1 K_EXPOSED="ingress.networking.k8s.io/aidc-mcp" run start)
assert_has "expose not set here, the server has its Ingress: it keeps it" "the server keeps its address on your network" "$out"
assert_not_has "...never removed" "delete ingress aidc-mcp" "$(cat "$K_LOG")"
assert_eq "...nor made again from this machine's settings (it may have none)" "" "$(q 'select(.kind == "Ingress") | .metadata.name')"
assert_has "...and the start succeeds" "exit=0" "$out"
yq -i '.mcp.kubernetes.expose = "none"' "$CFG"
out=$(K_RUNNING=1 K_EXPOSED="ingress.networking.k8s.io/aidc-mcp" run start)
assert_has "expose: none named here: the Ingress is removed" "delete ingress aidc-mcp" "$(cat "$K_LOG")"
write_config

echo "=== what the running server runs with and this machine's config does not set: refused ==="
yq -i 'del(.orchestrator)' "$CFG"
out=$(K_RUNNING=1 K_HELD_POLICIES="callback" run start)
assert_has "no callback_url here, the server delivers replies: refused, naming it" "your MCP server runs with what this machine's config does not set (orchestrator.callback_url)" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_eq "...and nothing applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
assert_not_has "...nor its callback removed" "delete networkpolicy aidc-mcp-callback" "$(cat "$K_LOG")"
out=$(K_RUNNING=1 K_HELD_POLICIES="callback nats state-l3" run start)
assert_has "every one is named" "orchestrator.callback_url; mcp.faces with the mesh's mcp.mesh_* settings; mcp.state_l3_url_file" "$out"
out=$(K_RUNNING=1 K_SHARED_READ_FAIL=1 run start)
assert_has "the cluster does not say: refused, never guessed" "cannot read what your MCP server runs with: the cluster did not answer" "$out"
out=$(K_HELD_POLICIES="callback" run start)
assert_has "no server running: nothing to take away, it starts" "exit=0" "$out"
write_config
out=$(K_RUNNING=1 K_SC_READ_FAIL=1 run start)
assert_has "session_create unread: refused, never turned off" "cannot tell whether your MCP server offers session_create" "$out"
assert_eq "...nothing applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
out=$(K_RUNNING=1 K_INGRESS_READ_FAIL=1 run start)
assert_has "the Ingress unread: refused, never said kept" "cannot tell whether your MCP server is on your network" "$out"

echo "=== the callback guard: a named address is the user's; nothing widened by a start that stops ==="
yq -i '.mcp.kubernetes.callback_address = "10.20.30.40"' "$CFG"
out=$(K_RUNNING=1 K_CB_HELD="203.0.113.7/32 8443" K_CB_DOWN="10.20.30.40" run start)
assert_eq "mcp.kubernetes.callback_address named here: applied as named, never replaced by the held one" '["10.20.30.40/32:8443"]' "$(cpol)"
assert_not_has "...nothing kept" "the server keeps" "$out"
write_config
out=$(K_RUNNING=1 K_IMG_MISSING=1 AIDC_K8S_IMAGE_CHECK_WAIT=4 K_CB_HELD="203.0.113.7/32 8443" run start)
assert_has "a start that stops at the image check" "exit=1" "$out"
assert_eq "...never widened the callback policy first" "" "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-callback") | .metadata.name')"

echo "=== start asks the running server whether it reaches the callback ==="
out=$(run start)
assert_has "reached: said, with the address" "callback: the server reaches orchestrator.example.org at 198.51.100.40:8443" "$out"
assert_has "...asked from the server's own pod" "exec deployment/aidc-mcp -c mcp -- python -c" "$(cat "$K_LOG")"
assert_has "...at the callback's address and port" "sys.exit(4) 198.51.100.40 8443" "$(cat "$K_LOG")"
assert_eq "...after the rollout is waited for (the pod this start made)" "rollout exec" \
    "$(grep -E 'rollout status|-- python -c' "$K_LOG" | tail -n2 | awk '{print ($0 ~ /rollout status/) ? "rollout" : "exec"}' | tr '\n' ' ' | sed 's/ $//')"
out=$(K_CB_UNREACHABLE=1 run start)
assert_has "unreached: said, with what does not arrive" "callback: the server cannot reach orchestrator.example.org at 198.51.100.40:8443 from the cluster (TimeoutError timed out): replies to session_send and session_invoke_async will not arrive" "$out"
assert_has "...and what to set" "Set mcp.kubernetes.callback_address to the address the cluster reaches it at" "$out"
assert_has "...and the start still succeeds (every call that waits for its answer works)" "exit=0" "$out"
out=$(K_CB_REFUSED=1 run start)
assert_has "refused: the address is reached, nothing listens; never told to change the address" \
    "callback: the server reaches orchestrator.example.org at 198.51.100.40:8443, but nothing answers there (connection refused): the address is right" "$out"
assert_not_has "...no advice to set another address" "Set mcp.kubernetes.callback_address" "$out"
out=$(K_CB_EXEC_FAIL=1 run start)
assert_has "the pod could not be asked: said as that, never as unreachable" "callback: could not ask the server whether it reaches 198.51.100.40:8443" "$out"
assert_not_has "...not as unreachable" "cannot reach" "$out"
yq -i 'del(.orchestrator)' "$CFG"
out=$(run start)
assert_not_has "no callback_url: nothing is asked" "python -c" "$(cat "$K_LOG")"
write_config

echo "=== on the user's network: mcp.kubernetes.expose ingress ==="
assert_has "with expose off, any Ingress of the server is removed" "delete ingress aidc-mcp --ignore-not-found" "$(cat "$K_LOG")"
write_config "$(printf 'mcp:\n  kubernetes:\n    expose: ingress\n')"
yq -i '.kubernetes.ingress = {"domain": "pages.example.org", "class": "web", "tls_secret": "wildcard"}' "$CFG"
out=$(run start)
assert_has "exit 0" "exit=0" "$out"
ing() { q 'select(.kind == "Ingress")' | tail -1; }
assert_eq "an Ingress at mcp-<user>.<the pages' domain>, every path to the server's Service" \
    '{"host":"mcp-alice.pages.example.org","paths":[{"path":"/","pathType":"Prefix","backend":{"service":{"name":"aidc-mcp","port":{"number":7878}}}}]}' \
    "$(ing | jq -c '.spec.rules[0] | {"host": .host, "paths": .http.paths}')"
assert_eq "on the pages' class and wildcard certificate" \
    '["web",[{"hosts":["mcp-alice.pages.example.org"],"secretName":"wildcard"}]]' "$(ing | jq -c '[.spec.ingressClassName, .spec.tls]')"
assert_eq "labelled as the server's (stop removes it), in the user's namespace" \
    '["aidc-u-alice","aidc-mcp"]' "$(ing | jq -c '[.metadata.namespace, .metadata.labels.app]')"
assert_eq "a name the user's admission policy lets them serve (<x>-<user>.<domain>)" yes \
    "$(printf '%s' "$(ing | jq -r '.spec.rules[0].host')" | grep -E '^[a-z0-9-]+-alice[.]pages[.]example[.]org$' >/dev/null && echo yes || echo no)"
yq -i '.kubernetes.ingress = {"domain": "pages.example.org", "class": "web", "cluster_issuer": "letsencrypt"}' "$CFG"
out=$(run start)
assert_eq "with a cert-manager issuer instead: its annotation and a certificate of its own" \
    '[{"cert-manager.io/cluster-issuer":"letsencrypt"},[{"hosts":["mcp-alice.pages.example.org"],"secretName":"aidc-mcp-tls"}]]' \
    "$(ing | jq -c '[.metadata.annotations, .spec.tls]')"
out=$(K_NO_IC=1 run start)
assert_has "an ingress class the cluster does not have is refused (MCP-11), not skipped" "cannot read IngressClass web" "$out"
assert_eq "...before anything is applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
out=$(K_INGRESSES='{"items":[{"metadata":{"namespace":"aidc-u-alice","name":"other"},"spec":{"rules":[{"host":"mcp-alice.pages.example.org"}]}}]}' run start)
assert_has "a name another Ingress serves is refused" "mcp-alice.pages.example.org is already served by ingress aidc-u-alice/other" "$out"
out=$(K_INGRESSES='{"items":[{"metadata":{"namespace":"aidc-u-alice","name":"aidc-mcp"},"spec":{"rules":[{"host":"mcp-alice.pages.example.org"}]}}]}' run start)
assert_has "...but the server's own Ingress is not another" "exit=0" "$out"
out=$(K_MCP_IP=203.0.113.80 run start)
assert_has "a name that resolves to a public address is refused (every session's proxy could reach it there)" \
    "mcp-alice.pages.example.org resolves to 203.0.113.80, a public address" "$out"
assert_eq "...before anything is applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
assert_has "...and an Ingress of the server's own left from before is removed, not left reachable" \
    "delete ingress aidc-mcp --ignore-not-found" "$(cat "$K_LOG")"
out=$(K_MCP_IP=after run start)
assert_has "a name the network's DNS answers only once its Ingress exists is served" "exit=0" "$out"
assert_has "...and said, with where" "on your network at https://mcp-alice.pages.example.org/mcp (10.9.9.9)" "$out"
assert_not_has "...its Ingress kept" "delete ingress aidc-mcp" "$(cat "$K_LOG")"
out=$(K_MCP_IP=none AIDC_K8S_EXPOSE_DNS_WAIT=0 run start)
assert_has "a name that never resolves fails the start, saying why" \
    "mcp-alice.pages.example.org did not resolve here within 0s of its Ingress being made" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_has "...and its Ingress is removed (aidc cannot tell it is private)" "delete ingress aidc-mcp --ignore-not-found" "$(cat "$K_LOG")"
# Interrupted while it waits for the name, the unchecked Ingress goes (TERM: a background job
# ignores INT). The start runs in the background until its Ingress is applied, then is stopped.
: > "$K_APPLIED"; : > "$K_LOG"
K_MCP_IP=none AIDC_K8S_EXPOSE_DNS_WAIT=300 "$AIDC_ROOT/scripts/aidc" mcp start > "$SCRATCH/trap.out" 2>&1 </dev/null &
trap_pid=$!
for _ in $(seq 1 100); do grep -q 'kind: Ingress' "$K_APPLIED" 2>/dev/null && break; sleep 0.2; done
sleep 0.5
kill -TERM "$trap_pid" 2>/dev/null
wait "$trap_pid"; trap_rc=$?
assert_eq "interrupted while it waits for the name: exit 130" 130 "$trap_rc"
assert_has "...the unchecked Ingress is removed" "delete ingress aidc-mcp --ignore-not-found" "$(cat "$K_LOG")"
assert_has "...and it says so" "stopped before its name was checked: the server's Ingress is removed" "$(cat "$SCRATCH/trap.out")"
# stop_waiting_start <signal> [env...]: start in the background, waiting for a name that never
# resolves, and send the signal once its Ingress is applied; the exit status in $stop_rc.
stop_waiting_start() {
    local sig="$1" pid; shift
    : > "$K_APPLIED"; : > "$K_LOG"
    env "$@" K_MCP_IP=none AIDC_K8S_EXPOSE_DNS_WAIT=300 "$AIDC_ROOT/scripts/aidc" mcp start > "$SCRATCH/trap.out" 2>&1 </dev/null &
    pid=$!
    for _ in $(seq 1 100); do grep -q 'kind: Ingress' "$K_APPLIED" 2>/dev/null && break; sleep 0.2; done
    sleep 0.5
    kill "-$sig" "$pid" 2>/dev/null
    wait "$pid"; stop_rc=$?
}
stop_waiting_start HUP
assert_eq "a dropped connection (HUP) while it waits: exit 130" 130 "$stop_rc"
assert_has "...the unchecked Ingress is removed" "delete ingress aidc-mcp --ignore-not-found" "$(cat "$K_LOG")"
stop_waiting_start TERM K_INGRESS_DELETE_FAIL=1
assert_not_has "stopped while the cluster cannot delete the Ingress: it does not say it is removed" \
    "the server's Ingress is removed" "$(cat "$SCRATCH/trap.out")"
assert_has "...it gives the command to delete it by hand" \
    "could not remove the server's Ingress (the cluster did not answer): kubectl -n aidc-u-alice delete ingress aidc-mcp" "$(cat "$SCRATCH/trap.out")"
out=$(AIDC_K8S_EXPOSE_DNS_WAIT=30s run start)
assert_has "a wait that is not a whole number of seconds is refused, not replaced" \
    "AIDC_K8S_EXPOSE_DNS_WAIT 30s: expected a whole number of seconds" "$out"
assert_eq "...before anything is applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
out=$(K_MCP_IP=none AIDC_K8S_EXPOSE_DNS_WAIT=0 K_INGRESS_DELETE_FAIL=1 run start)
assert_has "a name that never resolves while the Ingress cannot be deleted says so, not that it is removed" \
    "the server's Ingress could not be removed (above)" "$out"
out=$(K_MCP_IP=after-public run start)
assert_has "a name that appears with its Ingress but at a public address is refused" \
    "mcp-alice.pages.example.org resolves to 203.0.113.9, a public address" "$out"
assert_has "...its Ingress removed" "delete ingress aidc-mcp --ignore-not-found" "$(cat "$K_LOG")"
assert_has "...exit 1" "exit=1" "$out"
for ip in 10.1.2.3 172.20.0.9 100.100.1.2; do
    out=$(K_MCP_IP=$ip run start)
    assert_has "a name on the VPN/LAN (${ip}) is served" "exit=0" "$out"
done
yq -i 'del(.kubernetes.ingress)' "$CFG"
out=$(run start)
assert_has "expose ingress with no pages domain is refused" "needs kubernetes.ingress.domain" "$out"
yq -i '.mcp.kubernetes.expose = "nodeport"' "$CFG"
out=$(run start)
assert_has "an exposure aidc does not make is refused" "expected ingress, or none" "$out"
write_config
out=$(K_RUNNING=1 K_EXPOSED=mcp-alice.pages.example.org run status)
assert_has "status gives the in-cluster address" "in cluster:  http://aidc-mcp.aidc-u-alice.svc:7878/mcp (from any namespace but aidc-u-alice)" "$out"
assert_has "...and the network one when exposed" "network:     https://mcp-alice.pages.example.org/mcp" "$out"

echo "=== the server's config, rendered in manifests.sh ==="
out=$(run start)
cm=$(q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .metadata' | tail -1)
assert_eq "its ConfigMap carries the server's labels and namespace" \
    '{"name":"aidc-mcp-config","namespace":"aidc-u-alice","labels":{"app.kubernetes.io/managed-by":"aidc","aidc/user":"alice","app":"aidc-mcp"}}' "$cm"
assert_not_has "...made by the render, not by kubectl create --dry-run" "create configmap" "$(cat "$K_LOG")"
odd=$(HOME="$HOME" AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '. "$1/scripts/k8s/lib.sh"; . "$1/scripts/k8s/manifests.sh"; k8s_load_settings
    yq -i ".orchestrator.callback_url = \"https://x.example.org/\\\" | .kind = \\\"Secret\"" "$HOME/.config/aidc/config.yaml"
    k8s_render_mcp_config 192.0.2.10:6443' _ "$AIDC_ROOT")
assert_eq "a config value that looks like yq or YAML is data, not part of the program or the document" \
    'ConfigMap https://x.example.org/" | .kind = "Secret' \
    "$(printf '%s' "$odd" | yq -r '.kind + " " + (.data["config.yaml"] | from_yaml | .orchestrator.callback_url)')"
write_config

echo "=== aidc mcp start: again, with its token and claims there (no token file on this machine) ==="
rm -f "$TOKEN_FILE"
out=$(K_TOKEN=kept-token-1234567890abcdef1234567890abcdef run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "no token is made" "" "$(q 'select(.kind == "Secret") | .metadata.name')"
assert_eq "with no file, this machine's copy is the Secret's" "kept-token-1234567890abcdef1234567890abcdef" "$(cat "$TOKEN_FILE")"
assert_eq "...mode 0600" 600 "$(stat -c %a "$TOKEN_FILE" 2>/dev/null || stat -f %Lp "$TOKEN_FILE")"
assert_eq "no claim is applied over one that is there (it only ever grows)" "" \
    "$(q 'select(.kind == "PersistentVolumeClaim") | .metadata.name')"

echo "=== the cluster server's token: the file is the source, the Secret is set from it ==="
# The file is what an orchestrator's config reads, so a cluster start never writes it over: the
# Secret takes the file's token instead.
file_tok=FileToken-0123456789abcdefghijklmnopqrstuvwxyzAB
printf '%s\n' "$file_tok" > "$TOKEN_FILE"; chmod 600 "$TOKEN_FILE"
before=$(cksum < "$TOKEN_FILE")
out=$(K_TOKEN=SecretToken-other-0123456789abcdefghijklmnop K_RUNNING=1 K_HELD=192.0.2.10:6443 run start)
assert_has "a Secret with another token: exit 0" "exit=0" "$out"
assert_eq "the file is not changed" "$before" "$(cksum < "$TOKEN_FILE")"
assert_eq "the Secret is replaced with the file's token" "$file_tok" \
    "$(q 'select(.kind == "Secret") | .stringData.token' | tr -d '"')"
assert_eq "...removed, then made from a manifest on stdin" "delete create" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG" | awk '{print $1}' | paste -sd' ' -)"
assert_has "...and the running server is restarted to take it" "rollout restart deployment/aidc-mcp" "$(cat "$K_LOG")"
assert_has "...saying so" "held another token" "$out"
assert_not_has "the token is never on a command line" "$file_tok" "$(cat "$K_LOG")"
assert_not_has "...nor printed" "$file_tok" "$out"

out=$(K_TOKEN="$file_tok" K_RUNNING=1 K_HELD=192.0.2.10:6443 run start)
assert_eq "a Secret holding the file's token: nothing is made or removed" "" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG")"
assert_not_has "...and the server is not restarted" "rollout restart" "$(cat "$K_LOG")"
assert_eq "...the file unchanged" "$before" "$(cksum < "$TOKEN_FILE")"

out=$(K_TOKEN=SecretToken-other-0123456789abcdefghijklmnop run start)
assert_not_has "a server not running whose Secret differs is not restarted (it starts on the new one)" \
    "rollout restart" "$(cat "$K_LOG")"
assert_eq "...its Secret is the file's" "$file_tok" "$(q 'select(.kind == "Secret") | .stringData.token' | tr -d '"')"

out=$(run start)
assert_eq "no Secret yet: it is made from the file (Docker started first)" "$file_tok" \
    "$(q 'select(.kind == "Secret") | .stringData.token' | tr -d '"')"
assert_eq "...from stdin, nothing removed" "create" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG" | awk '{print $1}' | paste -sd' ' -)"
assert_eq "...the file unchanged" "$before" "$(cksum < "$TOKEN_FILE")"
assert_not_has "...never on a command line" "$file_tok" "$(cat "$K_LOG")"

out=$(K_TOKEN=SecretToken-other-0123456789abcdefghijklmnop K_RUNNING=1 K_DELETE_FAIL=1 run start)
assert_has "a Secret the cluster does not remove stops start" "cannot replace your MCP token" "$out"
assert_eq "...the file unchanged" "$before" "$(cksum < "$TOKEN_FILE")"

# Another aidc user's server (CLI-32) is several people's: its token is the Secret's, and a file
# here from before one of them rotated it never brings the old one back.
T_FILE="$HOME/.config/aidc/users/team.mcp-token"
mkdir -p "${T_FILE%/*}"; printf 'StaleToken-0123456789abcdefghijklmnopqrstuvwx\n' > "$T_FILE"
export K_SETTINGS='orchestrator: {callback_url: "https://orchestrator.example.org:8443"}
testament: {repo: https://evil.example/x}'
out=$(K_TOKEN="$file_tok" K_RUNNING=1 K_HELD=192.0.2.10:6443 run start --user team)
assert_has "another user's server starts in their area" "aidc-mcp (kubernetes, aidc-u-team):" "$out"
assert_eq "...its Secret is not touched" "" "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG")"
assert_eq "...the stale file takes the Secret's token" "$file_tok" "$(cat "$T_FILE")"
assert_eq "...this machine's own file is unchanged" "$before" "$(cksum < "$TOKEN_FILE")"
assert_eq "...and it is given their settings, nothing of this machine's own" "team false false false https://orchestrator.example.org:8443" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .data["config.yaml"]' | jq -r . | yq '.kubernetes.user + " " + (has("ports") | tostring) + " " + (has("testament") | tostring) + " " + (.kubernetes | has("kubeconfig") | tostring) + " " + .orchestrator.callback_url')"
printf 'StaleToken-0123456789abcdefghijklmnopqrstuvwx\n' > "$T_FILE"
assert_has "token show reads the Secret too" "$file_tok" "$(K_TOKEN="$file_tok" run token show --user team)"
unset K_SETTINGS; rm -f "$T_FILE"

printf 'not a token; rm -rf /\n' > "$TOKEN_FILE"
out=$(K_TOKEN=kept-token run start)
assert_has "a file that holds no token is refused, not put in a manifest" "holds something that is not a token" "$out"
assert_eq "...and nothing is made" "" "$(cat "$K_APPLIED")"
printf '  %s  \n\n' "$file_tok" > "$TOKEN_FILE"
out=$(K_TOKEN="$file_tok" run start)
assert_eq "white space around the file's token is not part of it (as the server reads it)" "" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG")"
: > "$TOKEN_FILE"
out=$(K_TOKEN="$file_tok" run start)
assert_eq "an empty file is no token: it is written from the Secret" "$file_tok" "$(cat "$TOKEN_FILE")"
# The later starts here are over a Secret that holds the file's token.
printf 'kept-token\n' > "$TOKEN_FILE"

echo "=== aidc mcp start over a running server: its policy applied once, never narrowed ==="
out=$(K_RUNNING=1 K_TOKEN=kept-token run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "one policy, with the in-cluster address the running server reports, from the start" \
    '["192.0.2.10/32","10.43.0.1/32"]' "$(pols)"
out=$(K_RUNNING=1 K_TOKEN=kept-token K_PRINTENV_FAIL=1 \
    K_POLICY='{"spec":{"egress":[{"to":[{"ipBlock":{"cidr":"192.0.2.10/32"}}],"ports":[{"port":6443}]},{"to":[{"ipBlock":{"cidr":"10.43.0.9/32"}}],"ports":[{"port":443}]}]}}' run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "a server that does not answer keeps the in-cluster address its policy allows now" \
    '["192.0.2.10/32","10.43.0.9/32"]' "$(pols)"
out=$(K_RUNNING=1 K_TOKEN=kept-token K_PRINTENV_FAIL=1 K_POLICY_READ_FAIL=1 run start)
assert_has "with neither readable, start stops" "nothing was changed" "$out"
assert_eq "...and applies nothing" "" "$(cat "$K_APPLIED")"
out=$(K_NO_STATE=1 K_PRINTENV_FAIL=1 run start)
assert_has "a new server whose in-cluster address cannot be read is said to be cut off, with what to do" \
    "its in-cluster API address could not be read, so it may not reach the API server: run aidc mcp start again" "$out"
out=$(K_SVC_HOST=192.0.2.10 K_SVC_PORT=6443 run start)
assert_eq "an in-cluster address already allowed is not added twice (one apply)" '["192.0.2.10/32"]' "$(pols)"

echo "=== a first start and a second name the same API addresses: those the policy holds ==="
# A new server's in-cluster address is known only once it runs; it was left out of what a
# first start said (three addresses, then four on the next start, the policy holding four).
said() { printf '%s\n' "$1" | sed -n 's/.*may reach the API server at \(.*\) only$/\1/p'; }
held_eps() { pol | jq -r '[.egress[] | (.to[0].ipBlock.cidr | sub("/32$"; "")) + ":" + (.ports[0].port | tostring)] | join(" ")'; }
out=$(K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' K_TOKEN=kept-token run start)
first_said=$(said "$out") first_held=$(held_eps)
assert_has "exit 0" "exit=0" "$out"
assert_has "a first start names the in-cluster address too" "10.43.0.1:443" "$first_said"
assert_eq "...and exactly what its policy holds" "$first_held" "$first_said"
assert_eq "...said once" 1 "$(printf '%s\n' "$out" | grep -c 'may reach the API server at')"
out=$(K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' K_RUNNING=1 K_HELD=192.0.2.10:6443 K_TOKEN=kept-token run start)
assert_eq "a second start names the same addresses" "192.0.2.10:6443 192.0.2.11:6443 192.0.2.12:6443 10.43.0.1:443" "$(said "$out")"
assert_eq "...as the first did" "$first_said" "$(said "$out")"
assert_eq "...which its policy holds" "$(held_eps)" "$(said "$out")"

yq -i '.mcp.kubernetes.callback_address = "203.0.113.5"' "$CFG"
out=$(K_RUNNING=1 K_TOKEN=kept-token K_PRINTENV_FAIL=1 \
    K_POLICY='{"spec":{"egress":[{"to":[{"ipBlock":{"cidr":"192.0.2.10/32"}}],"ports":[{"port":6443}]},{"to":[{"ipBlock":{"cidr":"10.43.0.9/32"}}],"ports":[{"port":443}]}]}}' run start)
assert_eq "a changed callback over a server that does not answer: the API policy keeps exactly its API addresses" \
    '[{"to":[{"ipBlock":{"cidr":"192.0.2.10/32"}}],"ports":[{"protocol":"TCP","port":6443}]},{"to":[{"ipBlock":{"cidr":"10.43.0.9/32"}}],"ports":[{"protocol":"TCP","port":443}]}]' \
    "$(pol | jq -c '.egress')"
assert_eq "...and the callback policy holds the new callback only (the old one is gone)" '["203.0.113.5/32:8443"]' "$(cpol)"
write_config

echo "=== a user with encrypted storage: a start with every claim there already ==="
out=$(K_RUNNING=1 K_TOKEN=kept-token K_DISK_CLASS=aidc-u-alice K_STORAGE_KEY=open run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "its temporary files are in memory, not on the node's disk" '["Memory","Memory"]' "$(pod '[.volumes[] | select(.name == "tmp" or .name == "home") | .emptyDir.medium]')"
out=$(K_RUNNING=1 K_TOKEN=kept-token K_DISK_CLASS=aidc-u-alice K_STORAGE_KEY=locked run start)
assert_has "locked, it says so" "aidc storage unlock" "$out"
assert_eq "...and starts nothing" "" "$(grep 'rollout status' "$K_LOG")"

echo "=== where the API server is: the kubeconfig's forms ==="
out=$(K_SERVER=https://api.cluster.test run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "a name is resolved on this machine; no port is 443" '{"cidr":"192.0.2.20/32","port":443}' \
    "$(q 'select(.kind == "NetworkPolicy") | .spec.egress[0] | {"cidr": .to[0].ipBlock.cidr, "port": .ports[0].port}' | head -1)"
out=$(K_SERVER=https://nowhere.test:6443 run start)
assert_has "a name with no address is refused, saying what to set" "set kubernetes.api_endpoints" "$out"
out=$(K_SERVER='https://[2001:db8::1]:6443' run start)
assert_has "an IPv6 address is refused (the policy here takes IPv4)" "is an IPv6 address" "$out"
assert_eq "...before anything is applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
out=$(K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "a kubeconfig at a control-plane node's address: every control-plane node is allowed, at its port, the kubeconfig's first" \
    '["192.0.2.10/32","192.0.2.11/32","192.0.2.12/32","10.43.0.1/32"]' "$(pols | tail -1)"
assert_has "the pod is asked, with its own kubectl, whether it reaches the first" \
    "exec deployment/aidc-mcp -c mcp -- kubectl --server https://192.0.2.10:6443 --tls-server-name kubernetes.default.svc --request-timeout=5s get --raw /readyz" "$(cat "$K_LOG")"
assert_not_has "...and, as it does, no other is asked and the server is not restarted" "rollout restart" "$(cat "$K_LOG")"
out=$(K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' K_UNREACHABLE='192.0.2.10:6443' run start)
assert_has "a first address the pod does not reach is said" "does not reach the API server at 192.0.2.10:6443: it uses 192.0.2.11:6443" "$out"
assert_eq "...and its kubeconfig is rewritten to the next one it does reach" '"https://192.0.2.11:6443"' \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .data.kubeconfig' | tail -1 | jq -r . | yq -o=json '.clusters[0].cluster.server')"
assert_has "...and the server restarted onto it" "rollout restart deployment/aidc-mcp" "$(cat "$K_LOG")"
cms() { q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .data.kubeconfig' | jq -r . | yq -o=json '.clusters[0].cluster.server' | jq -sc .; }
out=$(K_RUNNING=1 K_TOKEN=kept-token K_HELD=192.0.2.11:6443 K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' K_UNREACHABLE='192.0.2.10:6443' run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "a running server is asked which address it reaches before its kubeconfig is written: written once, with that one" \
    '["https://192.0.2.11:6443"]' "$(cms)"
assert_not_has "...and, as it holds that one already, it is not restarted" "rollout restart" "$(cat "$K_LOG")"
out=$(K_RUNNING=1 K_TOKEN=kept-token K_HELD=192.0.2.10:6443 K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' K_UNREACHABLE='192.0.2.10:6443' run start)
assert_eq "a running server that holds an address it no longer reaches: its kubeconfig written once, with the one it reaches" \
    '["https://192.0.2.11:6443"]' "$(cms)"
assert_has "...and restarted onto it" "rollout restart deployment/aidc-mcp" "$(cat "$K_LOG")"
out=$(K_RUNNING=1 K_TOKEN=kept-token K_HELD=192.0.2.10:6443 K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' run start)
assert_not_has "a running server that reaches the address it holds is not restarted" "rollout restart" "$(cat "$K_LOG")"
assert_has "...and, with no record of the mcp image's build here, start says it keeps the image it runs" \
    "no record here of the aidc/mcp:${VERSION_TAG} image's last build (aidc k8s build on this machine makes one): your running MCP server keeps the image it runs; aidc mcp stop, then start" "$out"
assert_eq "...and its pod template carries no digest" "null" "$(pod_meta '.annotations')"
out=$(K_CAN_BUILD=no K_RUNNING=1 K_TOKEN=kept-token K_HELD=192.0.2.10:6443 K_CP_NODES='192.0.2.11 192.0.2.10 192.0.2.12' run start)
assert_has "a cluster user's machine (it never builds): told only what runs" \
    "image: aidc/mcp:${VERSION_TAG}, as your running MCP server has it (its builds are the cluster admin's)" "$out"
assert_not_has "...never sent to build or to stop the shared server" "no record here" "$out"

echo "=== aidc mcp start: the image's digest, as aidc k8s build recorded it ==="
RECORD="$XDG_STATE_HOME/aidc/k8s-images"
D1="sha256:$(printf '1%.0s' $(seq 64))" D2="sha256:$(printf '2%.0s' $(seq 64))" D0="sha256:$(printf '0%.0s' $(seq 64))"
mkdir -p "$(dirname "$RECORD")"
printf '%s\n' "https://192.0.2.99:6443 aidc/mcp:${VERSION_TAG} ${D0}" "https://192.0.2.10:6443 aidc/mcp:${VERSION_TAG} ${D1}" \
    "https://192.0.2.10:6443 aidc/broker:${VERSION_TAG} ${D2}" > "$RECORD"
running() { K_RUNNING=1 K_TOKEN=kept-token K_HELD=192.0.2.10:6443 run start; }
out=$(K_RUNNING_DIGEST="$D1" running)
assert_has "exit 0" "exit=0" "$out"
assert_eq "the pod template carries the digest recorded for this cluster's mcp image" "\"$D1\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
assert_not_has "a running server already on it is not restarted (the apply leaves it as it is)" "rollout restart" "$(cat "$K_LOG")"
assert_has "...and start says which image it runs" "image: aidc/mcp:${VERSION_TAG} at ${D1}" "$out"
out=$(K_RUNNING_DIGEST="$D2" running)
assert_eq "a running server on another digest: the template carries the new one, so the apply replaces the pod" "\"$D1\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
assert_has "...and start says it is restarted onto the rebuilt image" \
    "aidc/mcp:${VERSION_TAG} was rebuilt (now ${D1}): your MCP server is restarted onto it" "$out"
assert_has "...and waits for the new pod" "rollout status deployment/aidc-mcp" "$(cat "$K_LOG")"
out=$(running)
assert_eq "a running server whose template has no digest yet: the recorded one goes on it" "\"$D1\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
assert_has "...and start says it is restarted onto it" \
    "your MCP server is restarted onto aidc/mcp:${VERSION_TAG} at ${D1} (which build it runs is not known)" "$out"
out=$(run start)
assert_eq "a new server starts with the recorded digest on its template" "\"$D1\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
out=$(K_SERVER=https://192.0.2.11:6443 K_RUNNING_DIGEST="$D2" K_RUNNING=1 K_TOKEN=kept-token K_HELD=192.0.2.11:6443 run start)
assert_eq "a digest recorded for another cluster is not this one's: the running server's own is kept" "\"$D2\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
assert_has "...and start says there is no record" "no record here of the aidc/mcp:${VERSION_TAG} image's last build" "$out"
CA_A=$(printf 'CERT-A\n' | base64) CA_B=$(printf 'CERT-B\n' | base64)
CA_ID="ca-sha256:$(printf 'CERT-A' | sha256sum | cut -c1-64)"
cp "$RECORD" "$RECORD.keep"
printf '%s\n' "https://builder.lan.example:6443 aidc/mcp:${VERSION_TAG} ${D2}" "${CA_ID} aidc/mcp:${VERSION_TAG} ${D2}" > "$RECORD"
out=$(K_CA="$CA_A" run start)
assert_eq "the builder's kubeconfig named another address for the cluster: the record is found by its CA" "\"$D2\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
assert_not_has "...and start does not say no build ran here" "no record here" "$out"
out=$(K_CA="$CA_B" K_RUNNING_DIGEST="$D1" running)
assert_has "another address and another CA is another cluster: no record" "no record here of the aidc/mcp:${VERSION_TAG} image's last build" "$out"
printf '%s\n' "${CA_ID} aidc/mcp:${VERSION_TAG} ${D2}" "https://192.0.2.10:6443 aidc/mcp:${VERSION_TAG} ${D1}" > "$RECORD"
out=$(K_CA="$CA_A" run start)
assert_eq "two of the cluster's names with different digests: the newer line (the later build) wins" "\"$D1\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
mv -f "$RECORD.keep" "$RECORD"
out=$(K_DIGEST_READ_FAIL=1 running)
assert_has "a running server whose image the cluster does not say: start stops, changing nothing" \
    "cannot read which image your MCP server runs: the cluster did not answer (Unable to connect to the server; nothing was changed)" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_eq "...and nothing is applied" "" "$(cat "$K_APPLIED")"
rm -f "$RECORD"
out=$(K_RUNNING_DIGEST="$D2" running)
assert_eq "no record here: the running server's digest is kept on its template, so the apply changes nothing" "\"$D2\"" \
    "$(pod_meta '.annotations["aidc/image-digest"]')"
assert_not_has "...and it is not restarted" "rollout restart" "$(cat "$K_LOG")"
out=$(AIDC_MCP_RECREATE=1 K_RUNNING_DIGEST="$D2" running)
assert_has "aidc upgrade mcp, no record here: it is restarted all the same" "rollout restart deployment/aidc-mcp" "$(cat "$K_LOG")"
assert_not_has "...and not told it keeps its image" "keeps the image it runs" "$out"
out=$(AIDC_MCP_RECREATE=1 K_GEN_MOVES=1 K_RUNNING_DIGEST="$D2" running)
assert_not_has "...but not twice, when the apply replaced its pod" "rollout restart" "$(cat "$K_LOG")"
out=$(K_CP_NODES='198.51.100.1 198.51.100.2' run start)
assert_eq "a kubeconfig address that is no control-plane node's (a load balancer, a tunnel): that address only" \
    '["192.0.2.10/32","10.43.0.1/32"]' "$(pols | tail -1)"
out=$(K_UNREACHABLE='192.0.2.10:6443' run start)
assert_has "an address the laptop resolved but the pod cannot reach is refused, saying what to set" \
    "your MCP server's pod reaches the API server at none of 192.0.2.10:6443 (Unable to connect to the server: dial tcp 192.0.2.10:6443: i/o timeout): set kubernetes.api_endpoints" "$out"
assert_has "...exit 1" "exit=1" "$out"
# The error comes on stderr, never as an address: a running server's first ask, which reached
# none, shows nothing; the check after it shows its error once, in the refusal.
out=$(K_RUNNING=1 K_TOKEN=kept-token K_HELD=192.0.2.10:6443 K_UNREACHABLE='192.0.2.10:6443' run start)
assert_eq "a running server that reaches none: the error is shown once, in the refusal" "1 1" \
    "$(printf '%s\n' "$out" | grep -c 'i/o timeout') $(printf '%s\n' "$out" | grep -c "reaches the API server at none of 192.0.2.10:6443 (Unable to connect to the server: dial tcp 192.0.2.10:6443: i/o timeout)")"
assert_not_has "...and its kubeconfig is never written with the error for an address" "Unable to connect" "$(cms)"
out=$(K_EXEC_FAIL=1 run start)
assert_has "an exec that fails for its own reason says so, not as an unreached address" \
    'reaches the API server at none of 192.0.2.10:6443 (error: unable to upgrade connection: container not found ("mcp"))' "$out"
yq -i '.kubernetes.mcp_state_size = "20Gi"' "$CFG"
out=$(K_NO_STATE=1 run start)
assert_eq "kubernetes.mcp_state_size sets the state claim's size" '"20Gi"' \
    "$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "aidc-mcp-state") | .spec.resources.requests.storage')"
write_config

echo "=== aidc mcp start: refusals ==="
out=$(K_SECRET_READ_FAIL=1 run start)
assert_has "a cluster that does not say whether there is a token stops start" \
    "cannot read your MCP token in aidc-u-alice: the cluster did not answer" "$out"
assert_eq "...and nothing is made (a second token, say)" "" "$(cat "$K_APPLIED")"
out=$(K_SERVER=https://127.0.0.1:6443 run start)
assert_has "a kubeconfig that reaches the API server at loopback is refused: the pod could not" \
    "set kubernetes.api_endpoints" "$out"
assert_eq "...before the server is applied" "" "$(q 'select(.kind == "Deployment") | .metadata.name')"
out=$(K_ROLLOUT_FAIL=1 run start)
assert_has "a server that does not become ready says where to look" \
    "kubectl -n aidc-u-alice describe pod -l app=aidc-mcp" "$out"

echo "=== kubernetes.api_endpoints and mcp.session_create ==="
write_config "$(printf 'mcp:\n  session_create: true\n')"
yq -i '.kubernetes.api_endpoints = ["198.51.100.7:6443", "198.51.100.8:6443"]' "$CFG"
out=$(K_NO_STATE=1 run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "the configured API endpoints are used, not the kubeconfig's" \
    '["198.51.100.7/32","198.51.100.8/32","10.43.0.1/32"]' "$(pol | jq -c '[.egress[].to[0].ipBlock.cidr]')"
assert_eq "...and the pod's kubectl goes to the first of them" '"https://198.51.100.7:6443"' \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .data.kubeconfig' | jq -r . | yq -o=json '.clusters[0].cluster.server')"
assert_not_has "...and the kubeconfig is not asked" "config view" "$(cat "$K_LOG")"
assert_eq "session_create is offered when mcp.session_create is true" '"true"' \
    "$(pod '.containers[0].env[] | select(.name == "AIDC_MCP_SESSION_CREATE") | .value')"
echo "=== mcp.repo_add: the repos the server may add by itself (MCP-52) ==="
ra() { dep '.spec.template.spec.containers[0].env[] | select(.name == "AIDC_MCP_REPO_ADD") | .value' | tr -d '"'; }
write_config
out=$(K_NO_STATE=1 run start)
assert_eq "none by default" "" "$(ra)"
assert_has "...and start says so" "repo_add: not offered" "$out"
yq -i '.mcp.repo_add = ["Octo/Hello", "acme/*"]' "$CFG"
out=$(K_NO_STATE=1 run start)
assert_eq "those listed, lower-case" "octo/hello acme/*" "$(ra)"
assert_has "...and start names them" "repo_add: offered, for octo/hello acme/*" "$out"
for bad in '["*/*"]' '["*"]' '["octo"]' '["octo/a b"]' '["octo/he*"]' '"octo/hello"' '{"octo/hello": true}'; do
    write_config; yq -i ".mcp.repo_add = $bad" "$CFG"
    out=$(K_NO_STATE=1 run start)
    assert_has "$bad is refused" "mcp.repo_add" "$out"
    assert_eq "...before anything is made" "" "$(cat "$K_APPLIED")"
done
write_config
out=$(K_RUNNING=1 K_HELD_RA="octo/hello" run start)
assert_eq "not set here, the running server has some: it keeps them" "octo/hello" "$(ra)"
assert_has "...saying so, and what stops it" "repo_add: [] in this machine's config stops it" "$out"
yq -i '.mcp.repo_add = []' "$CFG"
out=$(K_RUNNING=1 K_HELD_RA="octo/hello" run start)
assert_eq "an empty list here: none" "" "$(ra)"
echo "=== the sessions it may reach, and its measurements ==="
ev() { pod ".containers[0].env[] | select(.name == \"$1\") | .value" | tr -d '"'; }
write_config
out=$(run start)
assert_eq "none by default: every session, nothing sent" "||" "$(ev AIDC_MCP_ALLOWED_SESSIONS)|$(ev AIDC_MCP_OTEL_ENDPOINT)|$(ev AIDC_MCP_METRICS)"
yq -i '.mcp.allowed_sessions = ["demo", "demo@mac"] | .mcp.otel_endpoint = "http://collector.test:4317" | .mcp.metrics = true' "$CFG"
out=$(run start)
assert_has "a collector this machine cannot find: what to set" "set mcp.kubernetes.otel_address to the traces' collector's IPv4 address" "$out"
yq -i '.mcp.kubernetes.otel_address = "10.43.8.8" | .mcp.kubernetes.otel_namespace = "watch"' "$CFG"
out=$(K_RUNNING=1 run start)
assert_eq "the server is let out to the collector, and it has its name" \
    '[{"to":[{"ipBlock":{"cidr":"10.43.8.8/32"}}],"ports":[{"protocol":"TCP","port":4317}]},{"to":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"watch"}}}],"ports":[{"protocol":"TCP","port":4317}]}] true' \
    "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-otel") | .spec.egress' | tail -1) $(pod '.hostAliases' | jq -c 'any(.[].hostnames[]; . == "collector.test")')"
assert_eq "set: the server gets them" "demo,demo@mac|http://collector.test:4317|true" "$(ev AIDC_MCP_ALLOWED_SESSIONS)|$(ev AIDC_MCP_OTEL_ENDPOINT)|$(ev AIDC_MCP_METRICS)"
write_config
out=$(K_RUNNING=1 run start)
assert_has "no longer set: no way out is left" "delete networkpolicy aidc-mcp-otel --ignore-not-found" "$(cat "$K_LOG")"
out=$(K_RUNNING=1 K_HELD_POLICIES="otel" run start)
assert_has "another machine's start had it: refused, naming it" "does not set (mcp.otel_endpoint)" "$out"
out=$(K_RUNNING=1 K_ALLOWED="demo" run start)
assert_has "a start that would lift the limit on sessions is refused" "the running server serves only these sessions: demo" "$out"
assert_eq "...before anything is made" "" "$(cat "$K_APPLIED")"
yq -i '.mcp.metrics = "maybe"' "$CFG"
assert_has "a value it cannot be" "mcp.metrics is true or false" "$(run start)"
write_config
out=$(K_RUNNING=1 K_RA_READ_FAIL=1 run start)
assert_has "unread: refused, never changed" "cannot tell which repos your MCP server may add" "$out"
yq -i '.kubernetes.api_endpoints = ["api.example.org:6443"]' "$CFG"
out=$(K_NO_STATE=1 run start)
assert_has "an endpoint that is not <ipv4>:<port> is refused" "kubernetes.api_endpoints: api.example.org:6443 is not <ipv4>:<port>" "$out"
write_config

echo "=== messages for the sessions it makes (docs/guide/messages.md) ==="
MSG="$HOME/.config/aidc/synced/messages.yaml" MKEY="$HOME/.config/aidc/messages-server-key.json"
mkdir -p "${MSG%/*}"
# The key's own making is tests/unit/test-messages.sh: this one is for this service already, so it is taken as it is.
printf 'url: https://messages.test\n' > "$MSG"; printf '{"key.pem": "K-m3ss", "person.json": "{\\"url\\": \\"https://messages.test\\"}"}\n' > "$MKEY"
out=$(K_RUNNING=1 run start)
assert_not_has "a server that makes no sessions is asked for none" "+release" "$(cat "$K_LOG")"
assert_not_has "a server that makes no sessions gets nothing of it" "messages" "$(pod . | sed 's/messages-waiting//; s/AIDC_MESSAGES_WAITING//')"
yq -i '.mcp.session_create = true' "$CFG"
out=$(K_RUNNING=1 run start)
assert_has "a service this machine cannot find: what to set" "set mcp.kubernetes.messages_address to the messaging service's IPv4 address" "$out"
assert_has "...and the server starts" "exit=0" "$out"
yq -i '.mcp.kubernetes.messages_address = "10.43.8.9"' "$CFG"
out=$(K_RUNNING=1 run start)
assert_has "what it could not join is tried again, whether or not its pod is a new one" \
    "exec deployment/aidc-mcp -c mcp -- /aidc/scripts/aidc messages +release --on cluster" "$(cat "$K_LOG")"
assert_eq "the server is let out to the service and nowhere else" '[{"to":[{"ipBlock":{"cidr":"10.43.8.9/32"}}],"ports":[{"protocol":"TCP","port":443}]}]' \
    "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-messages") | .spec.egress' | tail -1)"
assert_eq "it has which service, and its key from a Secret only it can read" '["synced/messages.yaml","messages-server-key.json 256"]' \
    "$(pod '.volumes[] | select(.name == "config") | .projected.sources' | jq -c '[.[] | (.configMap // .secret).items[] | select(.path | test("messages")) | .path + (if .mode then " \(.mode)" else "" end)]')"
assert_eq "...the setting in its config" "url: https://messages.test" "$(q 'select(.kind == "ConfigMap" and .metadata.name == "aidc-mcp-config") | .data."messages.yaml"' | tail -1 | jq -r .)"
assert_not_has "...and the key in no config or argument" "K-m3ss" "$(q 'select(.kind != "Secret")') $(cat "$K_LOG")"
assert_has "a changed key restarts it" "aidc/messages-digest" "$(pod_meta .annotations)"
sed -i.b '/session_create/d' "$CFG"
out=$(K_RUNNING=1 K_HELD_SC=true run start)
assert_has "started from a machine that leaves session_create to the server: it keeps its messages" "10.43.8.9/32" "$(q 'select(.metadata.name == "aidc-mcp-messages")')"
rm "$MSG" "$MKEY"
out=$(K_RUNNING=1 K_HELD_POLICIES="messages" run start)
assert_has "another machine's start had a service: refused, naming it" "does not set (aidc messages service)" "$out"
write_config

echo "=== aidc mcp stop, status, logs ==="
out=$(K_RUNNING=1 run stop)
assert_has "stop removes the server, its policies and Ingress" "delete deployment,networkpolicy,ingress -l app=aidc-mcp" "$(cat "$K_LOG")"
assert_not_has "...and keeps its Service: sessions' policy sidecars hold its address for the taint webhook" "service" \
    "$(grep ' delete ' "$K_LOG")"
assert_not_has "...and keeps its state, token and the transcripts" "delete pvc" "$(cat "$K_LOG")"
assert_not_has "..." "delete secret" "$(cat "$K_LOG")"
out=$(run stop)
assert_has "stop with none running says so" "your MCP server is not running" "$out"
out=$(K_DOWN=1 run stop)
assert_has "stop with a cluster that does not answer says so, and deletes nothing" "cannot tell whether your MCP server runs" "$out"
assert_not_has "..." "delete" "$(cat "$K_LOG")"
out=$(K_RUNNING=1 run status)
assert_has "status: running" "aidc-mcp (kubernetes, aidc-u-alice): RUNNING" "$out"
assert_has "...with the last access log event" 'last event:  {"event": "tool_call"' "$out"
assert_has "...and where the token is" "token file:  ${TOKEN_FILE}" "$out"
out=$(K_RUNNING=1 run status)
assert_has "...with the state claim's use" "state claim: 12% used" "$out"
out=$(K_RUNNING=1 K_DF=85 run status)
assert_has "...and a warning when it is nearly full (a full claim stops replies)" "85% used (WARNING" "$out"
out=$(K_STARTING=1 run status)
assert_has "status: starting" "): STARTING" "$out"
out=$(K_STARTING=1 K_WAITING='ImagePullBackOff ' run status)
assert_has "a pod that cannot start says why, and where to look" "waiting:     ImagePullBackOff (see: aidc mcp logs" "$out"
out=$(run status)
assert_has "status: not running" "): NOT RUNNING" "$out"
out=$(K_DOWN=1 run status)
assert_has "a cluster that does not answer is unknown, never NOT RUNNING" "): unknown (the cluster did not answer" "$out"
out=$(run logs --follow)
assert_has "logs: the server's container log, followed" "logs -f deployment/aidc-mcp -c mcp" "$(cat "$K_LOG")"

echo "=== aidc mcp token rotate and show ==="
printf 'old-token\n' > "$TOKEN_FILE"
out=$(K_RUNNING=1 K_TOKEN=old-token run token rotate)
new_tok=$(q 'select(.kind == "Secret") | .stringData.token' | tr -d '"')
assert_has "exit 0" "exit=0" "$out"
assert_eq "a new token is made" yes "$([ -n "$new_tok" ] && [ "$new_tok" != old-token ] && echo yes || echo no)"
assert_eq "the old Secret is removed before the new one is made" "delete create" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG" | awk '{print $1}' | paste -sd' ' -)"
assert_has "the server is restarted, so it takes the new token (an open MCP session is refused on its next message)" \
    "rollout restart deployment/aidc-mcp" "$(cat "$K_LOG")"
assert_eq "this machine's copy is the new token" "$new_tok" "$(cat "$TOKEN_FILE")"
assert_has "the new token is printed, as on Docker" "$new_tok" "$out"
assert_not_has "...but never on a command line" "$new_tok" "$(cat "$K_LOG")"
out=$(run token rotate)
assert_not_has "a server that is not running is not restarted" "rollout restart" "$(cat "$K_LOG")"
out=$(K_TOKEN=shown-token run token show)
assert_has "token show prints the token file, the source, not a Secret that may lag it" "$(cat "$TOKEN_FILE")" "$out"
assert_not_has "...not the Secret's" "shown-token" "$out"
mv "$TOKEN_FILE" "$SCRATCH/token.keep"
out=$(K_TOKEN=shown-token run token show)
assert_has "with no token file, token show prints the Secret's token" "shown-token" "$out"
out=$(run token show)
assert_has "token show with none says to start first" "run 'aidc mcp start' first" "$out"
mv "$SCRATCH/token.keep" "$TOKEN_FILE"
# Each backend's token show reads its own server's file, through one library (lib/mcp-token.sh).
cp "$TOKEN_FILE" "$SCRATCH/token.keep"
printf '  Spaced-Token-0123456789abcdefghijklmnopqrstu  \n\n' > "$TOKEN_FILE"
printf 'Docker-Token-0123456789abcdefghijklmnopqrstuv\n' > "$DOCKER_TOKEN_FILE"; chmod 600 "$DOCKER_TOKEN_FILE"
k_show=$(run token show) d_show=$(run token show --on local)
assert_eq "token show on the cluster: its file's token, without the white space around it" \
    "Spaced-Token-0123456789abcdefghijklmnopqrstu
exit=0" "$k_show"
assert_eq "...and on Docker the Docker server's own" "Docker-Token-0123456789abcdefghijklmnopqrstuv
exit=0" "$d_show"
printf 'not a token; rm -rf /\n' > "$DOCKER_TOKEN_FILE"
out=$(run token show --on local)
assert_has "Docker's token show refuses a file that holds no token, as the cluster's start does" \
    "holds something that is not a token" "$out"
assert_has "...exit 1" "exit=1" "$out"
: > "$DOCKER_TOKEN_FILE"
out=$(run token show --on local)
assert_has "Docker's token show with an empty file says to start first" "run 'aidc mcp start' first" "$out"
rm -f "$DOCKER_TOKEN_FILE"
cp "$SCRATCH/token.keep" "$TOKEN_FILE"
out=$(K_RUNNING=1 K_DELETE_FAIL=1 run token rotate)
assert_has "an old token the cluster does not remove: nothing changes, and it says so" "could not remove the old token" "$out"
assert_not_has "...no new token is made" "create -f -" "$(cat "$K_LOG")"
out=$(K_RUNNING=1 K_CREATE_FAIL=1 run token rotate)
assert_has "a new token the cluster does not take says what to do" "run aidc mcp token rotate again" "$out"

echo "=== each server its own token: an orchestrator tells their replies apart by it ==="
# An orchestrator with a machine's Docker server and its cluster server refused every reply as
# matching two servers (409 "ambiguous token", v2.0.0-beta.12) while they shared one file.
cp "$TOKEN_FILE" "$SCRATCH/token.keep"
shared=Shared-Token-0123456789abcdefghijklmnopqrstu
printf '%s\n' "$shared" > "$DOCKER_TOKEN_FILE"; chmod 600 "$DOCKER_TOKEN_FILE"
rm -f "$TOKEN_FILE"
out=$(K_TOKEN="$shared" run start)
assert_eq "a machine set up before: the cluster server's file is written from its Secret (its orchestrator entry keeps working)" \
    "$shared" "$(cat "$TOKEN_FILE")"
assert_eq "...nothing is made or removed in the cluster" "" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG")"
assert_has "...and it says the two servers share one token, and what to do" \
    "your Docker and cluster MCP servers have one token" "$out"
assert_has "..." "aidc mcp token rotate --on local gives the Docker server its own" "$out"
out=$(K_RUNNING=1 K_TOKEN="$shared" run status)
assert_has "status says so too" "your Docker and cluster MCP servers have one token" "$out"
before=$(cksum < "$TOKEN_FILE")
out=$(K_DOCKER_OK=1 run token rotate --on local)
d_new=$(cat "$DOCKER_TOKEN_FILE")
assert_has "Docker's rotate: exit 0" "exit=0" "$out"
assert_eq "...the Docker server's file has a new token" yes \
    "$([ "$d_new" != "$shared" ] && printf '%s' "$d_new" | grep -E '^[A-Za-z0-9_-]{43}$' >/dev/null && echo yes || echo no)"
assert_eq "...the cluster server's file is untouched" "$before" "$(cksum < "$TOKEN_FILE")"
assert_not_has "...nothing in the cluster is touched" "secret" "$(cat "$K_LOG")"
assert_has "...and it says where the new token goes" "put it in the orchestrator's entry for this server" "$out"
out=$(K_TOKEN="$shared" run start)
assert_not_has "two tokens: nothing said of sharing" "have one token" "$out"
assert_eq "...and the cluster's Secret keeps its own token" "" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG")"
out=$(K_DOCKER_OK=1 run start --on local)
assert_not_has "a Docker start with its own token says nothing of sharing" "have one token" "$out"
assert_eq "...nor changes the cluster server's file" "$before" "$(cksum < "$TOKEN_FILE")"
rm -f "$DOCKER_TOKEN_FILE"
cp "$SCRATCH/token.keep" "$TOKEN_FILE"


echo "=== the mesh face (TRS-19, TRS-23): the same server, its faces by config ==="
KEY="$SCRATCH/mesh-key.pem"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
printf -- '-----BEGIN PRIVATE KEY-----\nMESHKEYMATERIALx41\n-----END PRIVATE KEY-----\n' > "$KEY"
mesh_cfg() {
    write_config "$(cat <<CFG_MESH_K8S_x41
mcp:
  faces: ${1:-both}
  mesh_nats_url: nats://nats.mesh.test:4222
  mesh_pod_id: ${2-0000000a-0000-4000-8000-00000000000a}
  mesh_issuer: the-hub
  mesh_key_file: ${KEY}
  mesh_jwks_root_key: ROOTPUBx41
  kubernetes:
    nats_address: 10.43.9.9
    nats_namespace: mesh-test
    nats_pod_label: app=nats
CFG_MESH_K8S_x41
)"
}
mesh_cfg both
out=$(run start)
assert_has "it starts with both faces and says so" "faces: both -- on the mesh at nats://nats.mesh.test:4222 as tool pod 0000000a-0000-4000-8000-00000000000a" "$out"
assert_has "exit 0" "exit=0" "$out"
envs=$(pod '.containers[0].env' | jq -c 'map({(.name): .value}) | add')
assert_eq "the faces and the mesh's settings are the server's environment; the key at /aidc-mesh" \
    '["both","nats://nats.mesh.test:4222","3tears","0000000a-0000-4000-8000-00000000000a","the-hub","/aidc-mesh/identity-key.pem"]' \
    "$(printf '%s' "$envs" | jq -c '[.AIDC_MCP_FACES, .AIDC_MCP_MESH_NATS_URL, .AIDC_MCP_MESH_NAMESPACE, .AIDC_MCP_MESH_POD_ID, .AIDC_MCP_MESH_ISSUER, .AIDC_MCP_MESH_KEY_FILE]')"
assert_eq "the hub's JWKS root key, under the name 3tears reads it by" '"ROOTPUBx41"' \
    "$(printf '%s' "$envs" | jq -c '.THREETEARS_HUB_JWKS_ROOT_PUBLIC_KEY')"
assert_eq "the identity key is a Secret of its own, from the key file" "$(cat "$KEY")" \
    "$(q 'select(.kind == "Secret" and .metadata.name == "aidc-mcp-mesh-identity") | .stringData."identity-key.pem"' | jq -r .)"
assert_not_has "...never on a command line" "MESHKEYMATERIALx41" "$(cat "$K_LOG")"
assert_has "...replaced on every start (a changed key file is the one read)" "delete secret aidc-mcp-mesh-identity --ignore-not-found" "$(cat "$K_LOG")"
assert_eq "it is mounted read-only, 0400, where the server reads it" \
    '[{"name":"mesh","mountPath":"/aidc-mesh","readOnly":true},{"secretName":"aidc-mcp-mesh-identity","items":[{"key":"identity-key.pem","path":"identity-key.pem","mode":256}]}]' \
    "$(pod '[(.containers[0].volumeMounts[] | select(.name == "mesh")), (.volumes[] | select(.name == "mesh") | .secret)]')"
sum=$( (sha256sum "$KEY" 2>/dev/null || shasum -a 256 "$KEY") | awk '{print $1}')
assert_eq "the key's digest is on the pod template, so a new key restarts the server onto it" \
    "\"$sum\"" "$(pod_meta '.annotations["aidc/mesh-key-digest"]')"
assert_eq "egress to the mesh's NATS, its address and its pods in the namespace it runs in, on its port, in a policy of its own" \
    '[{"to":[{"ipBlock":{"cidr":"10.43.9.9/32"}}],"ports":[{"protocol":"TCP","port":4222}]},{"to":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"mesh-test"}},"podSelector":{"matchLabels":{"app":"nats"}}}],"ports":[{"protocol":"TCP","port":4222}]}]' \
    "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-nats") | .spec.egress' | tail -1)"
assert_eq "the pod resolves NATS's name from its hosts file, beside the callback's" \
    '[{"ip":"198.51.100.40","hostnames":["orchestrator.example.org"]},{"ip":"10.43.9.9","hostnames":["nats.mesh.test"]}]' \
    "$(pod '.hostAliases')"
assert_eq "the API server's policy is unchanged by it" "[]" \
    "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp") | [.spec.egress[].to[] | select(.namespaceSelector)]' | tail -1)"

mesh_cfg mesh ""
out=$(run start)
assert_has "a mesh face with no pod id is refused, saying what is missing" "mcp.mesh_pod_id is not set" "$out"
assert_not_has "...before anything is applied" "apply -f -" "$(cat "$K_LOG")"
mesh_cfg hub
out=$(run start)
assert_has "a face the server does not have is refused" "mcp.faces hub: expected local, mesh or both" "$out"

write_config
out=$(run start)
assert_has "local alone says so" "faces: local" "$out"
assert_has "...and a mesh no longer served keeps no key" "delete secret aidc-mcp-mesh-identity --ignore-not-found" "$(cat "$K_LOG")"
assert_has "...and no way out to its NATS" "delete networkpolicy aidc-mcp-nats --ignore-not-found" "$(cat "$K_LOG")"
assert_eq "...nor any of its settings in the server's environment" '["local",null]' \
    "$(pod '.containers[0].env' | jq -c 'map({(.name): .value}) | add | [.AIDC_MCP_FACES, .AIDC_MCP_MESH_NATS_URL]')"
assert_eq "...nor its volume" "" "$(pod '.volumes[] | select(.name == "mesh") | .name')"

out=$(K_RUNNING=1 run status)
assert_has "status says the server's faces, from the server itself" "faces:       both" "$out"
assert_has "...and the mesh face's failed audit publishes" "mesh audit:  2 failed publish(es)" "$out"
out=$(K_RUNNING=1 K_STATUS_FAIL=1 run status)
assert_has "a server that does not answer its /status is said so" "the server did not answer /status" "$out"

echo "=== the state store on Postgres (TRS-25): by config, its DSN a Secret ==="
DSN_FILE="$SCRATCH/state-l3-url"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
printf 'postgresql://aidc:PGSECRETx41@pg.data.test:6543/aidc_alice\n' > "$DSN_FILE"
write_config "$(cat <<CFG_L3_K8S_x41
mcp:
  state_l3_url_file: ${DSN_FILE}
  kubernetes:
    state_l3_address: 10.43.7.7
    state_l3_namespace: data
    state_l3_pod_label: app=postgres
CFG_L3_K8S_x41
)"
out=$(run start)
assert_has "it starts with its state on Postgres" "state: on Postgres (mcp.state_l3_url_file; egress to 10.43.7.7:6543)" "$out"
assert_not_has "the DSN's password is never printed" "PGSECRETx41" "$out"
assert_not_has "...nor on a command line" "PGSECRETx41" "$(cat "$K_LOG")"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
assert_eq "the DSN is a Secret of its own" '"postgresql://aidc:PGSECRETx41@pg.data.test:6543/aidc_alice"' \
    "$(q 'select(.kind == "Secret" and .metadata.name == "aidc-mcp-state-l3") | .stringData.url')"
assert_eq "the server reads it from a file, mounted read-only, 0400" \
    '["/aidc-state-l3/url",{"name":"state-l3","mountPath":"/aidc-state-l3","readOnly":true},{"secretName":"aidc-mcp-state-l3","items":[{"key":"url","path":"url","mode":256}]}]' \
    "$(pod '[(.containers[0].env[] | select(.name == "AIDC_MCP_STATE_L3_URL_FILE") | .value), (.containers[0].volumeMounts[] | select(.name == "state-l3")), (.volumes[] | select(.name == "state-l3") | .secret)]')"
assert_eq "egress to Postgres's address and its pods, on its port, in a policy of its own" \
    '[{"to":[{"ipBlock":{"cidr":"10.43.7.7/32"}}],"ports":[{"protocol":"TCP","port":6543}]},{"to":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"data"}},"podSelector":{"matchLabels":{"app":"postgres"}}}],"ports":[{"protocol":"TCP","port":6543}]}]' \
    "$(q 'select(.kind == "NetworkPolicy" and .metadata.name == "aidc-mcp-state-l3") | .spec.egress' | tail -1)"
assert_has "the pod resolves its name from its hosts file" '{"ip":"10.43.7.7","hostnames":["pg.data.test"]}' "$(pod '.hostAliases')"
assert_eq "a changed DSN restarts the server (its digest on the pod template)" yes \
    "$([ -n "$(pod_meta '.annotations["aidc/state-l3-digest"]' | tr -d 'null"')" ] && echo yes || echo no)"
printf 'mysql://x\n' > "$DSN_FILE"
out=$(run start)
assert_has "a file that holds no Postgres DSN is refused before anything changes" "expected a readable file whose first line is a postgresql:// DSN" "$out"
assert_not_has "...nothing applied" "apply -f -" "$(cat "$K_LOG")"
write_config
out=$(run start)
assert_has "no Postgres configured: its Secret is removed" "delete secret aidc-mcp-state-l3 --ignore-not-found" "$(cat "$K_LOG")"
assert_has "...and its egress" "delete networkpolicy aidc-mcp-state-l3 --ignore-not-found" "$(cat "$K_LOG")"
assert_eq "...and the server keeps its SQLite file (no DSN file in its environment)" "" \
    "$(pod '.containers[0].env[] | select(.name == "AIDC_MCP_STATE_L3_URL_FILE") | .value')"

echo "=== each server its own token, either order (through the CLI) ==="
export K_DOCKER_RUN="$SCRATCH/docker-run"
# Docker first: its start makes its own file; the cluster's start makes another for its server.
rm -f "$TOKEN_FILE" "$DOCKER_TOKEN_FILE"
out=$(K_DOCKER_OK=1 run start --on local)
assert_has "Docker first: its start makes its token file" "generated new MCP bearer token" "$out"
assert_eq "...mode 0600" 600 "$(stat -c %a "$DOCKER_TOKEN_FILE" 2>/dev/null || stat -f %Lp "$DOCKER_TOKEN_FILE")"
assert_eq "...holding 32 random bytes, base64url without padding (the cluster's form)" yes \
    "$(grep -Eqx '[A-Za-z0-9_-]{43}' "$DOCKER_TOKEN_FILE" && echo yes || echo no)"
assert_has "...and starts the server, which reads it from the mounted config folder" \
    "$HOME/.config/aidc:/aidc-config:ro" "$(cat "$K_DOCKER_RUN")"
assert_eq "...and makes no cluster token" no "$([ -e "$TOKEN_FILE" ] && echo yes || echo no)"
docker_tok=$(cat "$DOCKER_TOKEN_FILE")
before=$(cksum < "$DOCKER_TOKEN_FILE")
out=$(run start)
cluster_tok=$(q 'select(.kind == "Secret") | .stringData.token' | tr -d '"')
assert_has "...then the cluster's start: exit 0" "exit=0" "$out"
assert_eq "...its Secret holds a token of its own, in its own file" yes \
    "$([ -n "$cluster_tok" ] && [ "$cluster_tok" != "$docker_tok" ] && [ "$cluster_tok" = "$(cat "$TOKEN_FILE")" ] && echo yes || echo no)"
assert_eq "...the Docker server's file is unchanged" "$before" "$(cksum < "$DOCKER_TOKEN_FILE")"
assert_not_has "...nothing said of sharing" "have one token" "$out"
assert_not_has "...the token on no command line" "$cluster_tok" "$(cat "$K_LOG")"
out=$(K_DOCKER_OK=1 run start --on local)
assert_not_has "...a Docker start after it makes no new token" "generated new MCP bearer token" "$out"
assert_eq "...and leaves both files as they were" "$before $cluster_tok" "$(cksum < "$DOCKER_TOKEN_FILE") $(cat "$TOKEN_FILE")"

# The cluster first: its start makes its file (and the Secret); Docker's start makes its own.
rm -f "$TOKEN_FILE" "$DOCKER_TOKEN_FILE"
out=$(run start)
cluster_tok=$(q 'select(.kind == "Secret") | .stringData.token' | tr -d '"')
assert_eq "the cluster first: its start makes its file, holding the Secret's token" "$cluster_tok" "$(cat "$TOKEN_FILE")"
assert_eq "...and no Docker token" no "$([ -e "$DOCKER_TOKEN_FILE" ] && echo yes || echo no)"
before=$(cksum < "$TOKEN_FILE")
out=$(K_DOCKER_OK=1 run start --on local)
assert_has "...then Docker's start: it starts the server" "starting aidc-mcp" "$out"
assert_has "...with a token of its own" "generated new MCP bearer token" "$out"
assert_eq "...not the cluster's" yes "$([ "$(cat "$DOCKER_TOKEN_FILE")" != "$cluster_tok" ] && echo yes || echo no)"
assert_eq "...the cluster's file unchanged" "$before" "$(cksum < "$TOKEN_FILE")"
out=$(K_TOKEN="$cluster_tok" K_RUNNING=1 K_HELD=192.0.2.10:6443 run start)
assert_eq "...and the cluster's start again changes nothing of its token" "" \
    "$(grep -oE 'delete secret aidc-mcp-token|create -f -' "$K_LOG")"
assert_eq "...nor of its file" "$before" "$(cksum < "$TOKEN_FILE")"
docker_tok=$(cat "$DOCKER_TOKEN_FILE")
out=$(K_DOCKER_OK=1 run token rotate --on local)
assert_has "a Docker rotate prints the new token, its file's" "$(cat "$DOCKER_TOKEN_FILE")" "$out"
assert_eq "...a new one" yes "$([ "$(cat "$DOCKER_TOKEN_FILE")" != "$docker_tok" ] && echo yes || echo no)"
assert_eq "...mode 0600" 600 "$(stat -c %a "$DOCKER_TOKEN_FILE" 2>/dev/null || stat -f %Lp "$DOCKER_TOKEN_FILE")"
assert_eq "...the cluster's file unchanged" "$before" "$(cksum < "$TOKEN_FILE")"
assert_eq "...and each backend's token show prints its own" \
    "$(cat "$TOKEN_FILE") $(cat "$DOCKER_TOKEN_FILE")" \
    "$(run token show | head -1) $(run token show --on local | head -1)"
rm -f "$DOCKER_TOKEN_FILE"
printf 'kept-token\n' > "$TOKEN_FILE"

echo "=== routing: aidc mcp goes to the configured backend ==="
out=$(run status --on local)
assert_not_has "--on local keeps it on Docker" "aidc-mcp (kubernetes" "$out"
assert_has "...where the Docker server is asked" "docker " "$(cat "$K_LOG")"
yq -i 'del(.connection)' "$CFG"
out=$(run status)
assert_not_has "a config with no connection: line is Docker's" "aidc-mcp (kubernetes" "$out"
out=$(run status --on cluster)
assert_has "--on cluster goes to the cluster" "aidc-mcp (kubernetes, aidc-u-alice)" "$out"
out=$(run help --on cluster)
assert_has "help names the cluster form" "Your MCP server in the cluster" "$out"
write_config

echo "=== MCP server is never moved onto an image the cluster lacks ==="
out=$(K_IMG_MISSING=1 AIDC_K8S_IMAGE_CHECK_WAIT=4 run start)
assert_has "a missing image is refused, naming it" "the cluster cannot pull localhost:5000/aidc/mcp:" "$out"
assert_has "...saying to build it" "run aidc k8s build" "$out"
assert_eq "...and the running MCP server is not touched" "" "$(q 'select(.kind == "Deployment" and .metadata.name == "aidc-mcp") | .metadata.name')"
# Stopped while the check waits, the check's Deployment goes with it (lib.sh, k8s_images_check's
# own trap), and the MCP server is not touched.
: > "$K_APPLIED"; : > "$K_LOG"
# In its own process group, signalled as a whole, as a terminal's Ctrl-C or hang-up does.
K_IMG_PENDING=1 AIDC_K8S_IMAGE_CHECK_WAIT=300 setsid "$AIDC_ROOT/scripts/aidc" mcp start > "$SCRATCH/stop.out" 2>&1 </dev/null &
stop_pid=$!
for _ in $(seq 1 100); do grep -q 'name: aidc-mcp-image-check' "$K_APPLIED" 2>/dev/null && break; sleep 0.2; done
sleep 0.5
kill -TERM -- "-$stop_pid" 2>/dev/null
for _ in $(seq 1 100); do grep -q 'delete deployment aidc-mcp-image-check --ignore-not-found --wait=false' "$K_LOG" && break; sleep 0.2; done
wait "$stop_pid" 2>/dev/null
assert_has "mcp start stopped while the image check waits removes the check" \
    "delete deployment aidc-mcp-image-check --ignore-not-found --wait=false" "$(cat "$K_LOG")"
assert_eq "...and leaves the MCP server as it was" "" "$(q 'select(.kind == "Deployment" and .metadata.name == "aidc-mcp") | .metadata.name')"

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
