#!/usr/bin/env bash
# Unit tests for what sets up encrypted storage on a cluster (scripts/k8s/manifests.sh; SEC-12):
# the storage pod's place and rights, and an encrypted user's storage classes.
#
# Renders only. Needs yq and jq; skips without them.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-storage-$$"
PASS=0 FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
for t in yq jq; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
mkdir -p "$SCRATCH/home" "$SCRATCH/bin"
export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" AIDC_VERSION_TAG=v0
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
# shellcheck source=../../scripts/k8s/lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=../../scripts/k8s/manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck disable=SC2034  # the renderers'
AIDC_K8S_PREFIX=aidc AIDC_K8S_TOLERATIONS='[]' AIDC_K8S_REGISTRY_PULL=reg

ok() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }
json() { yq ea -o=json -I=0 '[.]' - | jq -c .; }
sys=$(k8s_render_storage '{"kubernetes.io/hostname":"n1"}' tank/aidc | json)
user=$(k8s_render_storage_access alice tank/aidc \
    '{"provisioner":"zfs.csi.openebs.io","parameters":{"poolname":"tank/other","fstype":"zfs","shared":"yes"},"allowedTopologies":[{"matchLabelExpressions":[{"key":"k","values":["n1"]}]}]}' | json)
q() { printf '%s' "$1" | jq -c "$2"; }

echo "=== what the storage pod may do ==="
ok "in aidc's namespace" '[{"apiGroups":[""],"resources":["configmaps"],"verbs":["create","patch"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["get","create","patch","delete"]}]' \
    "$(q "$sys" '.[] | select(.kind == "Role" and .metadata.name == "aidc-storage") | .rules')"
ok "on the whole cluster" '[{"apiGroups":[""],"resources":["namespaces"],"verbs":["list"]}]' "$(q "$sys" '.[] | select(.kind == "ClusterRole") | .rules')"
ok "in a user's namespace" '[{"apiGroups":[""],"resources":["configmaps"],"resourceNames":["storage-request"],"verbs":["get","delete"]},{"apiGroups":[""],"resources":["configmaps"],"resourceNames":["storage-state"],"verbs":["patch"]},{"apiGroups":[""],"resources":["configmaps"],"verbs":["create"]}]' \
    "$(q "$user" '.[] | select(.kind == "Role") | .rules')"
ok "...of the user's own" '["aidc-u-alice"]' "$(q "$user" '[.[] | select(.kind == "Role" or .kind == "RoleBinding") | .metadata.namespace] | unique')"
ok "every one of them its account's and nobody else's" '["aidc-system/aidc-storage"]' \
    "$(q "$sys$user" '.[] | select(.kind | endswith("Binding")) | select(.metadata.name != "storage-public-key") | .subjects[] | "\(.namespace)/\(.name)"' | jq -cs unique)"
ok "every user reads the public key, and only it" '[[{"apiGroups":[""],"resources":["configmaps"],"resourceNames":["storage-public-key"],"verbs":["get"]}],["system:authenticated"]]' \
    "$(q "$sys" '[(.[] | select(.kind == "Role" and .metadata.name == "storage-public-key") | .rules), (.[] | select(.kind == "RoleBinding" and .metadata.name == "storage-public-key") | [.subjects[].name])]')"
ok "nothing connects to it" '[["Ingress"],null,{"app":"storage"}]' "$(q "$sys" '.[] | select(.kind == "NetworkPolicy") | [.spec.policyTypes, .spec.ingress, .spec.podSelector.matchLabels]')"
ok "it runs once, on the storage node" '[1,"Recreate",{"kubernetes.io/hostname":"n1"}]' "$(q "$sys" '.[] | select(.kind == "Deployment") | .spec | [.replicas, .strategy.type, .template.spec.nodeSelector]')"
ok "its keys are in memory" '{"medium":"Memory","sizeLimit":"1Mi"}' "$(q "$sys" '.[] | select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "keys") | .emptyDir')"

echo "=== an encrypted user's storage classes ==="
ok "on their own dataset, kept and per session" '[["aidc-u-alice","Retain","tank/aidc/u-alice"],["aidc-u-alice-session","Delete","tank/aidc/u-alice"]]' \
    "$(q "$user" '[.[] | select(.kind == "StorageClass") | [.metadata.name, .reclaimPolicy, .parameters.poolname]]')"
ok "otherwise the cluster's own class" '[{"p":"zfs.csi.openebs.io","f":"zfs","s":"yes","t":"n1"}]' \
    "$(q "$user" '[.[] | select(.kind == "StorageClass") | {p: .provisioner, f: .parameters.fstype, s: .parameters.shared, t: .allowedTopologies[0].matchLabelExpressions[0].values[0]}] | unique')"
ok "which require_encryption accepts" '["true"]' "$(q "$user" '[.[] | select(.kind == "StorageClass") | .metadata.annotations["aidc/encrypted"]] | unique')"

echo "=== the pod's script uses the same names ==="
env=$(q "$sys" '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | map({(.name): .value}) | add')
ok "namespace, prefix and parent" '["aidc-system","aidc-u-","tank/aidc","/host"]' "$(printf '%s' "$env" | jq -c '[.AIDC_SYSTEM_NAMESPACE, .AIDC_USER_NAMESPACE_PREFIX, .AIDC_ZFS_PARENT, .AIDC_HOST_ROOT]')"
ok "the dataset it makes is the classes'" tank/aidc/u-alice \
    "$(AIDC_SYSTEM_NAMESPACE=x AIDC_USER_NAMESPACE_PREFIX=aidc-u- AIDC_ZFS_PARENT=tank/aidc bash -c '. "$1"; dataset aidc-u-alice' _ "$AIDC_ROOT/storage/zfs-keys.sh")"
for n in "$K8S_STORAGE_PUBLIC" "$K8S_STORAGE_REQUEST" "$K8S_STORAGE_STATE"; do
    ok "$n" yes "$(grep -q "$n" "$AIDC_ROOT/storage/zfs-keys.sh" && echo yes)"
done

echo "k8s storage: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" = 0 ]
