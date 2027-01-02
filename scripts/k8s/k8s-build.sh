#!/usr/bin/env bash
# aidc k8s build: build aidc's images inside the cluster and keep them in its registry.
#
# The same images and build contexts as `aidc rebuild` (aidc_cluster_image_inventory), built by
# Docker in a privileged builder pod (owner ruling 2026-11-24: the squid image's base needs
# UIDs no user namespace has), from this aidc install's own files streamed in as tar. Each image is tagged with this aidc version and pushed to the
# in-cluster registry; an image already there for this version is skipped unless --force.
# The builder pod is deleted when the build ends, whichever way it ends. The digest each image
# was pushed as is recorded on this machine (lib.sh, k8s_images_record_file), so aidc mcp start
# can tell a server that runs an image rebuilt under the same tag.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_ROOT:?AIDC_ROOT not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"

FORCE=0
ONLY=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            cat <<'EOF'
aidc k8s build [--force] [--only ROLE]

Builds aidc's images (squid, refresher, policy, audit, forwarder, mcp, dev-base, the git
container's gitctl, the Claude account broker's broker and the storage node's storage) in the cluster of the `kubernetes:` config and pushes them to the
registry `aidc k8s setup` made. Images already there for this aidc version are skipped;
--force builds them again (and fetches the current Claude Code release into dev-base,
gitctl and broker, as `aidc rebuild` does for dev-base, and testament's newest release into dev-base
when the config names its repo). --only builds one role.

The digest each image is pushed as is recorded in ~/.local/state/aidc/k8s-images, so
`aidc mcp start` on this machine restarts a running MCP server onto a rebuilt mcp image.
EOF
            exit 0 ;;
        --force) FORCE=1; shift ;;
        --only) ONLY="${2:-}"; [ -n "$ONLY" ] || die "--only needs a role"; shift 2 ;;
        *) die "unknown argument: $1 (see aidc k8s build --help)" ;;
    esac
done

k8s_as_admin
k8s_require || exit 1
ns=$(k8s_system_ns)
# A cluster user's kubeconfig can neither see the registry nor run a builder in the system
# namespace: building is the admin's. What the user needs to know is whether this version's images
# are in the cluster, which the node answers by pulling them in the user's own namespace
# (k8s_images_check, as every create and service start asks).
if k8s_is_cluster_user; then
    info "your kubeconfig is a cluster user's: building the cluster's images is its admin's (aidc k8s build with the admin's login: kubernetes.admin_kubeconfig, where this machine has one)"
    sel=$(k8s_node_selector) || exit 1
    k8s_images_check "$(k8s_user_ns "$AIDC_K8S_USER")" aidc-build "$sel" "$(k8s_all_image_roles)" || exit 1
    if [ "${K8S_IMAGES_CHECK_RESULT:-}" = ok ]; then
        info "nothing to build from here: aidc upgrade --all moves what runs onto this version's images"
    else
        info "nothing to build from here; whether every image of ${AIDC_VERSION_TAG} is in the cluster is not known yet (aidc rebuild again asks again)"
    fi
    exit 0
fi
[ -z "${AIDC_K8S_BUILD_VIA_REBUILD:-}" ] || info "rebuilding the cluster's images: aidc k8s build --force"
if ! ready=$(k8s_kubectl -n "$ns" get deployment registry -o jsonpath='{.status.readyReplicas}' 2>/dev/null) \
        || [ "${ready:-0}" -lt 1 ]; then
    die "no ready registry in ${ns}: run \`aidc k8s setup\` first"
fi

BUILDER="builder-$(date +%s)-$$"
cleanup() {
    k8s_kubectl -n "$ns" delete pod "$BUILDER" --wait=false >/dev/null 2>&1 || true
    [ -z "${AIDC_BUILD_STAGE:-}" ] || rm -rf "$AIDC_BUILD_STAGE"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

# bexec <args...>: run in the builder's docker container, with no stdin. `kubectl exec -i`
# reads all of its stdin whatever the command does with it, so inside the loop over images
# below it would swallow the remaining rows (it did: one image built, the rest silently
# skipped). bexec_in feeds stdin on purpose, for the build context.
bexec()    { k8s_kubectl -n "$ns" exec "$BUILDER" -c docker -- "$@" </dev/null; }
bexec_in() { k8s_kubectl -n "$ns" exec -i "$BUILDER" -c docker -- "$@"; }

# Each row is "<registry path>|<context dir>|<dockerfile>" for one role.
rows=$(aidc_cluster_image_inventory)
if [ -n "$ONLY" ]; then
    rows=$(printf '%s\n' "$rows" | grep -E "^aidc/${ONLY}:" || true)
    [ -n "$rows" ] || die "unknown role '${ONLY}' (one of: squid, refresher, policy, audit, forwarder, mcp, dev-base, gitctl, broker, storage)"
fi

# registry_use: how full the registry's volume is. A push to a full one fails with an error that
# does not say so.
registry_use() {
    k8s_claim_use "$ns" registry registry /var/lib/registry "the cluster's image registry" \
        "a full one takes no more images. Remove those of old versions: aidc images prune --on ${AIDC_CONNECTION:-cluster}; or raise kubernetes.registry.size, then aidc k8s setup"
}
use=$(registry_use)
case "$use" in *WARNING*) err "${use#"${use%%[! ]*}"}" ;; esac

info "starting builder pod ${BUILDER} in ${ns}"
sel=$(k8s_node_selector) || exit 1
k8s_render_builder "$BUILDER" "$sel" | k8s_kubectl apply -f - >/dev/null
k8s_kubectl -n "$ns" wait --for=condition=Ready "pod/${BUILDER}" --timeout=300s >/dev/null \
    || die "builder pod did not start; see: kubectl -n ${ns} describe pod ${BUILDER}"
for _ in $(seq 60); do
    bexec docker info >/dev/null 2>&1 && break
    sleep 2
done
bexec docker info >/dev/null 2>&1 || die "Docker did not start in the builder pod"

built=0 skipped=0 storage_built=0
# The names of the cluster the digests are recorded under (its API server URL and its CA: lib.sh,
# k8s_cluster_ids); none recorded when the kubeconfig says neither.
server=$(k8s_cluster_ids)
[ -n "$server" ] || err "cannot read the API server's URL or CA from your kubeconfig: the digests of the images pushed are not recorded (aidc mcp start will not know they changed)"
while IFS='|' read -r tag context dockerfile; do
    [ -n "$tag" ] || continue
    ref="${AIDC_K8S_REGISTRY_PUSH}/${tag}"
    repo="${tag%%:*}" version="${tag##*:}"
    if [ "$FORCE" = 0 ] && bexec wget -q -O /dev/null \
            --header 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json' \
            "http://${AIDC_K8S_REGISTRY_PUSH}/v2/${repo}/manifests/${version}" 2>/dev/null; then
        info "present: ${tag}"
        skipped=$((skipped + 1))
        continue
    fi
    info "==> building ${tag}"
    dir="/build/${repo#aidc/}"
    bexec sh -c "rm -rf '${dir}' && mkdir -p '${dir}'"
    # Local caches and virtualenvs are never part of an image (each .dockerignore drops them
    # too); leaving them out of the stream saves sending them.
    # dev-base: its context with testament's newest wheel beside it, when configured.
    aidc_build_context "$tag" "$context" || die "cannot prepare the build context for ${tag}"
    tar -C "$AIDC_BUILD_CONTEXT" --exclude=.venv --exclude=__pycache__ --exclude=node_modules \
        --exclude=.pytest_cache --exclude=.mypy_cache --exclude=.ruff_cache -czf - . \
        | bexec_in tar -C "$dir" -xzf -
    [ -z "$AIDC_BUILD_STAGE" ] || rm -rf "$AIDC_BUILD_STAGE"
    build_args=()
    case "$tag" in
        aidc/dev-base:*|aidc/gitctl:*|aidc/broker:*) build_args=(--build-arg "CLAUDE_CODE_REFRESH=$(date +%s)") ;;
    esac
    # aidc's label, as every aidc build (lib/common.sh, aidc_image_label)
    bexec docker build ${build_args[@]+"${build_args[@]}"} --label "$(aidc_image_label "$tag")" -t "$ref" \
        -f "${dir}/${dockerfile#"$context"/}" "$dir" >&2 \
        || die "build failed for ${tag} (images already pushed are kept)"
    bexec docker push -q "$ref" >&2 \
        || die "push failed for ${tag} (images already pushed are kept)$(registry_use | sed 's/^ */; /')"
    # The digest it was pushed as, recorded for aidc mcp start (lib.sh, k8s_images_record_file):
    # the tag stays this version's, so the digest is what says the image changed. One that
    # cannot be read leaves no record, never an old one.
    digest=$(bexec docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" 2>/dev/null \
        | grep -F "${AIDC_K8S_REGISTRY_PUSH}/${repo}@" | head -n1 | sed 's/.*@//') || digest=""
    printf '%s' "$digest" | grep -Ex 'sha256:[0-9a-f]{64}' >/dev/null || digest=""
    if [ -z "$server" ]; then
        :
    elif [ -n "$digest" ]; then
        k8s_image_digest_set "$server" "$tag" "$digest" && info "pushed ${tag} as ${digest}" \
            || err "${tag} is pushed, but its digest is not recorded: aidc mcp start will not know it changed"
    else
        err "${tag} is pushed, but its digest could not be read: aidc mcp start will not know it changed"
        k8s_image_digest_set "$server" "$tag" "" || true
    fi
    built=$((built + 1))
    case "$tag" in aidc/storage:*) storage_built=1 ;; esac
done <<EOF
$rows
EOF

want=$(printf '%s\n' "$rows" | grep -c . || true)
if [ $((built + skipped)) -ne "$want" ]; then
    die "accounted for $((built + skipped)) of ${want} images: the build loop ended early"
fi
# The storage pod is the admin's part, as these images are, so it is moved onto this version here.
# Storage stays open or locked while it restarts, and no session notices.
case "$rows" in *aidc/storage:*)
    have=$(k8s_kubectl -n "$ns" get deployment storage --ignore-not-found -o json --request-timeout=20s) || die "cannot read the storage pod: run this again"
    if [ -n "$have" ] && { [ "$storage_built" = 1 ] || [ "$(printf '%s' "$have" | jq -r '.spec.template.spec.containers[0].image')" != "${AIDC_K8S_REGISTRY_PULL}/aidc/storage:${AIDC_VERSION_TAG}" ]; }; then
        info "putting the storage pod on this version's image"
        k8s_render_storage "$(printf '%s' "$have" | jq -c '.spec.template.spec.nodeSelector // {}')" \
            "$(printf '%s' "$have" | jq -r '.spec.template.spec.containers[0].env[] | select(.name == "AIDC_ZFS_PARENT") | .value')" \
            | k8s_kubectl apply -f - >/dev/null && k8s_kubectl -n "$ns" rollout restart deployment/storage >/dev/null \
            && k8s_kubectl -n "$ns" rollout status deployment/storage --timeout=180s >&2 \
            || die "the storage pod is not on this version yet: run this again"
    fi ;;
esac
info "built ${built}, already present ${skipped}, in ${AIDC_K8S_REGISTRY_PUSH} at ${AIDC_VERSION_TAG}"
