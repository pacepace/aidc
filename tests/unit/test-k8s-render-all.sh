#!/usr/bin/env bash
# Every Kubernetes manifest renders under `set -u` (scripts/k8s/manifests.sh): each k8s_render_*
# function is called with minimal valid inputs, in a shell that stops on an unbound variable, and
# what it prints must be YAML. A template that expands a variable its own function neither sets
# nor receives (a `${name}` left by an edit to another renderer) fails here, not in a user's
# `aidc claude` or `aidc sync start`. A renderer added without an entry below fails too.
#
# kubectl and docker are PATH stubs (tests/unit/lib/stub-tools.sh); HOME holds the config.
# Needs yq and jq; skips without them. Scratch lives under tests/scratch/ INSIDE the repo.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-render-all-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"

for t in yq jq; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done

cat > "$SCRATCH/bin/kubectl" <<'STUB_RENDER_ALL_r7'
#!/bin/sh
case "$*" in
    *"get runtimeclass"*) echo '{"scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    *"config view"*"certificate-authority-data"*) printf 'Q0E=' ;;
    *"config view"*) printf 'https://192.0.2.10:6443' ;;
esac
exit 0
STUB_RENDER_ALL_r7
chmod +x "$SCRATCH/bin/kubectl"
export HOME="$SCRATCH/home" XDG_STATE_HOME="$SCRATCH/home/.local/state"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"

cat > "$HOME/.config/aidc/config.yaml" <<'CFG_RENDER_ALL_r7'
connection: cluster
kubernetes:
  context: lab
  user: alice
  storage_class: shared-disk
  session_storage_class: scratch
  ingress:
    domain: pages.example.org
    class: web
mcp:
  faces: both
  mesh_nats_url: nats://nats.mesh.test:4222
  mesh_pod_id: 0000000e-0000-4000-8000-00000000000e
  mesh_issuer: the-hub
  mesh_key_file: ~/.config/aidc/mesh-key.pem
  state_l3_url_file: ~/.config/aidc/state-l3-url
  otel_endpoint: http://collector.test:4318
CFG_RENDER_ALL_r7
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
printf -- '-----BEGIN PRIVATE KEY-----\nKEYr7\n-----END PRIVATE KEY-----\n' > "$HOME/.config/aidc/mesh-key.pem"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
printf 'postgresql://aidc:PGr7@db.test/aidc\n' > "$HOME/.config/aidc/state-l3-url"

SEL='{"kubernetes.io/hostname":"n1"}'
# Each renderer and the arguments it is called with (one line: name, then its arguments, which
# the shell splits; '' is an empty argument).
CASES=$(cat <<CASES_RENDER_ALL_r7
k8s_render_system '$SEL'
k8s_render_builder builder-1 '$SEL'
k8s_render_storage '$SEL' tank/aidc
k8s_render_storage_guard
k8s_render_user alice '$SEL' true
k8s_render_storage_access alice tank/aidc '{"provisioner":"zfs.csi.openebs.io","parameters":{"poolname":"tank/aidc"}}'
k8s_render_user alice '$SEL'
k8s_render_transcripts
k8s_render_claude_config
k8s_render_claude_accounts
k8s_render_broker_config
k8s_render_broker '$SEL'
k8s_render_claude_token proj tokr7
k8s_render_claude_forget proj '$SEL'
k8s_render_sync_claim
k8s_render_sync_config ''
k8s_render_sync '$SEL' ''
k8s_render_user_access alice
k8s_render_person_access alice ann
k8s_render_network_clusterrole
k8s_render_network_access alice other-ns
k8s_render_user_shared
k8s_render_session proj /home/alice/proj default '$SEL' audit-claim 10.42.0.9
k8s_render_git '$SEL'
k8s_render_git_repos aidc-u-alice '[]'
k8s_render_repo_dir repo-dir-1 /home/alice/proj make '$SEL'
k8s_render_repo_step repo-step make-1 /home/alice/proj make '$SEL'
k8s_render_image_check proj '$SEL'
k8s_render_mcp_config 192.0.2.10:6443
k8s_render_mcp_token tokr7
k8s_render_mcp_state
k8s_render_mcp_secret aidc-mcp-mesh-identity identity-key.pem KEYr7
k8s_render_mcp '$SEL' 192.0.2.10:6443
k8s_render_mcp_service
k8s_render_mcp_expose
k8s_render_mcp_callback 192.0.2.40:443 192.0.2.41:443
k8s_render_mcp_place mac 192.0.2.7 22
CASES_RENDER_ALL_r7
)

# One renderer in a fresh shell under set -u, as aidc's commands run them (with the version the
# entry point, scripts/aidc, exports to every command); prints its YAML.
render() {
    AIDC_SCRIPTS="$AIDC_ROOT/scripts" AIDC_VERSION=v0.0.0 AIDC_VERSION_TAG=v0.0.0 CASE="$1" bash -c '
        set -euo pipefail
        . "$AIDC_SCRIPTS/lib/common.sh"
        . "$AIDC_SCRIPTS/k8s/lib.sh"
        . "$AIDC_SCRIPTS/k8s/manifests.sh"
        k8s_load_settings
        mcp_load_settings
        eval "$CASE"
    '
}

echo "=== every k8s_render_* function renders under set -u ==="
defined=$(AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '
    . "$AIDC_SCRIPTS/lib/common.sh"; . "$AIDC_SCRIPTS/k8s/lib.sh"; . "$AIDC_SCRIPTS/k8s/manifests.sh"
    declare -F | awk "{print \$3}" | grep "^k8s_render_"' | sort)
listed=$(printf '%s\n' "$CASES" | awk '{print $1}' | sort)
missing=$(comm -23 <(printf '%s\n' "$defined") <(printf '%s\n' "$listed"))
if [ -z "$missing" ]; then
    echo "  PASS: every renderer has a case"; PASS=$((PASS + 1))
else
    echo "  FAIL: renderers with no case here: $(printf '%s' "$missing" | paste -sd' ' -)"; FAIL=$((FAIL + 1))
fi

while IFS= read -r line; do
    [ -n "$line" ] || continue
    name=${line%% *}
    if out=$(render "$line" 2>"$SCRATCH/err") && [ -n "$out" ] \
            && printf '%s\n' "$out" | yq ea '.' >/dev/null 2>&1; then
        echo "  PASS: $name"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $name"; sed 's/^/      /' "$SCRATCH/err" | tail -5
        FAIL=$((FAIL + 1))
    fi
done <<<"$CASES"

echo "=== a user with encrypted storage of their own: nothing of theirs on the node's disk (SEC-12) ==="
ok() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }
OWN="AIDC_K8S_OWN_STORAGE=true AIDC_K8S_STORAGE_CLASS=aidc-u-alice AIDC_K8S_SESSION_STORAGE_CLASS=aidc-u-alice-session K8S_TMP_DIR='{medium: Memory}';"
json() { render "$1" | yq ea -o=json -I=0 '[.]' - | jq -c .; }
SESSION="k8s_render_session proj /home/alice/proj default '$SEL' audit-claim 10.42.0.9" GIT="k8s_render_git '$SEL'"
own_s=$(json "$OWN $SESSION") own_g=$(json "$OWN $GIT")
own="$own_s$own_g$(json "$OWN k8s_render_broker '$SEL'")$(json "$OWN k8s_render_sync '$SEL' ''")$(json "$OWN k8s_render_mcp '$SEL' 192.0.2.10:6443")"
ok "folders on the node: the proxy's, and no other pod's" "proj-proxy/aidc-log proj-proxy/blocklist proj-proxy/squid-log" \
    "$(printf '%s' "$own" | jq -r '.[] | select(.spec.template) | .metadata.name as $n | .spec.template.spec.volumes[]? | select(.emptyDir and .emptyDir.medium != "Memory") | "\($n)/\(.name)"' | sort | paste -sd' ' -)"
ok "every claim and pod volume is on their own classes" "aidc-u-alice aidc-u-alice-session" \
    "$(printf '%s' "$own" | jq -r '.. | objects | .storageClassName? // empty' | sort -u | paste -sd' ' -)"
mounts() { printf '%s' "$1" | jq -r --arg w "$2" --arg c "$3" '.[] | select(.metadata.name == $w and .spec.template) | .spec.template.spec.containers[] | select(.name == $c) | .volumeMounts[] | select(.name == "scratch") | "\(.mountPath)=\(.subPath)"' | paste -sd' ' -; }
ok "a session's /tmp, /var/tmp and inner Docker" "/tmp=tmp /var/tmp=vartmp /var/lib/docker=docker" "$(mounts "$own_s" proj-dev dev)"
ok "the git agent's /tmp and /var/tmp" "/tmp=tmp /var/tmp=vartmp" "$(mounts "$own_g" git git)"
ok "the request holder's /tmp is not the agent's" "/tmp=req-tmp" "$(mounts "$own_g" git gitreq)"
ok "anyone else has none of it" "" "$(json "$SESSION" | jq -r '.. | objects | select(.name? == "scratch" or .ephemeral?) | .name')"
# aidc storage move patches the workloads that are there: patched, one is as if made for the user.
# The merge kubectl's strategic patch does, for the lists the patch has.
sorted='.volumes |= sort_by(.name) | .initContainers |= sort_by(.name) | .containers |= (sort_by(.name) | map(.volumeMounts |= sort_by(.mountPath)))'
while IFS='|' read -r kind name case; do
    pod='.[] | select(.metadata.name == $n and .spec.template) | .spec.template.spec'
    img=$(json "$case" | jq -r --arg n "$name" "$pod | .containers[0].image")
    patch=$(render "$OWN k8s_scratch $kind '$img'; printf '%s' \"\$SCRATCH_PATCH\"")
    got=$(json "$case" | jq -S --arg n "$name" --argjson p "$patch" "$pod"' | $p.spec.template.spec as $q
        | .volumes += $q.volumes | .initContainers += $q.initContainers
        | .containers |= map(.name as $c | .volumeMounts += ([$q.containers[] | select(.name == $c) | .volumeMounts[]])) | '"$sorted")
    want=$(json "$OWN $case" | jq -S --arg n "$name" "$pod | $sorted")
    ok "${name}, patched, is the same" same "$([ -n "$want" ] && [ "$got" = "$want" ] && echo same || diff <(echo "$want") <(echo "$got") | head -8)"
done <<CASES_OWN_r7
dev|proj-dev|$SESSION
git|git|$GIT
CASES_OWN_r7

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
