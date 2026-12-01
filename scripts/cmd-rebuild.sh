#!/usr/bin/env bash
# desc: Rebuild all aidc/* images at the current VERSION. Does not touch any session.
#
# Usage: aidc rebuild
#
# Iterates the canonical image inventory and runs `docker build` for each.
# Running containers reference images by content digest, not tag, so this is
# non-disruptive to anything currently running. To swap a session onto a
# freshly-rebuilt image, use `aidc upgrade <session>` afterward.

set -euo pipefail

trap '' PIPE

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_ROOT:?AIDC_ROOT not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"

if [ $# -gt 0 ]; then
    case "$1" in
        -h|--help)
            cat <<'EOF'
aidc rebuild

Rebuilds every aidc/* image at the current VERSION (squid, refresher,
policy, audit, forwarder, mcp, dev-base; gitctl where `aidc git setup`
made a git container here; broker where `aidc claude account add` set up the
Claude account broker here). Does not touch any running session. To swap a
session onto a freshly-rebuilt image afterward, use `aidc upgrade <session>`;
the git container, `aidc git setup`; the broker, `aidc claude broker start`.

No flags in v1; rebuild always builds all images.
EOF
            exit 0 ;;
        *) die "aidc rebuild takes no arguments (got: $1)" ;;
    esac
fi

require_docker   # also verifies `docker` is on PATH

info "rebuilding all aidc/* images at ${AIDC_VERSION_TAG}"

count=0
while IFS='|' read -r tag context dockerfile; do
    [ -z "$tag" ] && continue
    # The git container's image only where a Docker git container is set up (its home volume
    # exists; aidc git setup then runs the new image): building it for every Docker user would
    # cost minutes for an image nothing runs. A cluster's is built by aidc k8s build.
    case "$tag" in aidc/gitctl:*) docker volume inspect aidc-git-home >/dev/null 2>&1 || continue ;; esac
    # The Claude account broker's likewise: only where it was set up here (aidc claude account add
    # made its accounts' volume; aidc claude broker start then runs the new image). A cluster's is
    # built by aidc k8s build.
    case "$tag" in aidc/broker:*) docker volume inspect aidc-claude-accounts >/dev/null 2>&1 || continue ;; esac
    info "==> building ${tag}"
    # dev-base bakes Claude Code from Anthropic's installer; bust that one
    # layer so every rebuild fetches the current release (see Dockerfile).
    build_args=()
    case "$tag" in
        aidc/dev-base:*|aidc/gitctl:*|aidc/broker:*) build_args=(--build-arg "CLAUDE_CODE_REFRESH=$(date +%s)") ;;
    esac
    # ${arr[@]+"${arr[@]}"}: bash 3.2 (stock macOS) treats an empty array as
    # unbound under `set -u`; this idiom expands to nothing instead of dying.
    # dev-base: its context with testament's newest wheel beside it, when configured.
    aidc_build_context "$tag" "$context" || die "cannot prepare the build context for ${tag}"
    if ! docker build ${build_args[@]+"${build_args[@]}"} --label "$(aidc_image_label "$tag")" -t "$tag" -f "$dockerfile" "$AIDC_BUILD_CONTEXT"; then
        [ -z "$AIDC_BUILD_STAGE" ] || rm -rf "$AIDC_BUILD_STAGE"
        die "build failed for ${tag}; aborting rebuild (other images unchanged)"
    fi
    [ -z "$AIDC_BUILD_STAGE" ] || rm -rf "$AIDC_BUILD_STAGE"
    count=$((count + 1))
done <<EOF
$(aidc_image_inventory)
EOF

info "rebuilt ${count} images at ${AIDC_VERSION_TAG}"
