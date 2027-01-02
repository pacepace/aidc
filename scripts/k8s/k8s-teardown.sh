#!/usr/bin/env bash
# aidc k8s teardown --yes [--dry-run]: undo `aidc k8s setup`. Setup makes one thing, the system
# namespace <prefix>-system (manifests.sh, k8s_render_system), and everything else it made is in
# that namespace: the registry's claim, Deployment and Service, its two NetworkPolicies, and any
# builder pod `aidc k8s build` left. Deleting the namespace removes them all; the registry's
# volume is set to Delete first, as aidc user remove does a user's, so a retaining storage class
# does not keep the images' data behind. Nothing cluster-wide is made by setup: the shared
# ClusterRoles and admission policies are `aidc user add`'s and go with the last
# `aidc user remove`.
# An admin runs it. It refuses while any user namespace (<prefix>-u-*) exists (each user's
# disk and sessions would lose their images), and does nothing without --yes; --dry-run says
# what it would remove and removes nothing.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"

usage() {
    cat <<'EOF_C02_USAGE'
aidc k8s teardown --yes [--dry-run]

Undoes `aidc k8s setup` in the cluster of the `kubernetes:` config: deletes the namespace
<prefix>-system and everything in it (the image registry, its volume and the images on it,
its NetworkPolicies, any builder pod left by `aidc k8s build`). Setup makes nothing outside
that namespace. Refuses while any user remains (a namespace <prefix>-u-<user>): remove each
with `aidc user remove <user>` first. Does nothing without --yes; --dry-run lists what would
be removed and removes nothing.
EOF_C02_USAGE
}

YES="" DRY=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --yes|-y) YES=1; shift ;;
        --dry-run) DRY=1; shift ;;
        *) die "unknown argument: $1 (aidc k8s teardown --yes [--dry-run])" ;;
    esac
done

k8s_as_admin
k8s_require || exit 1
WAIT="${AIDC_TEARDOWN_WAIT:-300s}"
ns=$(k8s_system_ns)

# Users first: their sessions pull from the registry, and their namespaces are theirs to remove.
all_ns=$(k8s_kubectl get namespace -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}' \
    --request-timeout=10s) || die "the cluster did not answer; nothing removed"
users=$(printf '%s\n' "$all_ns" | grep "^${AIDC_K8S_PREFIX}-u-" || true)
if [ -n "$users" ]; then
    {
        printf '[aidc] error: users remain in this cluster; nothing removed. Remove each first:\n'
        printf '%s\n' "$users" | while IFS= read -r u; do
            printf '  %s: aidc user remove %s\n' "$u" "${u#"${AIDC_K8S_PREFIX}"-u-}"
        done
    } >&2
    exit 1
fi

have_ns=$(printf '%s\n' "$all_ns" | grep -x "$ns" || true)
# Every volume claimed in the system namespace (the registry's), bound or left released.
pvs=$(k8s_kubectl get pv -o json --request-timeout=10s) || die "cannot read the cluster's volumes; nothing removed"
pvs=$(printf '%s' "$pvs" | jq -r --arg ns "$ns" '.items[] | select(.spec.claimRef.namespace == $ns)
    | "\(.metadata.name)\t\(.spec.claimRef.name)\t\(.spec.persistentVolumeReclaimPolicy)\t\(.status.phase)"') \
    || die "cannot read the cluster's volumes (jq could not parse them); nothing removed"

if [ -z "$have_ns" ] && [ -z "$pvs" ]; then
    info "nothing of aidc k8s setup is in the cluster (no ${ns}, no volumes claimed there)"
    exit 0
fi

{
    if [ -n "$DRY" ]; then printf 'aidc k8s teardown would remove (dry run: nothing removed):\n'
    else printf 'aidc k8s teardown removes:\n'; fi
    [ -z "$have_ns" ] || printf '  namespace %s and everything in it (the image registry, its NetworkPolicies, any builder pod)\n' "$ns"
    if [ -n "$pvs" ]; then
        printf '  volumes and their data, the images aidc k8s build pushed (each set to Delete first):\n'
        printf '%s\n' "$pvs" | awk -F'\t' '{ printf "    %s (claim %s, %s, %s)\n", $1, $2, $3, $4 }'
    fi
} >&2
[ -z "$DRY" ] || exit 0
[ -n "$YES" ] || die "pass --yes to remove them (aidc k8s teardown --yes; --dry-run lists them)"

rc=0
# Volumes first: once the namespace is gone a retained volume's data would stay behind.
while IFS=$'\t' read -r pv _ policy _; do
    [ -n "$pv" ] || continue
    [ "$policy" = Delete ] && continue
    k8s_kubectl patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null \
        || { err "cannot set volume ${pv} to Delete: its data would stay; nothing more removed"; exit 1; }
done <<<"$pvs"

if [ -n "$have_ns" ]; then
    info "deleting namespace ${ns}"
    k8s_kubectl delete namespace "$ns" --wait=true --timeout="$WAIT" >&2 \
        || { err "namespace ${ns} is not gone after ${WAIT}: see kubectl get namespace ${ns} -o yaml"; rc=1; }
fi
while IFS=$'\t' read -r pv _; do
    [ -n "$pv" ] || continue
    if k8s_kubectl wait --for=delete "pv/${pv}" --timeout="$WAIT" >/dev/null 2>&1; then
        info "volume ${pv} and its data are deleted"
    else
        err "volume ${pv} is still there after ${WAIT}: its provisioner has not deleted it; see kubectl describe pv ${pv}"
        rc=1
    fi
done <<<"$pvs"

[ "$rc" = 0 ] || die "aidc k8s setup's pieces are not completely removed (see above); run aidc k8s teardown --yes again"
info "aidc k8s setup is undone: ${ns} and the registry are gone (aidc k8s setup makes them again)"
