#!/usr/bin/env bash
# aidc images prune on a cluster: remove the aidc images of other versions from the
# registry `aidc k8s setup` made (cmd-images.sh is the front end, and its --help the contract).
#
# Kept: every tag of this aidc version (the CLI running prune), every tag of a newer version (an
# admin with an older CLI must not remove a newer release's images), and every tag any pod,
# deployment, statefulset, daemonset, job or cronjob in any namespace names, with every other
# aidc image of the same version: a user's control server starts sessions of its own version, so
# the session images are needed while no session runs (the registry is the cluster's, shared by
# every user: another user's older version goes once nothing runs any of it). With each kept tag, everything its manifest lists: an aidc image is an OCI index
# whose platform manifests and attestations carry no tag of their own, so removing "untagged"
# manifests blindly would break the kept image. Everything else under aidc/ goes: the other
# tags, and the untagged builds a rebuild under the same tag left behind.
#
# How: in the registry pod, the tag and revision links are removed (what the registry's own
# DELETE does), `registry garbage-collect` frees the layers nothing references, and the registry
# is restarted, because it keeps an in-memory record of the layers it has and could otherwise
# tell a later push that a deleted layer is still there (the push would skip it and the image
# would be missing a layer). The collection and the restart run on every prune, even with
# nothing left to remove, so running it again finishes one that failed after removing links.
# Refused while a build runs (`aidc k8s build`'s builder pod), which could push a layer the
# collection then deletes, and when it cannot tell whether one does.
# Last, every kept image is checked whole in the registry (each manifest by its file and link, each
# layer by its file): one missing a part, or one that could not be checked, fails the prune, after
# it has done and said everything else.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=../lib/update.sh
. "$AIDC_SCRIPTS/lib/update.sh"

DRY="${AIDC_IMAGES_DRY_RUN:-0}"
ROOT=/var/lib/registry
REPOS="${ROOT}/docker/registry/v2/repositories"

k8s_as_admin
k8s_require || exit 1
ns=$(k8s_system_ns)
# The registry is the cluster admin's: a user's kubeconfig can neither see it nor run anything in
# its namespace, and has nothing of its own there to prune.
if k8s_is_cluster_user; then
    info "your kubeconfig is a cluster user's: the cluster's registry is its admin's to prune (aidc images prune with the admin's login: kubernetes.admin_kubeconfig, where this machine has one); nothing of yours is in it, so nothing was removed"
    exit 0
fi
pod=$(k8s_kubectl -n "$ns" get pods -l app=registry -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
[ -n "$pod" ] || die "no registry in ${ns}: run \`aidc k8s setup\` first"
pods=$(k8s_kubectl -n "$ns" get pods -o name 2>/dev/null) \
    || die "could not ask ${ns} whether an image build is running; nothing was removed"
if printf '%s\n' "$pods" | grep '^pod/builder-' >/dev/null; then
    die "an image build is running in ${ns} (aidc k8s build); prune when it has finished"
fi
rexec() { k8s_kubectl -n "$ns" exec "$pod" -- "$@" </dev/null; }

# The aidc images anything in the cluster names, as aidc/<name>:<tag> lines.
in_use=$(k8s_kubectl get pods,deployments,statefulsets,daemonsets,jobs,cronjobs -A \
        -o jsonpath='{..image}' 2>/dev/null | tr ' ' '\n' \
        | sed -n 's|^.*/\(aidc/[a-z0-9._-]*\):\([A-Za-z0-9._-]*\)$|\1:\2|p' | sort -u) \
    || die "could not read which images the cluster's workloads use"

# The registry's aidc repositories: `T <repo> <tag> <digest>` per tag, `R <repo> <digest>` per
# stored manifest. A manifest is stored while its revision folder holds a link: the registry's
# own delete removes the link and leaves the folder, so a folder alone is not a build.
# shellcheck disable=SC2016  # expanded by the registry pod's shell
listing=$(rexec sh -c '
    cd "$1" 2>/dev/null || exit 0
    for r in aidc/*; do
        [ -d "$r/_manifests" ] || continue
        for t in "$r"/_manifests/tags/*; do
            [ -f "$t/current/link" ] && echo "T $r ${t##*/} $(cat "$t/current/link")"
        done
        for v in "$r"/_manifests/revisions/sha256/*; do
            [ -f "$v/link" ] && echo "R $r sha256:${v##*/}"
        done
    done
    exit 0' sh "$REPOS") || die "could not list the registry's images (kubectl exec into ${pod})"

valid_repo() { printf '%s' "$1" | grep -E '^aidc/[a-z0-9._-]+$' >/dev/null; }
valid_tag() { printf '%s' "$1" | grep -E '^[A-Za-z0-9._-]+$' >/dev/null; }
valid_digest() { printf '%s' "$1" | grep -E '^sha256:[0-9a-f]{64}$' >/dev/null; }

# Kept tags and their manifests' digests, then what each kept manifest lists.
keep="" remove_paths="" n_tags=0 n_builds=0
while read -r kind repo tag digest; do
    [ "$kind" = T ] || continue
    if ! { valid_repo "$repo" && valid_tag "$tag" && valid_digest "$digest"; }; then continue; fi
    if [ "$tag" = "$AIDC_VERSION_TAG" ]; then
        keep="${keep} ${repo}@${digest}"
    elif aidc_newer_version_tag "$tag"; then
        keep="${keep} ${repo}@${digest}"
        printf '  keep    %s:%s (newer than this aidc, %s)\n' "$repo" "$tag" "$AIDC_VERSION_TAG"
    elif printf '%s\n' "$in_use" | grep -xF "${repo}:${tag}" >/dev/null; then
        keep="${keep} ${repo}@${digest}"
        printf '  keep    %s:%s (a workload in the cluster uses it)\n' "$repo" "$tag"
    elif printf '%s\n' "$in_use" | sed 's/^[^:]*://' | grep -xF "$tag" >/dev/null; then
        keep="${keep} ${repo}@${digest}"
        printf '  keep    %s:%s (the cluster runs parts of %s, which start others of it)\n' "$repo" "$tag" "$tag"
    else
        remove_paths="${remove_paths} ${repo}/_manifests/tags/${tag}"
        printf '  %s %s:%s\n' "$([ "$DRY" = 1 ] && echo 'remove ' || echo 'removing')" "$repo" "$tag"
        n_tags=$((n_tags + 1))
    fi
done <<EOF
$listing
EOF
blobs=""
for k in $keep; do
    h="${k##*@sha256:}"
    blobs="${blobs} ${ROOT}/docker/registry/v2/blobs/sha256/${h:0:2}/${h}/data"
done
if [ -n "$blobs" ]; then
    # shellcheck disable=SC2016,SC2086  # the pod's shell; one path per word
    listed=$(rexec sh -c 'for f; do grep -o "sha256:[0-9a-f]\{64\}" "$f" 2>/dev/null; done; true' sh $blobs) \
        || die "could not read the kept images' manifests"
else
    listed=""
fi
while read -r kind repo digest _; do
    [ "$kind" = R ] || continue
    if ! { valid_repo "$repo" && valid_digest "$digest"; }; then continue; fi
    case " ${keep} " in *" ${repo}@${digest} "*) continue ;; esac
    if printf '%s\n' "$listed" | grep -xF "$digest" >/dev/null; then continue; fi
    remove_paths="${remove_paths} ${repo}/_manifests/revisions/sha256/${digest#sha256:}"
    n_builds=$((n_builds + 1))
done <<EOF
$listing
EOF

if [ "$DRY" = 1 ]; then
    printf 'would remove %d tag(s) and %d untagged build(s) from the registry in %s, keeping %s and what the cluster uses (--dry-run: nothing changed)\n' \
        "$n_tags" "$n_builds" "$ns" "$AIDC_VERSION_TAG"
    exit 0
fi
before=$(rexec du -sh "$ROOT" 2>/dev/null | cut -f1 || true)
if [ -n "$remove_paths" ]; then
    # shellcheck disable=SC2016,SC2086  # the pod's shell; one path per word
    rexec sh -c 'cd "$1" || exit 1; shift; for p; do rm -rf -- "$p" || exit 1; done' sh "$REPOS" $remove_paths \
        || die "could not remove the old images' links in ${pod}; run \`aidc images prune --on ${AIDC_CONNECTION:-cluster}\` again before the next build"
fi
rexec registry garbage-collect /etc/distribution/config.yml >/dev/null 2>&1 \
    || die "the registry's garbage collection failed; run \`aidc images prune --on ${AIDC_CONNECTION:-cluster}\` again before the next build (it collects and restarts the registry even when nothing is left to remove)"
if ! { k8s_kubectl -n "$ns" rollout restart deployment registry >/dev/null \
        && k8s_kubectl -n "$ns" rollout status deployment registry --timeout=180s >/dev/null; }; then
    die "could not restart the registry in ${ns} after collecting; restart it before the next build (kubectl -n ${ns} rollout restart deployment registry)"
fi
pod=$(k8s_kubectl -n "$ns" get pods -l app=registry -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
after=""
[ -z "$pod" ] || after=$(rexec du -sh "$ROOT" 2>/dev/null | cut -f1 || true)

# This machine's record of the digests it pushed to this cluster keeps only the images the
# registry still holds under a kept version (other clusters' lines are left alone).
rec=$(k8s_images_record_file)
ids=$(k8s_cluster_ids)
if [ -f "$rec" ] && [ -n "$ids" ]; then
    printf '%s\n' "$ids" > "${rec}.ids"
    printf '%s\n' "$remove_paths" | tr ' ' '\n' \
        | sed -n 's|^\(aidc/[^/]*\)/_manifests/tags/\(.*\)$|\1:\2|p' > "${rec}.gone"
    # Three files in order: the cluster's names, the removed images, the record (FNR == 1 starts
    # each, counted by hand: FILENAME and ARGIND differ between awks).
    # Only when a tag went: an empty file starts no FNR == 1, and the count would be off.
    if [ -s "${rec}.gone" ]; then
        awk 'FNR == 1 { f++ } f == 1 { if ($1 != "") id[$1] = 1; next }
             f == 2 { g[$1] = 1; next }
             !(($1 in id) && ($2 in g))' "${rec}.ids" "${rec}.gone" "$rec" > "${rec}.tmp" \
            && mv -f "${rec}.tmp" "$rec"
    fi
    rm -f "${rec}.ids" "${rec}.gone" "${rec}.tmp"
fi

if [ -z "$remove_paths" ]; then
    printf 'nothing to remove: the registry in %s holds only %s, newer versions and what the cluster uses; collected and restarted it (%s)\n' \
        "$ns" "$AIDC_VERSION_TAG" "${after:-?}"
else
    printf 'removed %d tag(s) and %d untagged build(s) from the registry in %s; it holds %s now (was %s) and was restarted\n' \
        "$n_tags" "$n_builds" "$ns" "${after:-?}" "${before:-?}"
fi

# Last, every kept image whole: each kept tag's manifest, and everything it lists, still stored.
# Found 2026-12-04: after a prune, beta.14's squid and broker indexes each listed a platform
# manifest the registry no longer had, and the cluster could not pull them; the cause is not
# known yet. A kept image missing a part is said here, with what is missing and the build that
# mends it, not left for a session's pull to find; one that could not be checked is said too,
# never taken for whole or for broken. After the record and the summary, so a failure here
# leaves nothing of this run undone.
broken="" unchecked=""
for k in $keep; do
    repo="${k%@*}" h="${k##*@sha256:}"
    if [ -z "$pod" ]; then unchecked="${unchecked} ${repo#aidc/}"; continue; fi
    # A kept tag names an index (platform manifests and attestations, each a manifest of the
    # repository) or an image manifest (config and layers, blobs). Each manifest's own file and
    # link, and each blob's file, must be there; only manifests are read, never a layer. The pod
    # prints "checked" last, so an exec that failed is told from an image with nothing missing.
    # shellcheck disable=SC2016  # the pod's shell
    if ! out=$(rexec sh -c '
            b="$1/docker/registry/v2/blobs/sha256" rev="$1/docker/registry/v2/repositories/$2/_manifests/revisions/sha256"
            blob() { echo "$b/$(echo "$1" | cut -c1-2)/$1/data"; }
            # manifest <hex>: its file and link, then what it lists: manifests the same way, blobs by file
            manifest() {
                f=$(blob "$1")
                [ -f "$f" ] && [ -f "$rev/$1/link" ] || { echo "missing sha256:$1"; return; }
                if grep -q "\"manifests\"" "$f"; then
                    for d in $(grep -o "sha256:[0-9a-f]\{64\}" "$f"); do manifest "${d#sha256:}"; done
                else
                    for d in $(grep -o "sha256:[0-9a-f]\{64\}" "$f"); do [ -f "$(blob "${d#sha256:}")" ] || echo "missing $d"; done
                fi
            }
            manifest "$3"
            echo checked' sh "$ROOT" "$repo" "$h" 2>/dev/null) || ! printf '%s\n' "$out" | grep -x checked >/dev/null; then
        unchecked="${unchecked} ${repo#aidc/}"
        continue
    fi
    if printf '%s\n' "$out" | grep '^missing ' >/dev/null; then
        broken="${broken} ${repo#aidc/}"
        err "${repo} at ${k##*@}: missing in the registry: $(printf '%s\n' "$out" | sed -n 's/^missing sha256:\(.\{12\}\).*/\1/p' | paste -sd' ' -)"
    fi
done
fail=0
if [ -n "$broken" ]; then
    roles=$(printf '%s\n' $broken | sort -u | paste -sd' ' -)
    err "after the prune, these kept images are missing parts in the registry: ${roles}; the cluster cannot pull them"
    for r in $roles; do err "  mend: aidc k8s build --force --only ${r}"; done
    fail=1
fi
if [ -n "$unchecked" ]; then
    err "could not check that these kept images are whole: $(printf '%s\n' $unchecked | sort -u | paste -sd' ' -) (the registry pod in ${ns} did not answer: aidc k8s check, then run the prune again)"
    fail=1
fi
exit "$fail"
