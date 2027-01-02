#!/usr/bin/env bash
# aidc common library -- sourced by the dispatcher and every subcommand.
#
# Bash 3.2 compatible. No `mapfile`, no `declare -A`, no `${var,,}`-style
# case modification. macOS still ships bash 3.2 by default.
#
# Provides:
#   err / die / info        -- stderr logging helpers
#   validate_session_name   -- regex gate for Docker resource names
#   is_wsl2                 -- WSL2 detection
#   translate_wsl_path      -- C:\foo  ->  /mnt/c/foo  (under WSL2)
#   compose_project_name    -- session  ->  aidc-<session>
#   container_name          -- (session, role) -> aidc-<session>-<role>
#   session_exists          -- presence check via Docker label
#   realpath_portable       -- macOS-safe realpath
#   aidc_scratchpad_mount   -- compose line bridging Claude's scratchpad dir

# ---- stderr logging ----------------------------------------------------------

err()  { printf '[aidc] error: %s\n' "$*" >&2; }
info() { printf '[aidc] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# The line a dev container's (or dev pod's) user-main logs once tmux and Claude are up
# (.devcontainer/user-main.sh: its log prefix plus "ready"). Every wait for a ready session
# (Docker's wait_for_dev_ready; Kubernetes' create, restart and upgrade) looks for this, so a
# reworded log line fails in one place (tests/unit/test-dev-ready.sh checks the producer).
# shellcheck disable=SC2034  # read by scripts/k8s/lib.sh
AIDC_DEV_READY_MARKER='[aidc-user-main] ready'

# ---- session name validation -------------------------------------------------
#
# Session names are interpolated into Docker container names, volume names,
# and network names. Restrict to a conservative subset to avoid breaking
# Docker's own resource-name rules.

# The one rule for a session name: validate_session_name dies by it, and session_name_ok (which
# never dies) lets scripts/k8s/session-where.sh say "no such session" for a name no session can
# have without asking the cluster.
AIDC_SESSION_NAME_RE='^[a-z0-9][a-z0-9-]{0,30}$'

# session_name_ok <name>: 0 when <name> is a valid session name. Prints nothing.
session_name_ok() {
    [ -n "${1:-}" ] && printf '%s' "$1" | grep -E "$AIDC_SESSION_NAME_RE" >/dev/null
}

validate_session_name() {
    local name="${1:-}"
    if [ -z "$name" ]; then
        die "validation: session name is required (got empty string)"
    fi
    if ! session_name_ok "$name"; then
        die "validation: invalid session name '$name' (must match ${AIDC_SESSION_NAME_RE})"
    fi
}

# ---- WSL2 detection ----------------------------------------------------------

is_wsl2() {
    [ -f /proc/sys/kernel/osrelease ] && \
        grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease
}

# Translate a Windows-style host path (e.g. C:\Users\Pace\code\proj) into
# the WSL2 mount-point form (/mnt/c/Users/Pace/code/proj). On non-WSL2 hosts
# the path is returned unchanged.
translate_wsl_path() {
    local p="${1:-}"
    if ! is_wsl2; then
        printf '%s' "$p"
        return 0
    fi
    case "$p" in
        [A-Za-z]:\\*|[A-Za-z]:/*)
            local drive rest
            drive="$(printf '%s' "$p" | cut -c1 | tr '[:upper:]' '[:lower:]')"
            rest="$(printf '%s' "$p" | cut -c4- | tr '\\' '/')"
            printf '/mnt/%s/%s' "$drive" "$rest"
            ;;
        *)
            printf '%s' "$p"
            ;;
    esac
}

# ---- Docker resource naming --------------------------------------------------

compose_project_name() { printf 'aidc-%s' "$1"; }
container_name()       { printf 'aidc-%s-%s' "$1" "$2"; }

# Return 0 iff any container exists (running or not) for this session.
# Use `docker ps -a` because a paused/stopped session must still be considered
# present -- `aidc create my-feature` over the top of one must fail loudly.
#
# Two probes:
#   1. Label `aidc.session=<name>` (preferred; applied by cmd-create when yq
#      is available to splice labels into the rendered compose).
#   2. Container name pattern `aidc-<name>-dev` (always present because
#      compose.yaml.template hard-codes container_name).
session_exists() {
    local name="$1"
    if [ -n "$(docker ps -a --filter "label=aidc.session=${name}" -q 2>/dev/null)" ]; then
        return 0
    fi
    docker inspect "aidc-${name}-dev" >/dev/null 2>&1
}

# docker_has_dev_container <name>: true when this machine's Docker holds session <name>'s dev
# container. False, never an error, where there is no docker (a cluster-only machine).
docker_has_dev_container() {
    command -v docker >/dev/null 2>&1 || return 1
    [ -n "$(docker ps -a --filter "name=^aidc-${1}-dev\$" -q 2>/dev/null)" ]
}

# aidc_local_ipv4s: this machine's IPv4 addresses, one a line ("" when it cannot tell). macOS
# is asked with its own ifconfig (a Homebrew `ip` there is a shim that prints otherwise); other
# systems with iproute2's ip, else ifconfig.
aidc_local_ipv4s() {
    if [ "$(uname -s 2>/dev/null)" != Darwin ] && command -v ip >/dev/null 2>&1; then
        ip -4 -o addr show 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }'
    elif command -v ifconfig >/dev/null 2>&1; then
        ifconfig 2>/dev/null | awk '$1 == "inet" { sub(/^addr:/, "", $2); print $2 }'
    fi
    return 0
}

# aidc_docker_side_ip <ipv4>: where a Docker session's relay reaches <ipv4>: itself, or for a
# loopback address (a name for this machine in /etc/hosts, as 127.0.1.1 is on Debian and Ubuntu)
# this machine's own outbound address, since from the relay loopback is the relay itself. Sets
# AIDC_DOCKER_SIDE_IP, and AIDC_DOCKER_SIDE=moved when it moved it ("" otherwise). Never in $( ):
# the results are variables.
# shellcheck disable=SC2034  # AIDC_DOCKER_SIDE and _IP are results, read by the caller
aidc_docker_side_ip() {
    local src
    AIDC_DOCKER_SIDE="" AIDC_DOCKER_SIDE_IP="$1"
    case "$1" in
        127.*)
            src=$(aidc_route_src 9.9.9.9)
            case "$src" in
                ''|127.*) ;;
                *) AIDC_DOCKER_SIDE=moved; AIDC_DOCKER_SIDE_IP="$src" ;;
            esac ;;
    esac
    return 0
}

# aidc_route_src <ipv4>: the address this machine sends from to reach <ipv4> ("" when it cannot
# tell), the one the other end sees and can answer. Chosen as aidc_local_ipv4s chooses.
aidc_route_src() {
    local ifc
    if [ "$(uname -s 2>/dev/null)" != Darwin ] && command -v ip >/dev/null 2>&1; then
        ip -4 route get "$1" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1
    elif command -v route >/dev/null 2>&1; then
        ifc=$(route -n get "$1" 2>/dev/null | awk '$1 == "interface:" { print $2 }')
        [ -z "$ifc" ] || ipconfig getifaddr "$ifc" 2>/dev/null
    fi
    return 0
}

# ---- portable realpath -------------------------------------------------------
#
# macOS doesn't have GNU `realpath` by default; `readlink -f` is also a
# GNU-ism. Try python3 first (handles symlinks), then fall back to a
# cd-and-pwd pair, which handles the common case of "this exists, resolve
# its parent and append".

realpath_portable() {
    local p="${1:-}"
    if [ -z "$p" ]; then
        return 1
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$p" 2>/dev/null && return 0
    fi
    if [ -d "$p" ]; then
        (cd "$p" && pwd -P)
    elif [ -e "$p" ]; then
        local d b
        d=$(dirname "$p")
        b=$(basename "$p")
        (cd "$d" && printf '%s/%s\n' "$(pwd -P)" "$b")
    else
        # Non-existent path: best-effort.
        case "$p" in
            /*) printf '%s\n' "$p" ;;
            *)  printf '%s/%s\n' "$(pwd -P)" "$p" ;;
        esac
    fi
}

# ---- timestamp helper --------------------------------------------------------

aidc_timestamp() { date -u +%Y%m%dT%H%M%SZ; }

# ---- Claude scratchpad bridge ------------------------------------------------
#
# Claude Code keeps per-session working files -- scratchpad/ and tasks/ -- under
# /tmp/claude-<uid>/<encoded-cwd>/<session-id>/. That is derived from the uid
# Claude runs as and the directory it was launched in, so the container and the
# host agree on it only because two other things already line up: the workspace
# is bind-mounted at its own host path, and tmux starts Claude in REPO_PATH.
# <encoded-cwd> is therefore the same string the memory bridge uses, which is
# why both mounts take ENCODED_REPO.
#
# The dev container's `vscode` user is pinned to this uid (.devcontainer/
# Dockerfile), which is what lets a host-owned scratchpad dir be written from
# inside the container.
AIDC_CONTAINER_UID=1000

# Host-side scratchpad dir for one repo: (uid, encoded-repo).
aidc_scratchpad_host_dir() {
    printf '/tmp/claude-%s/%s' "$1" "$2"
}

# Compose volume line bridging that dir into the container: (uid, encoded-repo).
#
# Only this repo's subdirectory is bridged, never the whole /tmp/claude-<uid>
# root -- the root holds every other project's scratchpad plus harness scratch,
# and exposing all of it to the sandbox is the same mistake as sharing the whole
# ~/.claude.
#
# Emits nothing and returns 1 when the host uid differs from the container's:
# the host dirs are mode 0700, so the mount would land unwritable and Claude
# could not create its own scratchpad. Not bridging degrades; bridging wrong
# breaks.
aidc_scratchpad_mount() {
    local host_uid="$1" encoded_repo="$2"
    [ "$host_uid" = "$AIDC_CONTAINER_UID" ] || return 1
    printf -- '- %s:%s:rw' \
        "$(aidc_scratchpad_host_dir "$host_uid" "$encoded_repo")" \
        "$(aidc_scratchpad_host_dir "$AIDC_CONTAINER_UID" "$encoded_repo")"
}

# Create the host scratchpad dir and its root at 0700: (dir).
#
# Returns 1 instead of creating anything when the path cannot be claimed
# safely. Both levels sit under /tmp, which is world-writable and sticky, so
# either one may already exist as another user's directory -- or as a symlink
# someone planted -- and `mkdir -p`/`chmod` would follow it. Refusing there
# costs a session its scratchpad bridge; chmod'ing through it would hand a
# stranger's directory the 0700 treatment, or retarget it entirely.
#
# Every failure is a refusal, never an abort: callers run under `set -e`, and
# an optional convenience must not be able to take `aidc create` down with it.
# The container entrypoint's half of this bridge is non-fatal for the same
# reason.
aidc_scratchpad_prepare_host_dir() {
    local dir="$1" root p
    root=$(dirname "$dir")
    for p in "$root" "$dir"; do
        # -O is "owned by the effective uid"; the -e guard lets a path that
        # does not exist yet through to mkdir.
        if [ -L "$p" ] || { [ -e "$p" ] && [ ! -O "$p" ]; }; then
            return 1
        fi
    done
    mkdir -p "$dir" 2>/dev/null || return 1
    chmod 0700 "$root" "$dir" 2>/dev/null || return 1
}

# ---- dependency check --------------------------------------------------------
#
# Run on demand from subcommands that need Docker. The dispatcher itself
# stays cheap so `aidc help` works on a fresh checkout.

require_docker() {
    command -v docker >/dev/null 2>&1 || die "docker not found on PATH"
    docker info >/dev/null 2>&1 || die "docker daemon not reachable (is it running?)"
}

require_cmd() {
    local missing=""
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
    done
    if [ -n "$missing" ]; then
        die "required commands missing:${missing}"
    fi
}

# ---- aidc image inventory ----------------------------------------------------
#
# Single source of truth for the aidc/* images. Emits lines of:
#   <image-tag>|<build-context-dir>|<dockerfile-path>
#
# Order matters: small images first (fail-fast on the cheap ones), dev-base
# the slowest. broker (the user's Claude account broker) is built by `aidc k8s build` for a
# cluster, and on Docker by `aidc claude account add|broker start` when missing; `aidc rebuild`
# builds it only where the broker is set up here (its accounts' volume exists). gitctl (the git container) is built by `aidc k8s build` for a
# cluster, and on Docker by `aidc git start` when missing; `aidc rebuild` builds it
# only where a Docker git container is set up. Used by:
#   - cmd-rebuild.sh (iterates every Docker row; force rebuild of each)
#   - k8s/k8s-build.sh (builds every row in the cluster)
#   - ensure_image() below (looks up one row by role, build-if-missing)
#
# Requires AIDC_ROOT and AIDC_VERSION_TAG to be set in env. The dispatcher
# exports both; subcommands sourcing this lib see them.
aidc_image_inventory() {
    : "${AIDC_ROOT:?AIDC_ROOT not set}"
    : "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
    cat <<EOF
aidc/squid:${AIDC_VERSION_TAG}|${AIDC_ROOT}/proxy/squid|${AIDC_ROOT}/proxy/squid/Dockerfile
aidc/refresher:${AIDC_VERSION_TAG}|${AIDC_ROOT}/proxy/refresher|${AIDC_ROOT}/proxy/refresher/Dockerfile
aidc/policy:${AIDC_VERSION_TAG}|${AIDC_ROOT}/proxy/policy|${AIDC_ROOT}/proxy/policy/Dockerfile
aidc/audit:${AIDC_VERSION_TAG}|${AIDC_ROOT}/proxy/audit|${AIDC_ROOT}/proxy/audit/Dockerfile
aidc/forwarder:${AIDC_VERSION_TAG}|${AIDC_ROOT}/proxy/forwarder|${AIDC_ROOT}/proxy/forwarder/Dockerfile
aidc/mcp:${AIDC_VERSION_TAG}|${AIDC_ROOT}/mcp|${AIDC_ROOT}/mcp/Dockerfile
aidc/dev-base:${AIDC_VERSION_TAG}|${AIDC_ROOT}/.devcontainer|${AIDC_ROOT}/.devcontainer/Dockerfile
aidc/gitctl:${AIDC_VERSION_TAG}|${AIDC_ROOT}/gitctl|${AIDC_ROOT}/gitctl/Dockerfile
aidc/broker:${AIDC_VERSION_TAG}|${AIDC_ROOT}/broker|${AIDC_ROOT}/broker/Dockerfile
EOF
}

# aidc_cluster_image_inventory: the same rows with the images only a cluster runs (the storage
# node's pod, storage/zfs-keys.sh), which no Docker machine builds.
aidc_cluster_image_inventory() {
    aidc_image_inventory
    echo "aidc/storage:${AIDC_VERSION_TAG}|${AIDC_ROOT}/storage|${AIDC_ROOT}/storage/Dockerfile"
}

# The label every aidc image build gives the image (aidc rebuild, ensure_image, aidc k8s build):
# org.aidc.image=<role> (squid, mcp, dev-base, ...). A rebuild under the same version leaves the
# old image untagged, and the label is how `aidc images prune` tells such an image is aidc's.
AIDC_IMAGE_LABEL_KEY=org.aidc.image

# aidc_image_label <tag>: the label for aidc/<role>:<version>, as `docker build --label` takes it.
aidc_image_label() {
    local role="${1#aidc/}"
    printf '%s=%s' "$AIDC_IMAGE_LABEL_KEY" "${role%%:*}"
}

# aidc_build_context <tag> <context>: the folder to build <tag> from, in AIDC_BUILD_CONTEXT, and
# a folder for the caller to remove when the build is done, in AIDC_BUILD_STAGE ("" for none).
# dev-base builds from a copy of its context with testament's newest wheel beside it when the
# config names testament's repo (lib/testament.sh: optional, never fails a build); gitctl from a
# copy of its context with the scripts it shares with the sessions' image beside it
# (AIDC_GITCTL_SHARED, from .devcontainer/), so the git agent runs the one copy every session
# runs, never a second one kept in the tree; mcp from a copy of its context with the CLI
# (scripts/, VERSION and AIDC_MCP_SHARED) beside it as aidc/; every other image from its own
# context. One rule for every builder: aidc rebuild, ensure_image and
# aidc k8s build. Returns 1 only when the copy could not be made.
# The scripts the git image takes from .devcontainer/, the sessions' own (gitctl/Dockerfile
# copies each from its staged context): the Claude Code hook writer, the gh stand-in that
# writes requests, and the transcript copy-forward. AIDC_GITCTL_SHARED_LIB: the ones it takes
# from scripts/lib/, the CLI's: the writer of Claude's first-launch keys (git-claude.sh).
AIDC_GITCTL_SHARED="hook-event.sh gh-standin.sh transcript-mirror.sh claude-usage.sh"
AIDC_GITCTL_SHARED_LIB="claude-state.sh"
# AIDC_MCP_SHARED: the scripts the CLI reads from .devcontainer/ on the cluster (aidc create's
# session-create.sh), at the same place in the mcp image, where the CLI is all there is of aidc.
AIDC_MCP_SHARED="claude-state-install.sh claude-lease.sh messaging.txt"
aidc_build_context() {
    local lib
    AIDC_BUILD_CONTEXT="$2" AIDC_BUILD_STAGE=""
    case "$1" in
        aidc/dev-base:*) ;;
        aidc/gitctl:*)
            local shared ok=1
            AIDC_BUILD_STAGE=$(mktemp -d) || return 1
            cp -a "$2" "${AIDC_BUILD_STAGE}/context" || ok=0
            for shared in $AIDC_GITCTL_SHARED; do
                [ "$ok" = 1 ] || break
                cp "$2/../.devcontainer/${shared}" "${AIDC_BUILD_STAGE}/context/${shared}" || ok=0
            done
            for shared in $AIDC_GITCTL_SHARED_LIB; do
                [ "$ok" = 1 ] || break
                cp "$2/../scripts/lib/${shared}" "${AIDC_BUILD_STAGE}/context/${shared}" || ok=0
            done
            if [ "$ok" != 1 ]; then
                echo "cannot stage the gitctl build context with the sessions' scripts" >&2
                rm -rf "$AIDC_BUILD_STAGE"; AIDC_BUILD_STAGE=""
                return 1
            fi
            AIDC_BUILD_CONTEXT="${AIDC_BUILD_STAGE}/context"
            return 0 ;;
        aidc/mcp:*)
            # The CLI, which the server runs in the cluster (MCP-13): the scripts, the version
            # the dispatcher reads and the .devcontainer/ scripts the CLI reads, beside the
            # server's own context as aidc/. Only what the image takes is copied (not a local
            # .venv).
            local f ok=1
            AIDC_BUILD_STAGE=$(mktemp -d) || return 1
            mkdir -p "${AIDC_BUILD_STAGE}/context/aidc/.devcontainer" || ok=0
            for f in Dockerfile .dockerignore pyproject.toml uv.lock src; do
                [ "$ok" = 1 ] || break
                cp -a "$2/$f" "${AIDC_BUILD_STAGE}/context/$f" || ok=0
            done
            [ "$ok" = 1 ] && { cp -a "$2/../scripts" "${AIDC_BUILD_STAGE}/context/aidc/scripts" || ok=0; }
            [ "$ok" = 1 ] && { cp "$2/../VERSION" "${AIDC_BUILD_STAGE}/context/aidc/VERSION" || ok=0; }
            for f in $AIDC_MCP_SHARED; do
                [ "$ok" = 1 ] || break
                cp "$2/../.devcontainer/$f" "${AIDC_BUILD_STAGE}/context/aidc/.devcontainer/$f" || ok=0
            done
            if [ "$ok" != 1 ]; then
                echo "cannot stage the mcp build context with the aidc CLI" >&2
                rm -rf "$AIDC_BUILD_STAGE"; AIDC_BUILD_STAGE=""
                return 1
            fi
            AIDC_BUILD_CONTEXT="${AIDC_BUILD_STAGE}/context"
            return 0 ;;
        *) return 0 ;;
    esac
    lib="$(dirname "${BASH_SOURCE[0]}")"
    declare -F _aidc_global_config_file >/dev/null || . "${lib}/config.sh"
    declare -F aidc_testament_stage >/dev/null || . "${lib}/testament.sh"
    AIDC_BUILD_STAGE=$(mktemp -d) || return 1
    if ! aidc_testament_stage "$2" "${AIDC_BUILD_STAGE}/context"; then
        rm -rf "$AIDC_BUILD_STAGE"; AIDC_BUILD_STAGE=""
        return 1
    fi
    AIDC_BUILD_CONTEXT="${AIDC_BUILD_STAGE}/context"
}

# Ensure the aidc/<role> image exists locally, building it from the canonical
# inventory when the tag is absent. Idempotent: a present image short-circuits.
#   ensure_image <role>   role in: squid|refresher|policy|audit|forwarder|mcp|dev-base|gitctl|broker
#
# Single home for the "build if missing" pattern: cmd-create (proxy stack +
# dev-base, eagerly), cmd-mcp (mcp, lazy), cmd-proxy (forwarder, lazy).
# cmd-rebuild force-builds every inventory row directly and doesn't use this.
ensure_image() {
    local role="$1"
    local row tag context dockerfile
    row=$(aidc_image_inventory | grep -E "^aidc/${role}:" || true)
    [ -n "$row" ] || die "ensure_image: unknown role '${role}' (expected: squid, refresher, policy, audit, forwarder, mcp, dev-base, gitctl, broker)"
    IFS='|' read -r tag context dockerfile <<EOF
$row
EOF
    if docker image inspect "$tag" >/dev/null 2>&1; then
        return 0
    fi
    [ -f "$dockerfile" ] || die "ensure_image: Dockerfile not found for ${tag}: ${dockerfile}"
    info "building ${tag} (missing locally)"
    aidc_build_context "$tag" "$context" || die "cannot prepare the build context for ${tag}"
    local rc=0
    docker build --label "$(aidc_image_label "$tag")" -t "$tag" -f "$dockerfile" "$AIDC_BUILD_CONTEXT" || rc=$?
    [ -z "$AIDC_BUILD_STAGE" ] || rm -rf "$AIDC_BUILD_STAGE"
    return "$rc"
}

# Retire the host-side auth-bridge watcher that aidc < 1.5.0 left running on
# macOS. It was a nohup-detached loop whose only stop paths were commands that
# no longer exist, so a host that upgraded the CLI would otherwise keep a
# Keychain poller alive until reboot, rewriting credentials files nobody
# reads. Idempotent and silent when there is nothing to retire; called from
# `aidc create` and `aidc kill`, the commands every host runs eventually.
aidc_retire_auth_bridge() {
    local dir="${HOME}/.config/aidc" pid
    [ -e "${dir}/auth-bridge.pid" ] || [ -e "${dir}/auth-bridge.log" ] || [ -e "${dir}/auth-bridge.log.1" ] \
        || [ -e "${dir}/auth-bridge.disabled" ] || [ -e "${dir}/auth-bridge.last-hash" ] || return 0
    pid=$(cat "${dir}/auth-bridge.pid" 2>/dev/null || true)
    # The pid file outlives reboots and the watcher did not, so a number in it
    # may belong to an unrelated process by now: signal it only if its command
    # line is the watcher's.
    case "$pid" in
        ''|*[!0-9]*) ;;
        *)
            if ps -o command= -p "$pid" 2>/dev/null | grep 'aidc-auth-bridge-watcher' >/dev/null; then
                kill "$pid" 2>/dev/null || true
                info "retired the auth-bridge watcher (pid ${pid}) left by an earlier aidc; logins now live inside each session"
            fi
            ;;
    esac
    rm -f "${dir}/auth-bridge.pid" "${dir}/auth-bridge.log" "${dir}/auth-bridge.log.1" \
          "${dir}/auth-bridge.disabled" "${dir}/auth-bridge.last-hash"
}

# Where a session's rendered compose file lives on the host. It is the only record of
# how the session was created, and `aidc upgrade`, `aidc network` and `aidc kill` read it
# back for the session's whole life, so it is kept with the operator's state rather
# than in /tmp, which a reboot or a disk cleanup empties and then leaves the session
# impossible to upgrade. The path is built from the host home alone (not
# XDG_STATE_HOME) because `aidc create` also runs inside aidc-mcp, whose environment
# carries the host home (AIDC_HOST_HOME) but not the host's XDG settings, and both
# must name the same file.
aidc_session_compose_path() {
    printf '%s/.local/state/aidc/sessions/%s.yaml' "${AIDC_HOST_HOME:-$HOME}" "$1"
}

# Where an aidc before v1.9.9 rendered it.
aidc_legacy_compose_path() {
    printf '/tmp/aidc-%s.yaml' "$1"
}

# The compose file session $1 has now, without moving anything: the state copy, else a
# /tmp copy left by an older aidc, else the state path (callers test -f). For `kill`,
# which is about to delete it.
aidc_session_compose_find() {
    local new legacy
    new=$(aidc_session_compose_path "$1")
    legacy=$(aidc_legacy_compose_path "$1")
    if [ ! -f "$new" ] && [ -f "$legacy" ]; then
        printf '%s' "$legacy"
    else
        printf '%s' "$new"
    fi
}

# Remove every copy of session $1's compose file (it carries the session's secrets).
# Prints the paths it removed, space-separated, or nothing.
aidc_remove_session_compose() {
    local f removed=""
    for f in "$(aidc_session_compose_path "$1")" "$(aidc_legacy_compose_path "$1")"; do
        [ -f "$f" ] || continue
        if rm -f "$f" 2>/dev/null && [ ! -e "$f" ]; then
            removed="${removed:+${removed} }${f}"
        else
            printf '[aidc] warning: could not remove %s; it holds the session secrets, delete it by hand\n' "$f" >&2
        fi
    done
    printf '%s' "$removed"
}

# The compose file to read for session $1: the state copy, after first moving a
# /tmp copy left by an older aidc into place so the next cleanup of /tmp cannot take
# it. Prints the state path whether or not the file exists (callers test -f), or the
# /tmp path when it could not be moved. A library function: reports on stderr and
# never calls die (see the shell-libraries learnings).
aidc_session_compose_file() {
    local name="$1" new legacy
    new=$(aidc_session_compose_path "$name")
    legacy=$(aidc_session_compose_find "$name")
    if [ "$legacy" != "$new" ]; then
        if ( umask 0077; mkdir -p "$(dirname "$new")" ) 2>/dev/null \
                && cp -p "$legacy" "$new" 2>/dev/null && chmod 600 "$new"; then
            rm -f "$legacy"
            printf '[aidc] moved session %s compose file from %s to %s\n' "$name" "$legacy" "$new" >&2
        else
            rm -f "$new" 2>/dev/null
            printf '[aidc] warning: could not move %s to %s; using it where it is\n' "$legacy" "$new" >&2
            printf '%s' "$legacy"
            return 0
        fi
    fi
    printf '%s' "$new"
}

# A compose file rendered before v1.5.0 bind-mounts the host's Claude login
# into the dev container. `aidc upgrade` reuses that file, and the new image
# reads /home/vscode/.claude/.credentials.json -- exactly where the old mount
# lands -- so an upgraded session would keep the stale-inode bridge this
# release removes. Drop the two legacy mount lines in place (the file stays
# 0600; sed -i is not portable, so write via a private mktemp file). Returns 0 when it
# removed something, 1 when there was nothing to strip.
aidc_strip_legacy_auth_mounts() {
    local file="$1" tmp
    grep -qE ':/home/vscode/\.claude\.json:ro|:/home/vscode/\.claude/\.credentials\.json:' "$file" 2>/dev/null || return 1
    tmp=$(umask 0077; mktemp "${file}.XXXXXX") || return 1
    grep -vE ':/home/vscode/\.claude\.json:ro|:/home/vscode/\.claude/\.credentials\.json:' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$file"
}

# `aidc upgrade` reuses the compose file rendered at create time, whose dev
# service pins `image: aidc/dev-base:<tag-at-create-time>`. Recreating from it
# unchanged brings the container back on the OLD tag, so across a version bump
# "upgrade" moved nothing (CLI-17 requires the CURRENT tag). Point the dev
# service at the given tag, in place, via a temp file (sed -i is not portable;
# the file stays 0600). The sidecar image lines are moved by
# aidc_set_compose_proxy_images, below.
aidc_set_compose_dev_image() {
    local file="$1" tag="$2" tmp
    tmp=$(umask 0077; mktemp "${file}.XXXXXX") || return 1
    sed -E "s|^([[:space:]]*image:[[:space:]]*)aidc/dev-base:[^[:space:]]+|\\1${tag}|" "$file" > "$tmp" \
        || { rm -f "$tmp"; return 1; }
    grep -q "image: ${tag}\$" "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$file"
}

# The proxy sidecars of a Docker session, by compose service and image role: the one list
# (aidc upgrade moves them; aidc_set_compose_proxy_images pins them).
AIDC_PROXY_ROLES="squid refresher policy audit"

# aidc_names_upstream <docker|kubernetes> [the session's own DNS servers, space-separated]: where
# squid's resolver (aidc-names) passes on the names it does not answer itself, the one rule for a
# new session and an upgraded one on both backends: Quad9, as squid's own config has it, unless the
# session has servers of its own. Then on Docker its DNS (127.0.0.11), which forwards to them
# with the failover squid's own resolver lacks (proxy/squid/aidc-entrypoint.sh); on Kubernetes
# the servers themselves (the proxy pod has no cluster DNS).
aidc_names_upstream() {
    if [ -z "${2:-}" ]; then printf '9.9.9.9 149.112.112.112'
    elif [ "$1" = docker ]; then printf '127.0.0.11'
    else printf '%s' "$2"; fi
}

# aidc_compose_add_resolver <file>: a session's compose file made before squid had its own
# resolver (aidc 2.0.0-beta.13) given it, as proxy/compose.yaml.template has it: squid told to run
# aidc-squid-resolver and resolve through it (its environment), allowed to listen on port 53 as
# its own user (sysctls), and the names volume it keeps the relays on (owner ruling 2026-12-04: a
# relayed host is reached through squid too). The resolver passes other names on as squid did
# (aidc_names_upstream). Text edits inside the squid service (yq is optional on Docker), in place,
# 0600. Returns 1 when the file is not one aidc renders; 0 at once when it has it already.
aidc_compose_add_resolver() {
    local file="$1" tmp up
    grep -q '^      AIDC_SQUID_SELF_RESOLVER: "1"$' "$file" && return 0
    up=$(aidc_names_upstream docker "$(sed -n 's/^      AIDC_DNS_SERVERS: "\(.*\)"$/\1/p' "$file" | head -n1)")
    tmp=$(umask 0077; mktemp "${file}.XXXXXX") || return 1
    # Within the squid service only (from "  squid:" to the next service): its environment after
    # AIDC_MCP_DENY, sysctls before its healthcheck, the volume after its log volume.
    if ! UP="$up" awk '
            /^volumes:$/ && !v { print; print "  names:"; print "    name: " NAMESVOL; v = 1; next }
            /^  [a-z][a-z0-9_-]*:$/ { sq = ($0 == "  squid:") }
            sq && /^      AIDC_MCP_DENY:/ && !e {
                print
                print "      AIDC_SQUID_RESOLVER: \"127.0.0.1\""
                print "      AIDC_SQUID_SELF_RESOLVER: \"1\""
                print "      AIDC_RESOLVER_UPSTREAM: \"" ENVIRON["UP"] "\""
                e = 1; next }
            sq && /^    healthcheck:$/ && !c { print "    sysctls:"; print "      net.ipv4.ip_unprivileged_port_start: \"0\""; c = 1 }
            sq && /^      - squid-log:\/var\/log\/squid$/ && !m { print; print "      - names:/var/aidc/names"; m = 1; next }
            { print }
            END { if (!(v && e && c && m)) exit 1 }' NAMESVOL="$(sed -n 's/^name: \(aidc-.*\)$/\1-names/p' "$file" | head -n1)" "$file" > "$tmp" \
        || ! grep -q '^    name: aidc-.*-names$' "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    mv -f "$tmp" "$file"
}

# aidc_mcp_state_dir: aidc's MCP server's state folder on this machine (cmd-mcp.sh mounts it at
# /var/log/aidc-mcp in its container).
aidc_mcp_state_dir() {
    printf '%s' "${AIDC_MCP_STATE_HOST:-${XDG_STATE_HOME:-$(aidc_host_home)/.local/state}/aidc-mcp}"
}

# aidc_mcp_moving_mark <session> / aidc_mcp_moving_clear <session>: tell aidc's MCP server that a
# Docker session's network (aidc-<session>-net, how it knows the session) is being made again on a
# new range, so its missing for that moment is not the session killed: the server takes the
# session as not answering (queued prompts and replies held) while the mark is fresh
# (turns.session_instance; mcp/src/aidc_mcp/service/turns.py, MOVING_FRESH_S). A move that fails
# leaves its mark, which then lapses. Mark returns 1 when it could not be written.
_aidc_mcp_moving_dir() {
    local d
    d="$(aidc_mcp_state_dir)/moving"
    # Inside aidc-mcp that host path is reached through its mount (lib/config.sh).
    if declare -F aidc_local_path >/dev/null; then d=$(aidc_local_path "$d") || return 1; fi
    printf '%s' "$d"
}
aidc_mcp_moving_mark() {
    local d
    d=$(_aidc_mcp_moving_dir) && mkdir -p "$d" 2>/dev/null || return 1
    date -u +%Y-%m-%dT%H:%M:%SZ > "${d}/$1" 2>/dev/null
}
aidc_mcp_moving_clear() {
    local d
    d=$(_aidc_mcp_moving_dir) || return 0
    rm -f "${d}/$1" 2>/dev/null || true
}

# aidc_compose_ipam_block <subnet> [<instance>]: a session network's `ipam:` block (and, with
# <instance>, its aidc.instance label: the identity a moved network keeps), indented for a network
# under the compose file's `networks:`, as proxy/compose.yaml.template places it. The one form
# aidc create renders and aidc upgrade writes.
aidc_compose_ipam_block() {
    printf '    ipam:\n      config:\n        - subnet: %s' "$1"
    [ -z "${2:-}" ] || printf '\n    labels:\n      aidc.instance: "%s"' "$2"
}

# aidc_compose_set_subnets <file> <session> <net-subnet> <egress-subnet> <instance>: the session's
# two networks in its compose file given their ranges (aidc_compose_ipam_block), the session
# network also the identity it had (<instance>), in place and 0600; an `ipam:` or `labels:` block
# either had is replaced. For aidc upgrade, moving a session made before its networks had fixed
# ranges. Returns 1 when the file does not declare both networks as aidc renders them.
aidc_compose_set_subnets() {
    local file="$1" tmp
    tmp=$(umask 0077; mktemp "${file}.XXXXXX") || return 1
    if ! NETB="$(aidc_compose_ipam_block "$3" "$5")" EGB="$(aidc_compose_ipam_block "$4")" \
            NETN="aidc-${2}-net" EGN="aidc-${2}-egress" awk '
            # Inside a network of the top-level networks: block, its own keys are at 4 spaces.
            /^[^[:space:]#]/ { top = ($0 == "networks:"); cur = "" }
            top && /^  [^[:space:]#][^:]*:[[:space:]]*$/ { cur = ""; skip = 0 }
            top && $0 == "    name: " ENVIRON["NETN"] { cur = "net" }
            top && $0 == "    name: " ENVIRON["EGN"] { cur = "eg" }
            # Drop an ipam or labels block the network had: the key and its deeper lines.
            cur != "" && /^    (ipam|labels):/ { skip = 1; next }
            skip && /^      / { next }
            skip { skip = 0 }
            { print }
            top && $0 == "    name: " ENVIRON["NETN"] { print ENVIRON["NETB"]; n = 1 }
            top && $0 == "    name: " ENVIRON["EGN"] { print ENVIRON["EGB"]; e = 1 }
            END { if (!(n && e)) exit 1 }' "$file" > "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    mv -f "$tmp" "$file"
}

# aidc_set_compose_proxy_images <file> <version-tag>: the proxy sidecars' image lines
# (AIDC_PROXY_ROLES) of a session's compose file pinned at <version-tag>, in place and 0600 as
# aidc_set_compose_dev_image does, so `aidc upgrade` recreates them on this version (owner
# ruling 2026-12-03: one command makes a session current). Returns 1 when the file names none.
aidc_set_compose_proxy_images() {
    local file="$1" tag="$2" tmp roles
    roles=$(printf '%s' "$AIDC_PROXY_ROLES" | tr ' ' '|')
    grep -qE "^[[:space:]]*image:[[:space:]]*aidc/(${roles}):" "$file" 2>/dev/null || return 1
    tmp=$(umask 0077; mktemp "${file}.XXXXXX") || return 1
    sed -E "s#^([[:space:]]*image:[[:space:]]*aidc/(${roles})):[^[:space:]]+#\\1:${tag}#" "$file" > "$tmp" \
        || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$file"
}

# aidc_session_taint <session>: whether a Docker session is tainted, asked of its policy sidecar
# (the flag is on its state volume): "yes", "no", or "unknown: <why>". `test -f` says no flag by
# exiting 1 with nothing on stderr; docker exits 1 too when the sidecar is gone, stopped or
# paused, but says why on stderr, and that is not knowing, which is never clean (SEC-06). The
# one Docker reading (aidc list, status, upgrade).
aidc_session_taint() {
    local rc=0 err
    err=$(docker exec "$(container_name "$1" policy)" test -f /var/state/tainted 2>&1 >/dev/null) || rc=$?
    if [ "$rc" -eq 0 ]; then printf 'yes'
    elif [ "$rc" -eq 1 ] && [ -z "$err" ]; then printf 'no'
    else printf 'unknown: %s' "${err:-docker exec exited ${rc}}"; fi
}

# aidc_session_audit_dir <session>: the session's audit dir on the HOST, read from
# the audit container's mount rather than re-derived from config (the config can
# have changed since the session was created). Empty when the container is gone.
aidc_session_audit_dir() {
    docker inspect "$(container_name "$1" audit)" \
        --format '{{range .Mounts}}{{if eq .Destination "/var/aidc/audit"}}{{.Source}}{{end}}{{end}}' \
        2>/dev/null || printf ''
}

# ---- adhoc port-forward sidecars --------------------------------------------
#
# `aidc proxy <session> add` launches one socat sidecar per forward, named
# aidc-<session>-fwd-<hostport>, OUTSIDE the compose project. compose-down
# never touches them, so teardown / restart / upgrade must sweep them
# explicitly. These two helpers are the single home for that pattern.

# Emit "name|ports" for each RUNNING adhoc forwarder of a session (for display
# by cmd-proxy ls and cmd-status). Empty output when there are none.
list_adhoc_forwards() {
    local session="$1"
    docker ps --filter "name=aidc-${session}-fwd-" \
              --format '{{.Names}}|{{.Ports}}' 2>/dev/null
}

# aidc_declared_forwards <session>: the session's declared port forwards (aidc create --port,
# ports:), "<host port>:<container port>" per line, from its aidc-<s>-dfwd-<host port> sidecars.
# The container port is the one the sidecar publishes the host port to (it listens on the same
# port it forwards to). A stopped sidecar has no published port and is left out.
aidc_declared_forwards() {
    docker ps --filter "name=^aidc-${1}-dfwd-[0-9]+\$" --format '{{.Names}}|{{.Ports}}' 2>/dev/null \
        | while IFS='|' read -r ct ports; do
            [ -n "$ct" ] || continue
            c=$(printf '%s' "$ports" | sed -nE 's/.*:([0-9]+)->([0-9]+)\/tcp.*/\2/p' | head -n1)
            [ -n "$c" ] && printf '%s:%s\n' "${ct##*-dfwd-}" "$c"
        done | sort -n
}

# Remove ALL adhoc forwarders for a session (running or stopped). Prints the
# optional note only when there was something to remove. Best-effort: never
# fails the caller.
remove_adhoc_forwards() {
    local session="$1" note="${2:-}"
    local ids
    ids=$(docker ps -a --filter "name=aidc-${session}-fwd-" -q 2>/dev/null || true)
    [ -z "$ids" ] && return 0
    [ -n "$note" ] && info "$note"
    printf '%s\n' "$ids" | xargs docker rm -f >/dev/null 2>&1 || true
}

# Remove a session's own networks (aidc-<s>-net, aidc-<s>-egress), disconnecting
# anything still attached first. `docker compose down` leaves a network in place --
# printing "Resource is still in use" and exiting 0 -- while a container outside the
# project is connected to it: an `aidc proxy` forwarder, or another session attached
# with `aidc network`. aidc-mcp identifies a session by the id of aidc-<s>-net, so a
# leftover network would keep a killed session alive there, and a session created
# again under the name would inherit its predecessor's queued prompts and webhook.
# Returns 1, naming them on stderr, when a network cannot be removed.
remove_session_networks() {
    local session="$1" net ct left=""
    for net in "aidc-${session}-net" "aidc-${session}-egress"; do
        docker network inspect "$net" >/dev/null 2>&1 || continue
        for ct in $(docker network inspect "$net" \
                --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null); do
            # Anything still attached that is not this session's own (another session
            # joined with `aidc network`, a leftover forwarder) loses that network
            # here. Say so: silently cutting a live session off a network it was
            # attached to is the kind of thing someone debugs for an hour.
            case "$ct" in
                "aidc-${session}-"*) ;;
                *) info "detaching ${ct} from ${net} (it is not part of session '${session}')" ;;
            esac
            docker network disconnect -f "$net" "$ct" >/dev/null 2>&1 || true
        done
        docker network rm "$net" >/dev/null 2>&1 || true
        if docker network inspect "$net" >/dev/null 2>&1; then
            left="${left:+${left} }${net}"
        fi
    done
    if [ -n "$left" ]; then
        err "could not remove network(s) of session '${session}': ${left}"
        return 1
    fi
}

# Repeat to the operator every line of a dev container's log that says Claude cannot
# write this session's transcripts.
#   relay_transcript_warnings <log-text>
# Such a session looks healthy from here and says so only in Claude's own status bar,
# while the orchestrator waits on replies the MCP cannot read. The lines are matched
# by the tag alone (AIDC_TRANSCRIPT_UNWRITABLE_TAG in .devcontainer/claude-state-install.sh,
# which writes them), so their wording is free to change. Always returns 0: callers
# run under `set -e`, and a log with nothing to say is the normal case.
relay_transcript_warnings() {
    printf '%s\n' "$1" | grep -F 'transcript-unwritable:' \
        | while IFS= read -r msg; do info "WARNING: $msg"; done || true
    return 0
}

# Wait for the dev container of a session to print its ready marker.
#   wait_for_dev_ready <session> [max-seconds]
# Polls `docker logs` (NOT `docker exec` -- exec polling during the dev
# container's inner-dockerd / iptables setup was observed to race with
# squid's first-fetch and produce transient connection-refused).
#
# Returns 0 on success, 1 on timeout. On timeout, the caller is responsible
# for surfacing the failure context (the loop already printed progress).
# Surfaces progress messages every ~10s as new [aidc-*] log lines appear.
wait_for_dev_ready() {
    local session="$1"
    local max_seconds="${2:-${AIDC_DEV_WAIT_SECONDS:-900}}"
    local dev_ct
    dev_ct="$(container_name "$session" dev)"

    local i=0 last_msg="" logs msg
    while [ "$i" -lt "$max_seconds" ]; do
        logs=$(docker logs "$dev_ct" 2>&1 || true)
        if printf '%s' "$logs" | grep -F "$AIDC_DEV_READY_MARKER" >/dev/null; then
            info "$dev_ct ready (user-main reported ready)"
            relay_transcript_warnings "$logs"
            return 0
        fi
        if [ $((i % 10)) -eq 0 ]; then
            msg=$(printf '%s' "$logs" \
                  | grep -E '^\[aidc-(entrypoint|dockerd-start|user-main)\]|^==> baking|^Downloading Python|^Installing Python' \
                  | tail -1 || true)
            if [ -n "$msg" ] && [ "$msg" != "$last_msg" ]; then
                info "  $msg"
                last_msg="$msg"
            fi
        fi
        i=$((i + 2))
        sleep 2
    done
    return 1
}
