#!/usr/bin/env bash
# Unit tests for `aidc k8s setup` / `aidc k8s build` (scripts/k8s/manifests.sh, k8s-build.sh).
#
# The registry must listen on the node's loopback only and land where session pods land, or
# images are either exposed to the network or unpullable; the builder must run unprivileged
# and trust only aidc's own registry; a build must push every image to the configured
# registry under this version and never leave a builder pod behind.
#
# kubectl is a PATH stub that logs calls and plays the builder's `exec` commands; HOME is
# a scratch dir with the config. Needs yq; skips without it.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-images-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"

if ! command -v yq >/dev/null 2>&1; then
    echo "SKIP: yq not installed"
    exit 0
fi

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
        *) echo "  FAIL: $desc (no '$needle' in:"; printf '%s\n' "$hay" | tail -20 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
    esac
}
assert_not_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  FAIL: $desc ('$needle' present)"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

# kubectl stub. Logs every call to $K_LOG. Plays:
#   get runtimeclass -o json      a node selector {kubernetes.io/hostname: n1}
#   get deployment registry       readyReplicas ${K_REGISTRY_READY:-1} ("" = not found)
#   apply -f -                    stdin appended to $K_APPLIED
#   wait / rollout                succeed
#   exec ... -- wget ...manifests/<tag>   exit 0 when the image path is in $K_PRESENT
#   exec ... -- tar ...           drains stdin
#   exec ... -- <anything else>   succeeds
#   exec -i ...                   drains stdin, as the real kubectl does
#   exec ... -- docker image inspect <ref>  the pushed image's repo digest, <repo>@sha256:<sha256 of
#                                 the ref and $K_SALT> (nothing when K_NO_DIGEST=1)
#   auth can-i create pods        ${K_CAN_BUILD:-yes} (no: a cluster user's kubeconfig)
#   get pod -l ...app=image-check the image check's pod: every image pulled, or with K_IMG_MISSING
#                                 one that is not, or with K_IMG_SLOW one still pulling
#   config view                   the kubeconfig's server: $K_SERVER (default https://192.0.2.10:6443)
#   config view ... certificate-authority-data   its cluster CA, base64: $K_CA (default none)
cat > "$SCRATCH/bin/kubectl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$K_LOG"
case "$*" in
    *"config view"*"certificate-authority-data"*) printf '%s' "${K_CA:-}" ;;
    *"config view"*) printf '%s' "${K_SERVER-https://192.0.2.10:6443}" ;;
    *" exec "*"-- docker image inspect "*)
        [ "${K_NO_DIGEST:-}" = 1 ] && exit 0
        for ref in "$@"; do :; done
        printf '%s@sha256:%s\n' "${ref%:*}" "$(printf '%s%s' "$ref" "${K_SALT:-}" | sha256sum | cut -c1-64)" ;;
    *"auth can-i create pods -n aidc-system"*) printf '%s\n' "${K_CAN_BUILD:-yes}"; [ "${K_CAN_BUILD:-yes}" = yes ] ;;
    *"app=image-check"*)
        if [ -n "${K_IMG_SLOW:-}" ]; then
            echo '{"items":[{"metadata":{},"status":{"containerStatuses":[{"name":"dev-base","state":{"waiting":{"reason":"ContainerCreating"}}}]}}]}'
        elif [ -n "${K_IMG_MISSING:-}" ]; then
            echo '{"items":[{"metadata":{},"status":{"containerStatuses":[{"name":"squid","state":{"waiting":{"reason":"ErrImagePull","message":"not found"}}}]}}]}'
        else
            printf '{"items":[{"metadata":{},"status":{"containerStatuses":['
            sep=""; for r in forwarder squid refresher policy audit dev-base mcp broker gitctl; do
                printf '%s{"name":"%s","state":{"running":{}}}' "$sep" "$r"; sep=","; done
            printf ']}}]}\n'
        fi ;;
    *"get runtimeclass"*"-o json"*)
        echo '{"handler":"sysbox-runc","scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    *"get deployment storage"*) [ -z "${K_STORAGE:-}" ] || jq -n --arg i "$K_STORAGE" '{spec: {template: {spec: {nodeSelector: {n: "s1"},
        containers: [{image: $i, env: [{name: "AIDC_ZFS_PARENT", value: "tank/aidc"}]}]}}}}' ;;
    *"get deployment registry"*)
        [ -n "${K_REGISTRY_READY-1}" ] || { echo 'not found' >&2; exit 1; }
        printf '%s' "${K_REGISTRY_READY-1}" ;;
    *"apply -f -"*) cat >> "$K_APPLIED" ;;
    *"rollout status"*) [ "${K_ROLLOUT_FAIL:-}" = 1 ] && { echo 'timed out' >&2; exit 1; } ;;
    *" exec "*"-- docker build "*) [ "${K_BUILD_FAIL:-}" = 1 ] && { echo 'build error' >&2; exit 1; } ;;
    *" exec "*"-- docker push "*) [ "${K_PUSH_FAIL:-}" = 1 ] && { echo 'invalid content range' >&2; exit 1; } ;;
    *" exec deployment/registry "*" df -P /var/lib/registry"*)
        [ -n "${K_USED:-}" ] || exit 1
        printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 100 1 1 %s%% /var/lib/registry\n' "$K_USED" ;;
    *" exec "*"-- wget "*)
        for p in ${K_PRESENT:-}; do case "$*" in *"/v2/${p}"*) exit 0 ;; esac; done
        exit 1 ;;
    *" exec "*"-- tar "*) cat > /dev/null ;;
esac
# Like the real kubectl, `exec -i` reads all of stdin, whatever the command does with it: a
# caller looping over lines on stdin loses the rest of them to the first exec.
case "$*" in *" exec -i "*) cat > /dev/null ;; esac
exit 0
STUB
chmod +x "$SCRATCH/bin/kubectl"
# A docker that answers nothing, so no case reaches this machine's real daemon.
printf '#!/bin/sh\necho "Cannot connect to the Docker daemon" >&2\nexit 1\n' > "$SCRATCH/bin/docker"; chmod +x "$SCRATCH/bin/docker"

export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_LOG="$SCRATCH/kubectl.log" \
    K_APPLIED="$SCRATCH/applied.yaml" XDG_STATE_HOME="$SCRATCH/home/.local/state"
# docker and kubectl first on PATH are the stubs above, or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
# The image check before moving a service (lib.sh, k8s_images_check) gets no answer from the
# stand-in cluster here: it goes on at once (its own tests: test-k8s-session.sh).
export AIDC_K8S_IMAGE_CHECK_WAIT=0
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
cat > "$HOME/.config/aidc/config.yaml" <<'EOF'
kubernetes:
  context: lab
  storage_class: shared
  node_selector: {pool: dev}
  tolerations:
    - {key: role, operator: Equal, value: dev, effect: NoSchedule}
  registry: {port: 5050, size: 7Gi, storage_class: fast}
EOF
VERSION_TAG=$(head -n1 "$AIDC_ROOT/VERSION" | tr '+' '_')

echo "=== aidc k8s setup: the registry manifest ==="
: > "$K_APPLIED"; : > "$K_LOG"
"$AIDC_ROOT/scripts/aidc" k8s setup >/dev/null 2>&1
assert_eq "setup applies the namespace, the volume, the registry, its Service and its push fence" \
    "Namespace PersistentVolumeClaim Deployment Service NetworkPolicy NetworkPolicy" \
    "$(yq -N ea '.kind' "$K_APPLIED" | paste -sd' ' -)"
dep() { yq ea "select(.kind == \"Deployment\") | $1" -o=json -I=0 "$K_APPLIED"; }
assert_eq "the registry listens on the node's loopback only, on the configured port" \
    '[{"containerPort":5000,"hostPort":5050,"hostIP":"127.0.0.1"}]' "$(dep '.spec.template.spec.containers[0].ports')"
assert_eq "the registry lands where session pods land: runtime class selector merged with the config's" \
    '{"kubernetes.io/hostname":"n1","pool":"dev"}' "$(dep '.spec.template.spec.nodeSelector')"
assert_eq "the registry carries the configured tolerations" \
    '[{"key":"role","operator":"Equal","value":"dev","effect":"NoSchedule"}]' "$(dep '.spec.template.spec.tolerations')"
assert_eq "the registry image is pinned, not a moving tag" "true" \
    "$(dep '.spec.template.spec.containers[0].image' | grep -E ':[0-9]+\.[0-9]+\.[0-9]+"$' >/dev/null && echo true)"
assert_eq "the registry volume uses the configured class and size" '["fast","7Gi"]' \
    "$(yq -N ea 'select(.kind == "PersistentVolumeClaim") | [.spec.storageClassName, .spec.resources.requests.storage]' -o=json -I=0 "$K_APPLIED")"
assert_eq "the Service exposes the configured port in-cluster" "5050" \
    "$(yq ea 'select(.kind == "Service") | .spec.ports[0].port' "$K_APPLIED")"
assert_has "every kubectl call uses the configured context" "--context lab apply" "$(cat "$K_LOG")"
assert_eq "only builder pods of the system namespace may reach the registry (no session can replace an image)" \
    '{"podSelector":{"matchLabels":{"app":"registry"}},"policyTypes":["Ingress"],"ingress":[{"from":[{"podSelector":{"matchLabels":{"app":"builder"}}}],"ports":[{"protocol":"TCP","port":5000}]}]}' \
    "$(yq -N ea 'select(.kind == "NetworkPolicy" and .metadata.name == "registry-push-from-builders-only") | .spec' -o=json -I=0 "$K_APPLIED")"
assert_eq "builder pods accept no connections at all (their Docker is privileged)" \
    '{"podSelector":{"matchLabels":{"app":"builder"}},"policyTypes":["Ingress"]}' \
    "$(yq -N ea 'select(.kind == "NetworkPolicy" and .metadata.name == "builders-take-no-connections") | .spec' -o=json -I=0 "$K_APPLIED")"
assert_eq "the system namespace, and only it, allows the privileged builder" "privileged" \
    "$(yq -N ea 'select(.kind == "Namespace") | .metadata.labels["pod-security.kubernetes.io/enforce"]' "$K_APPLIED")"

echo "=== aidc k8s build ==="

echo "--- from a cluster user's kubeconfig (no rights in aidc-system) ---"
: > "$K_LOG"
out=$(K_CAN_BUILD=no K_REGISTRY_READY="" AIDC_K8S_IMAGE_CHECK_WAIT=6 "$AIDC_ROOT/scripts/aidc" k8s build --force 2>&1); rc=$?
assert_eq "a cluster user's build succeeds when this version's images are in the cluster" 0 "$rc"
assert_has "...saying building is the admin's" "your kubeconfig is a cluster user's: building the cluster's images is its admin's" "$out"
assert_has "...and that they are there" "images: aidc v" "$out"
assert_has "...and what moves a session onto them" "aidc upgrade --all moves what runs onto this version's images" "$out"
assert_not_has "...never the registry it cannot see" "no ready registry" "$out"
assert_has "...asked in the user's own namespace" "-n aidc-u-" "$(grep 'image-check' "$K_LOG")"
assert_not_has "...and no builder pod in the system namespace" "builder-" "$(cat "$K_LOG")"
out=$(K_CAN_BUILD=no K_IMG_MISSING=1 AIDC_K8S_IMAGE_CHECK_WAIT=6 "$AIDC_ROOT/scripts/aidc" k8s build 2>&1); rc=$?
assert_eq "a cluster user's build fails when an image is missing" 1 "$rc"
assert_has "...naming the admin's step" "run aidc k8s build (an admin's step" "$out"
out=$(K_CAN_BUILD=no "$AIDC_ROOT/scripts/aidc" rebuild --backend kubernetes 2>&1); rc=$?
assert_eq "aidc rebuild on the cluster, from a cluster user: the same answer, not an error" 0 "$rc"
assert_has "...the same answer" "building the cluster's images is its admin's" "$out"
assert_not_has "...never saying it rebuilds what it cannot" "rebuilding the cluster's images" "$out"
out=$(K_CAN_BUILD=no K_IMG_SLOW=1 AIDC_K8S_IMAGE_CHECK_WAIT=2 "$AIDC_ROOT/scripts/aidc" k8s build 2>&1); rc=$?
assert_eq "no answer in time: still not an error (nothing a user can build)" 0 "$rc"
assert_has "...saying it is not known yet, never that the images are there" "is not known yet" "$out"
assert_not_has "...no upgrade advice as if confirmed" "aidc upgrade --all moves" "$out"
assert_has "every image of the build's inventory is checked, dev-base last" \
    "squid refresher policy audit forwarder mcp gitctl broker dev-base" \
    "$(bash -c '. "$1/scripts/lib/common.sh"; . "$1/scripts/k8s/manifests.sh"; AIDC_ROOT="$1" AIDC_VERSION_TAG=v0 k8s_all_image_roles' _ "$AIDC_ROOT" 2>/dev/null)"
out=$(K_REGISTRY_READY="" "$AIDC_ROOT/scripts/aidc" k8s build 2>&1); rc=$?
assert_has "no registry: says to run setup" "run \`aidc k8s setup\` first" "$out"
assert_eq "no registry: exit 1" "1" "$rc"

out=$("$AIDC_ROOT/scripts/aidc" k8s build --only nonesuch 2>&1); rc=$?
assert_has "an unknown role is refused by name" "unknown role 'nonesuch'" "$out"

: > "$K_APPLIED"; : > "$K_LOG"
out=$(K_PRESENT="aidc/squid/manifests/${VERSION_TAG} aidc/refresher/manifests/${VERSION_TAG}" \
    "$AIDC_ROOT/scripts/aidc" k8s build 2>&1); rc=$?
log=$(cat "$K_LOG")
b() { yq -N ea "select(.kind == \"Pod\") | $1" -o=json -I=0 "$K_APPLIED"; }
assert_eq "a full build exits 0" "0" "$rc"
assert_has "images already in the registry for this version are skipped" "present: aidc/squid:${VERSION_TAG}" "$out"
assert_has "the rest are built, the git container's, the account broker's and the storage node's images among them" "built 8, already present 2" "$out"
assert_has "the git container's image is pushed with the others" \
    "docker push -q registry.aidc-system.svc.cluster.local:5050/aidc/gitctl:${VERSION_TAG}" "$log"
assert_has "gitctl refreshes Claude Code too (its Claude runs the git rules)" \
    "--build-arg CLAUDE_CODE_REFRESH=" "$(grep 'docker build' "$K_LOG" | grep 'aidc/gitctl')"
assert_has "the account broker's image is pushed" \
    "docker push -q registry.aidc-system.svc.cluster.local:5050/aidc/broker:${VERSION_TAG}" "$log"
assert_has "the broker refreshes Claude Code too (its logins and renewals are Claude Code's)" \
    "--build-arg CLAUDE_CODE_REFRESH=" "$(grep 'docker build' "$K_LOG" | grep 'aidc/broker')"
assert_has "each image is pushed to the configured registry under this version" \
    "docker push -q registry.aidc-system.svc.cluster.local:5050/aidc/dev-base:${VERSION_TAG}" "$log"
assert_not_has "a skipped image is not built" "aidc/squid:${VERSION_TAG} -f" "$log"
assert_has "dev-base refreshes Claude Code, as aidc rebuild does" "--build-arg CLAUDE_CODE_REFRESH=" "$log"
assert_has "each build carries aidc's label naming its role, as aidc rebuild's do" \
    "--label org.aidc.image=dev-base -t registry.aidc-system.svc.cluster.local:5050/aidc/dev-base:${VERSION_TAG}" "$log"
assert_eq "...every one of them" "8" "$(grep 'docker build' "$K_LOG" | grep -cE -- '--label org\.aidc\.image=([a-z-]+) -t [^ ]+/aidc/\1:')"
assert_has "the Dockerfile path is the image's own, inside its streamed context" \
    "-f /build/dev-base/Dockerfile /build/dev-base" "$log"
assert_has "the builder pod is deleted when the build ends" "delete pod builder-" "$log"
assert_eq "the builder is privileged (the squid base needs UIDs no user namespace has) and has no API token" \
    '[true,false]' \
    "$(yq -N ea 'select(.kind == "Pod") | [.spec.containers[0].securityContext.privileged, .spec.automountServiceAccountToken]' -o=json -I=0 "$K_APPLIED")"
assert_has "the builder's Docker listens on its unix socket only, never the pod network" \
    '--host=unix:///var/run/docker.sock --mtu' "$(b '.spec.containers[0].command')"
assert_not_has "no TCP listener for the builder's Docker" 'tcp://' "$(b '.spec.containers[0].command')"
assert_has "the builder runs dockerd itself: the image's entrypoint script would add a TCP listener" \
    'exec dockerd --host' "$(b '.spec.containers[0].command')"
assert_not_has "never through dockerd-entrypoint.sh" 'dockerd-entrypoint' "$(b '.spec.containers[0].command')"
assert_has "the builder's Docker uses the pod network's MTU (an overlay's packets are smaller)" \
    '--mtu=\"$(cat /sys/class/net/eth0/mtu)\"' "$(b '.spec.containers[0].command')"
assert_eq "the builder lands on the session nodes, so images match their CPU architecture" \
    '{"kubernetes.io/hostname":"n1","pool":"dev"}' "$(b '.spec.nodeSelector')"
assert_has "the builder trusts plain HTTP only for aidc's own registry" \
    "registry.aidc-system.svc.cluster.local:5050" "$(b '.spec.initContainers[0].command')"

: > "$K_LOG"
"$AIDC_ROOT/scripts/aidc" k8s build --force --only squid >/dev/null 2>&1
assert_has "--force builds an image even when it is present" "aidc/squid:${VERSION_TAG} -f /build/squid/Dockerfile" "$(cat "$K_LOG")"
assert_not_has "--only builds that role alone" "dev-base" "$(grep 'docker build' "$K_LOG")"

echo "=== aidc k8s build: the digests it pushed, recorded for aidc mcp start ==="
RECORD="$XDG_STATE_HOME/aidc/k8s-images"
want_digest() { printf 'sha256:%s' "$(printf '%s%s' "registry.aidc-system.svc.cluster.local:5050/$1" "${2:-}" | sha256sum | cut -c1-64)"; }
rec() { awk -v s="$1" -v t="$2" '$1 == s && $2 == t { print $3 }' "$RECORD"; }
assert_eq "the full build above recorded each image it pushed, under the cluster's API server" \
    "$(want_digest "aidc/mcp:${VERSION_TAG}")" "$(rec https://192.0.2.10:6443 "aidc/mcp:${VERSION_TAG}")"
assert_eq "...one line per image built: the full build's 8 and the forced squid (refresher, skipped, has none)" \
    "9 0" "$(grep -c . "$RECORD") $(grep -c " aidc/refresher:" "$RECORD")"
printf '%s\n' "https://192.0.2.99:6443 aidc/mcp:${VERSION_TAG} sha256:$(printf '0%.0s' $(seq 64))" >> "$RECORD"
out=$(K_SALT=again "$AIDC_ROOT/scripts/aidc" k8s build --force --only mcp 2>&1 </dev/null); rc=$?
assert_eq "a rebuild exits 0" 0 "$rc"
assert_eq "a rebuild under the same tag replaces the image's line with the new digest" \
    "$(want_digest "aidc/mcp:${VERSION_TAG}" again)" "$(rec https://192.0.2.10:6443 "aidc/mcp:${VERSION_TAG}")"
assert_has "...and says it" "pushed aidc/mcp:${VERSION_TAG} as $(want_digest "aidc/mcp:${VERSION_TAG}" again)" "$out"
assert_eq "...and leaves the other images' lines and another cluster's alone" "10 1" \
    "$(grep -c . "$RECORD") $(grep -c '^https://192.0.2.99:6443 ' "$RECORD")"
out=$(K_NO_DIGEST=1 "$AIDC_ROOT/scripts/aidc" k8s build --force --only mcp 2>&1 </dev/null); rc=$?
assert_eq "a pushed image whose digest cannot be read does not fail the build" 0 "$rc"
assert_has "...it says start will not know" "aidc/mcp:${VERSION_TAG} is pushed, but its digest could not be read: aidc mcp start will not know it changed" "$out"
assert_eq "...and its old line is removed, never left to claim the old digest" "" "$(rec https://192.0.2.10:6443 "aidc/mcp:${VERSION_TAG}")"
out=$(K_SERVER="" "$AIDC_ROOT/scripts/aidc" k8s build --force --only mcp 2>&1 </dev/null); rc=$?
assert_eq "a kubeconfig that does not name its server: the build still exits 0" 0 "$rc"
assert_has "...and says the digests are not recorded" "the digests of the images pushed are not recorded" "$out"
assert_eq "...and records none" "" "$(rec https://192.0.2.10:6443 "aidc/mcp:${VERSION_TAG}")"

CA_A=$(printf 'CERT-A\n' | base64) CA_B=$(printf 'CERT-B\n' | base64)
ca_id() { printf 'ca-sha256:%s' "$(printf '%s' "$1" | base64 -d | tr -d ' \t\r\n' | sha256sum | cut -c1-64)"; }
out=$(K_CA="$CA_A" "$AIDC_ROOT/scripts/aidc" k8s build --force --only mcp 2>&1 </dev/null); rc=$?
assert_eq "a kubeconfig that names its CA: the build exits 0" 0 "$rc"
assert_eq "...and records the digest under the API server URL and under the CA, alike" \
    "$(want_digest "aidc/mcp:${VERSION_TAG}") $(want_digest "aidc/mcp:${VERSION_TAG}")" \
    "$(rec https://192.0.2.10:6443 "aidc/mcp:${VERSION_TAG}") $(rec "$(ca_id "$CA_A")" "aidc/mcp:${VERSION_TAG}")"
out=$(K_CA="$CA_A" K_SALT=third "$AIDC_ROOT/scripts/aidc" k8s build --force --only mcp 2>&1 </dev/null)
assert_eq "...a rebuild replaces both, one line each" "1 1" \
    "$(grep -c "^https://192.0.2.10:6443 aidc/mcp:" "$RECORD") $(grep -c "^$(ca_id "$CA_A") aidc/mcp:" "$RECORD")"
out=$(K_SERVER="" K_CA="$CA_B" "$AIDC_ROOT/scripts/aidc" k8s build --force --only mcp 2>&1 </dev/null)
assert_eq "a kubeconfig that names a CA but no server: recorded under the CA" \
    "$(want_digest "aidc/mcp:${VERSION_TAG}")" "$(rec "$(ca_id "$CA_B")" "aidc/mcp:${VERSION_TAG}")"
assert_not_has "...and not refused" "are not recorded" "$out"

echo "=== aidc rebuild on the kubernetes backend: aidc k8s build --force ==="
: > "$K_LOG"
out=$(K_PRESENT="aidc/squid/manifests/${VERSION_TAG} aidc/refresher/manifests/${VERSION_TAG}" \
    "$AIDC_ROOT/scripts/aidc" rebuild --backend kubernetes 2>&1 </dev/null); rc=$?
assert_eq "aidc rebuild --backend kubernetes exits 0" 0 "$rc"
assert_has "it says it is the cluster build" "rebuilding the cluster's images: aidc k8s build --force" "$out"
assert_has "every image is built again, those already present too (--force: the current Claude Code)" \
    "built 10, already present 0" "$out"
assert_has "dev-base fetches the current Claude Code" "--build-arg CLAUDE_CODE_REFRESH=" \
    "$(grep 'docker build' "$K_LOG" | grep 'aidc/dev-base')"
cp "$HOME/.config/aidc/config.yaml" "$SCRATCH/config.bak"
printf 'backend: kubernetes\n' >> "$HOME/.config/aidc/config.yaml"
out=$("$AIDC_ROOT/scripts/aidc" rebuild 2>&1 </dev/null); rc=$?
assert_has "with backend: kubernetes in the config, plain aidc rebuild is the cluster's" "built 10, already present 0" "$out"
out=$("$AIDC_ROOT/scripts/aidc" rebuild --backend docker 2>&1 </dev/null); rc=$?
assert_has "--backend docker still rebuilds the Docker images (this test's docker answers nothing)" "docker daemon not reachable" "$out"
assert_not_has "...not the cluster's" "aidc k8s build" "$out"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"

echo "=== the storage pod is moved onto what was built ==="
: > "$K_LOG"; : > "$K_APPLIED"
"$AIDC_ROOT/scripts/aidc" k8s build --only storage >/dev/null 2>&1 </dev/null
assert_not_has "a cluster without one gets none" "deployment/storage" "$(cat "$K_LOG")"
out=$(K_STORAGE=reg/aidc/storage:v1 "$AIDC_ROOT/scripts/aidc" k8s build --only storage 2>&1 </dev/null); rc=$?
assert_eq "one that is there is given the new image, on its node and pool" "0 localhost:5050/aidc/storage:${VERSION_TAG} s1 tank/aidc" \
    "$rc $(dep '.spec.template.spec | select(.serviceAccountName == "aidc-storage" or .containers[0].name == "storage") | .containers[0].image + " " + .nodeSelector.n + " " + (.containers[0].env[] | select(.name == "AIDC_ZFS_PARENT") | .value)' | tr -d '"')"
assert_has "...also under the same tag" "rollout restart deployment/storage" "$(cat "$K_LOG")"
: > "$K_LOG"
K_STORAGE=reg/aidc/storage:v1 "$AIDC_ROOT/scripts/aidc" k8s build --only audit --force >/dev/null 2>&1 </dev/null
assert_not_has "a build of another image leaves it alone" "deployment/storage" "$(cat "$K_LOG")"

echo "=== failure paths ===" 
: > "$K_LOG"
out=$(K_BUILD_FAIL=1 "$AIDC_ROOT/scripts/aidc" k8s build --force --only audit 2>&1 </dev/null); rc=$?
assert_eq "a failed build exits 1" "1" "$rc"
assert_has "a failed build names the image" "build failed for aidc/audit:${VERSION_TAG}" "$out"
assert_has "the builder pod is deleted after a failed build too" "delete pod builder-" "$(cat "$K_LOG")"
out=$(K_PUSH_FAIL=1 K_USED=100 "$AIDC_ROOT/scripts/aidc" k8s build --force --only audit 2>&1 </dev/null); rc=$?
assert_eq "a push to a full registry exits 1" "1" "$rc"
assert_has "...saying it is full, and what clears it" "push failed for aidc/audit:${VERSION_TAG} (images already pushed are kept); the cluster's image registry: 100% used (WARNING: a full one takes no more images. Remove those of old versions: aidc images prune --backend kubernetes; or raise kubernetes.registry.size, then aidc k8s setup)" "$out"
assert_has "...and before it builds" "error: the cluster's image registry: 100% used" "${out%%starting builder*}"
out=$(K_USED=85 "$AIDC_ROOT/scripts/aidc" k8s build --force --only audit 2>&1 </dev/null); rc=$?
assert_eq "one filling up: warned of, and built all the same" "0 image registry: 85% used" "$rc $(grep -o 'image registry: [0-9]*% used' <<<"$out")"
out=$(K_PUSH_FAIL=1 "$AIDC_ROOT/scripts/aidc" k8s build --force --only audit 2>&1 </dev/null)
assert_not_has "...nothing said of a registry that did not answer" "image registry" "$out"
assert_has "how full it is cannot be told: the failure all the same" "push failed for aidc/audit:${VERSION_TAG} (images already pushed are kept)" "$out"
out=$(K_USED=16 "$AIDC_ROOT/scripts/aidc" k8s build --force --only audit 2>&1 </dev/null); rc=$?
assert_eq "a registry with room: built, with no word of it" "0 " "$rc $(grep -o 'image registry' <<<"$out")"
out=$(K_ROLLOUT_FAIL=1 "$AIDC_ROOT/scripts/aidc" k8s setup 2>&1 </dev/null); rc=$?
assert_eq "a registry that never gets ready fails setup" "1" "$rc"
assert_has "and says where to look" "the registry did not become ready" "$out"
out=$("$AIDC_ROOT/scripts/aidc" k8s setup extra 2>&1 </dev/null); rc=$?
assert_has "setup refuses arguments" "takes no arguments" "$out"
out=$("$AIDC_ROOT/scripts/aidc" k8s nonesuch 2>&1 </dev/null); rc=$?
assert_eq "an unknown k8s subcommand exits 2" "2" "$rc"
assert_has "and is named" "unknown k8s subcommand: nonesuch" "$out"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
