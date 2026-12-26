#!/usr/bin/env bash
# desc: Remove aidc images of other versions, on Docker or in the cluster's registry.
#
# Usage: aidc images prune [--dry-run] [--backend docker|kubernetes]
#
# Every `aidc update` builds a new set of aidc/* images and leaves the last set behind; this
# removes them, the same on both backends: every aidc image of an older version (or of no
# version), keeping this version's, a newer version's, and those of a version
# a container or pod still runs any part of. On
# Docker the images go with `docker rmi`, aidc's untagged ones (labelled) too; in the
# cluster the registry's tags and old builds are deleted, its unreferenced layers collected and
# the registry restarted (scripts/k8s/images-prune.sh). The backend is the one aidc uses by
# default (the config's top-level `backend:`, else docker), or --backend.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"
# shellcheck source=lib/update.sh
. "$AIDC_SCRIPTS/lib/update.sh"

usage() {
    cat <<'EOF'
aidc images prune [--dry-run] [--backend docker|kubernetes]

Removes aidc's images of every version older than this one (aidc help prints the version) and
of no version at all, keeping this version's, any newer version's, and those of
any version a container or pod still runs a part of (a control server starts sessions of its own
version): with Docker, the aidc/* images on this machine; in a
cluster, the aidc images in the registry `aidc k8s setup` made, where it also deletes the old
builds a rebuild under the same version left behind, frees their space and restarts the
registry. --dry-run says what would go and changes nothing.

With Docker it also removes aidc's untagged images (a rebuild under the same version, as
`aidc rebuild` or a dev-base rebuild for a new Claude Code, leaves the old one with no tag) that
no container uses, by id: they carry aidc's label (org.aidc.image). Images built before aidc
labelled them carry none and are not touched: a one-time `docker image prune` clears those
(it removes every untagged image no container uses, aidc's or not).

The backend is your default one (the config's top-level `backend:`, else docker); --backend
picks the other. The cluster's registry is shared by everyone who uses that cluster, so this
needs the cluster credentials `aidc k8s build` uses: it keeps every image of a version
anything in the cluster runs or names, and a newer version's, but another user's older version that nothing
runs goes (they rebuild it with `aidc k8s build`). If a prune fails part way, run it again: it
always finishes by collecting and restarting the registry. Last, it checks every image it kept
is whole (each manifest and layer still in the registry): one missing a part fails the prune,
naming it and the `aidc k8s build --force --only <image>` that mends it; one it could not check
fails it too, saying so (aidc k8s check says whether the registry answers).
EOF
}

case "${1:-}" in
    ""|-h|--help|help) usage; exit 0 ;;
    prune) shift ;;
    *) err "unknown images subcommand: $1"; usage >&2; exit 2 ;;
esac
DRY=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dry-run|-n) DRY=1; shift ;;
        *) die "unknown argument: $1 (see aidc images --help)" ;;
    esac
done

backend=$(aidc_default_backend) || exit 2
if [ "$backend" = kubernetes ]; then
    AIDC_IMAGES_DRY_RUN="$DRY" exec bash "$AIDC_SCRIPTS/k8s/images-prune.sh"
fi

: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
require_docker
# The images any container uses, running or stopped, by id (a stopped one is started again by
# aidc restart, and docker would refuse to remove its image anyway).
in_use=""
# ... and their versions, by the name each container was made from (an image rebuilt under the same
# version leaves the one it runs with no tag, and versions can share an image): the MCP server starts
# sessions of its own version, whose images are needed while no session runs.
versions=" "
for c in $(docker ps -aq); do
    in_use="${in_use} $(docker inspect --format '{{.Image}}' "$c" 2>/dev/null || true)"
    name=$(docker inspect --format '{{.Config.Image}}' "$c" 2>/dev/null || true)
    case "$name" in aidc/*:*) versions="${versions}${name##*:} " ;; esac
done
removed=0 kept=0 failed=0
while IFS='|' read -r repo tag id; do
    case "$repo" in aidc/*) : ;; *) continue ;; esac
    case "$tag" in "$AIDC_VERSION_TAG"|"<none>"|"") continue ;; esac
    if aidc_newer_version_tag "$tag"; then
        printf '  keep    %s:%s (newer than this aidc, %s)\n' "$repo" "$tag" "$AIDC_VERSION_TAG"
        kept=$((kept + 1)); continue
    fi
    case " ${in_use} " in
        *" ${id} "*) printf '  keep    %s:%s (a container uses it)\n' "$repo" "$tag"; kept=$((kept + 1)); continue ;;
    esac
    case "$versions" in
        *" ${tag} "*) printf '  keep    %s:%s (a container runs another part of %s)\n' "$repo" "$tag" "$tag"; kept=$((kept + 1)); continue ;;
    esac
    if [ "$DRY" = 1 ]; then
        printf '  remove  %s:%s\n' "$repo" "$tag"; removed=$((removed + 1)); continue
    fi
    if docker rmi "${repo}:${tag}" >/dev/null 2>&1; then
        printf '  removed %s:%s\n' "$repo" "$tag"; removed=$((removed + 1))
    else
        printf '  failed  %s:%s (docker rmi refused it)\n' "$repo" "$tag"; failed=$((failed + 1))
    fi
done < <(docker images --no-trunc --format '{{.Repository}}|{{.Tag}}|{{.ID}}')

# aidc's own untagged images: a rebuild under the same version (aidc rebuild, a dev-base rebuild
# for a new Claude Code) leaves the old image with no tag. aidc's builds label every image
# (lib/common.sh, AIDC_IMAGE_LABEL_KEY), so one is known as aidc's though it has no aidc/ name;
# it goes by its id unless a container uses it or it still has a tag (docker lists an image once
# per tag, so any row of its id with a tag keeps it). Images built before the label carry none: a
# one-time `docker image prune` clears those (aidc images --help).
tagged=" " untagged=""
while IFS='|' read -r repo tag id; do
    [ -n "$id" ] || continue
    case "$tag" in
        "<none>"|"") case "$untagged" in *" ${id} "*) ;; *) untagged="${untagged} ${id} " ;; esac ;;
        *) tagged="${tagged}${id} " ;;
    esac
done < <(docker images --no-trunc --filter "label=${AIDC_IMAGE_LABEL_KEY}" --format '{{.Repository}}|{{.Tag}}|{{.ID}}')
for id in $untagged; do
    short="${id#sha256:}"; short="${short:0:12}"
    case "$tagged" in *" ${id} "*) continue ;; esac
    case " ${in_use} " in
        *" ${id} "*) printf '  keep    <none> %s (untagged; a container uses it)\n' "$short"; kept=$((kept + 1)); continue ;;
    esac
    if [ "$DRY" = 1 ]; then
        printf '  remove  <none> %s (untagged, built by aidc)\n' "$short"; removed=$((removed + 1)); continue
    fi
    if docker rmi "$id" >/dev/null 2>&1; then
        printf '  removed <none> %s (untagged, built by aidc)\n' "$short"; removed=$((removed + 1))
    else
        printf '  failed  <none> %s (docker rmi refused it)\n' "$short"; failed=$((failed + 1))
    fi
done

if [ "$DRY" = 1 ]; then
    printf 'would remove %d image(s); keeping %s and %d other(s) (in use or newer) (--dry-run: nothing changed)\n' \
        "$removed" "$AIDC_VERSION_TAG" "$kept"
else
    printf 'removed %d image(s); kept %s and %d other(s) (in use or newer)\n' "$removed" "$AIDC_VERSION_TAG" "$kept"
fi
if [ "$failed" -gt 0 ]; then
    err "${failed} image(s) could not be removed (docker rmi refused them; see above)"
    exit 1
fi
