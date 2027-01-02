#!/usr/bin/env bash
# desc: Manage the aidc-mcp control plane server (start/stop/status/logs/token).
#
# Usage (Docker; on Kubernetes the same verbs, scripts/k8s/mcp.sh):
#   aidc mcp start                   - launch the server container
#   aidc mcp stop                    - tear it down
#   aidc mcp status                  - is it running? bind, port, last-access
#   aidc mcp logs [--follow]         - container stdout
#   aidc mcp connect|disconnect      - whether it may use another of your machines
#   aidc mcp token rotate            - new token, restart, print
#   aidc mcp token show              - print current token (sparingly)

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_ROOT:?AIDC_ROOT not set}"

# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"
# shellcheck source=lib/messages.sh
. "$AIDC_SCRIPTS/lib/messages.sh"
# shellcheck source=lib/mcp-token.sh
. "$AIDC_SCRIPTS/lib/mcp-token.sh"

# The server of the connection it is on (MCP-02 as amended): on Kubernetes the user's own
# server in their namespace (scripts/k8s/mcp.sh).
_backend=$(aidc_default_backend) || exit 2
[ "$_backend" != kubernetes ] || exec bash "$AIDC_SCRIPTS/k8s/mcp.sh" "$@"

CONTAINER="aidc-mcp"
# Versioned per task-13; AIDC_VERSION_TAG is exported by the dispatcher.
IMAGE="aidc/mcp:${AIDC_VERSION_TAG}"
# Made, read and rotated by lib/mcp-token.sh, as on Kubernetes.
TOKEN_FILE=$(aidc_mcp_token_file)
# MCP audit log + per-session transcript mirrors. XDG state dir (private,
# per-user) — NOT a bare ~/ dir or system /var/log — because these hold
# conversation transcripts that must not be world-readable.
AUDIT_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/aidc-mcp"
CONFIG_DIR="${HOME}/.config/aidc"

# require_docker is applied per-verb in the dispatch below (NOT globally) so
# `mcp help`, `mcp --help`, and `mcp token show` work without a running daemon.

# ---- helpers ----------------------------------------------------------------

# This server's own token file (the cluster's server has another, lib/mcp-token.sh): made here
# only when there is none yet, and one another start wrote meanwhile is kept.
mcp_ensure_token() {
    local tok mine
    tok=$(aidc_mcp_token_file_read) || exit 1
    [ -z "$tok" ] || return 0
    mine=$(aidc_mcp_token_new) || exit 1
    aidc_mcp_token_file_create "$mine" || exit 1
    tok=$(aidc_mcp_token_file_read) || exit 1
    [ -n "$tok" ] || die "could not write $TOKEN_FILE"
    if [ "$tok" = "$mine" ]; then
        info "generated new MCP bearer token at $TOKEN_FILE"
    else
        info "using the MCP bearer token another start just wrote to $TOKEN_FILE"
    fi
}

mcp_validate_bind_address() {
    local addr="$1"
    # Accept localhost.
    [ "$addr" = "127.0.0.1" ] && return 0
    # Otherwise verify the address belongs to a real host interface.
    aidc_local_ipv4s | grep -xF "$addr" >/dev/null && return 0
    err "mcp.bind_address '$addr' does not match any host interface."
    err "available interface addresses:"
    aidc_local_ipv4s | sed 's/^/  /' >&2
    return 1
}

# mcp_run_args: RUN_ARGS, all `docker run` is given for the server as the settings are now (after
# mcp_load_settings), and RUN_SETTINGS, a digest of them and of the image. Changes nothing.
mcp_run_args() {
    local line mounts=() create=() face=()
    # Every host dir this server is given, as -v flags, from the one list that also
    # becomes AIDC_MCP_MOUNTS — so a mount cannot be granted without being reachable.
    while IFS= read -r line; do [ -n "$line" ] && mounts+=("$line"); done \
        <<<"$(AIDC_MCP_STATE_DIR="$AUDIT_DIR" mcp_mount_args)"
    # mcp.session_create: the env that makes the tool exist (its mount is in the list).
    while IFS= read -r line; do [ -n "$line" ] && create+=("$line"); done <<<"$(mcp_session_create_args)"
    # The faces (TRS-19), and the mesh face's settings and identity key when it is on.
    while IFS= read -r line; do [ -n "$line" ] && face+=(-e "$line"); done <<<"$(mcp_faces_env)"
    if [ -n "$AIDC_MCP_STATE_L3_URL_FILE" ]; then
        aidc_bind "$AIDC_MCP_STATE_L3_URL_FILE" "$MCP_STATE_L3_IN_SERVER" ro; face+=("${AIDC_BIND[@]}")
    fi
    if mcp_mesh_on; then
        aidc_bind "$AIDC_MCP_MESH_KEY_FILE" "$MCP_MESH_KEY_IN_SERVER" ro; face+=("${AIDC_BIND[@]}")
    fi
    # The person's key to messages (docs/guide/messages.md) is under the home this is given: an empty folder over it.
    # The server has a key of its own, in the config folder, that can only add the agents of sessions.
    line="${XDG_STATE_HOME:-$HOME/.local/state}/aidc/messages"
    line=$(cd -- "$line" 2>/dev/null && pwd -P) || line=""
    if [ -n "$line" ] && [ "${AIDC_MCP_SESSION_CREATE:-}" = true ]; then create+=(--mount "type=tmpfs,destination=${line}"); fi
    # host.docker.internal: this machine itself, for its sessions with no container (aidc mcp connect).
    RUN_ARGS=(
        --name "$CONTAINER"
        --restart unless-stopped
        --add-host host.docker.internal:host-gateway
        -v "/var/run/docker.sock:/var/run/docker.sock:rw"
        -v "${AIDC_ROOT}:/aidc:ro"
        -v "${CONFIG_DIR}:/aidc-config:ro"
        ${mounts[@]+"${mounts[@]}"}
        -e "AIDC_MCP_PORT=${AIDC_MCP_PORT}"
        -e "AIDC_HOST_HOME=${HOME}"
        -e "AIDC_STORAGE_VOLUMES=$(if _aidc_storage_takes_volumes; then echo yes; else echo no; fi)"
        -e "AIDC_MCP_STATE_HOST=${AUDIT_DIR}"
        -e "AIDC_MESSAGES_WAITING=/var/log/aidc-mcp/messages-waiting"
        -e "AIDC_MCP_MOUNTS=$(AIDC_MCP_STATE_DIR="$AUDIT_DIR" mcp_mounts_env)"
        -p "${AIDC_MCP_BIND_ADDRESS}:${AIDC_MCP_PORT}:${AIDC_MCP_PORT}"
        ${create[@]+"${create[@]}"}
        ${face[@]+"${face[@]}"}
    )
    RUN_SETTINGS=$( { printf '%s\n' "${RUN_ARGS[@]}"; docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true; } | (sha256sum 2>/dev/null || shasum -a 256) | cut -c1-64)
}

mcp_running_settings() { docker inspect -f '{{with index .Config.Labels "aidc.mcp-settings"}}{{.}}{{end}}' "$CONTAINER" 2>/dev/null || true; }

mcp_running_env() { docker inspect "$CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n "s/^$1=//p"; }

# ---- verbs -------------------------------------------------------------------

mcp_start() {
    # shellcheck source=docker/storage.sh
    . "$AIDC_SCRIPTS/docker/storage.sh"
    aidc_storage_require || exit 1
    mcp_load_settings
    # The faces before anything is made: a mesh face it cannot start is refused here, saying why
    mcp_state_l3_check || die "cannot keep the state on Postgres: mcp.state_l3_url_file (see above)"
    mcp_plain_settings_check || die "nothing was changed"
    mcp_faces_check || die "cannot serve mcp.faces: ${AIDC_MCP_FACES} (see above)"
    mcp_ensure_token
    aidc_mcp_token_shared_note
    mcp_validate_bind_address "$AIDC_MCP_BIND_ADDRESS" || die "bad bind_address"
    # session_create runs the CLI inside this container, and every path it hands docker
    # is a HOST path. It needs the audit dir mounted to write a session's snapshot and
    # meta.json there; AIDC_MCP_MOUNTS (below) tells it which host path that mount is.
    load_config
    mkdir -p "$AIDC_AUDIT_DIR"
    local warning
    while IFS= read -r warning; do
        err "$warning"
    done < <(aidc_callback_url_warning)

    ensure_image mcp   # inventory-driven build-if-missing (lib/common.sh)

    mkdir -p "$AUDIT_DIR"
    chmod 0700 "$AUDIT_DIR"   # private: transcripts/audit are not world-readable
    # Made here, so that what the server must not see is covered from its start, whenever a key comes (mcp_run_args).
    mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/aidc/messages"
    chmod 0700 "${XDG_STATE_HOME:-$HOME/.local/state}/aidc/messages"
    [ "${AIDC_MCP_SESSION_CREATE:-}" != true ] || aidc_messages_server_key
    mcp_run_args
    # A running server is left alone when it runs with exactly this; anything else (a setting, the image)
    # replaces it. AIDC_MCP_RECREATE=1 (aidc upgrade mcp) replaces it whatever it runs with.
    local running=""
    if docker ps --filter "name=${CONTAINER}$" --format '{{.Names}}' | grep -x "$CONTAINER" >/dev/null; then
        running=yes
        mcp_limit_kept "$(mcp_running_env AIDC_MCP_ALLOWED_SESSIONS)" || exit 1
        if [ "${AIDC_MCP_RECREATE:-}" != 1 ]; then
            if [ "$(mcp_running_settings)" = "$RUN_SETTINGS" ]; then
                info "aidc-mcp already running"
                [ "${AIDC_MCP_SESSION_CREATE:-}" != true ] || aidc_messages_server_release docker   # one that starts does it itself
                mcp_status
                return 0
            fi
            info "the running server was started with other settings, or from another image: it is replaced"
        fi
    elif docker ps -a --filter "name=${CONTAINER}$" --format '{{.Names}}' | grep -x "$CONTAINER" >/dev/null; then
        info "removing stopped container"
    fi
    info "starting $CONTAINER on ${AIDC_MCP_BIND_ADDRESS}:${AIDC_MCP_PORT}"
    [ -z "$AIDC_MCP_STATE_L3_URL_FILE" ] || info "state: on Postgres (mcp.state_l3_url_file)"
    if mcp_mesh_on; then
        info "faces: ${AIDC_MCP_FACES} -- on the mesh at ${AIDC_MCP_MESH_NATS_URL} as tool pod ${AIDC_MCP_MESH_POD_ID}"
    else
        info "faces: local"
    fi
    if [ "${AIDC_MCP_SESSION_CREATE:-}" = "true" ]; then
        info "session_create: ENABLED -- ${HOME} is mounted into ${CONTAINER} (mcp.session_create)"
    else
        info "session_create: not offered (set mcp.session_create: true to enable; it mounts your home)"
    fi
    [ -z "$AIDC_MCP_ALLOWED_SESSIONS" ] || info "sessions: only ${AIDC_MCP_ALLOWED_SESSIONS} (mcp.allowed_sessions)"
    [ -z "$(aidc_mcp_repo_add_list 2>/dev/null || true)" ] \
        || info "repo_add: not offered on Docker, so mcp.repo_add changes nothing here (add a working copy yourself: aidc repo add <path>)"
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker run -d --label "aidc.mcp-settings=${RUN_SETTINGS}" "${RUN_ARGS[@]}" "$IMAGE" >/dev/null
    sleep 1
    # This took a working server away: it is done only once the new one answers.
    if [ -n "$running" ]; then
        local i=0
        until docker exec "$CONTAINER" sh -c "$MCP_STATUS_SCRIPT" sh "$(mcp_status_jq)" >/dev/null 2>&1; do
            i=$((i + 1))
            [ "$i" -lt "${AIDC_MCP_READY_TRIES:-30}" ] || die "the new aidc-mcp does not answer; see: aidc mcp logs --on local"
            sleep 1
        done
    fi
    mcp_status
}

mcp_stop() {
    if docker ps -a --filter "name=${CONTAINER}$" --format '{{.Names}}' | grep -x "$CONTAINER" >/dev/null; then
        info "stopping $CONTAINER"
        docker rm -f "$CONTAINER" >/dev/null
    else
        info "aidc-mcp not running"
    fi
}

mcp_status() {
    mcp_load_settings
    local running last_access
    aidc_mcp_token_shared_note
    running=$(docker ps --filter "name=${CONTAINER}$" --format '{{.Names}} {{.Status}}' || true)
    if [ -z "$running" ]; then
        printf 'aidc-mcp: NOT RUNNING\n'
        printf '  configured bind: %s:%s\n' "$AIDC_MCP_BIND_ADDRESS" "$AIDC_MCP_PORT"
        return 0
    fi
    printf 'aidc-mcp: %s\n' "$running"
    printf '  bind:        %s:%s\n' "$AIDC_MCP_BIND_ADDRESS" "$AIDC_MCP_PORT"
    printf '  token file:  %s\n' "$TOKEN_FILE"
    printf '  audit dir:   %s\n' "$AUDIT_DIR"
    # From the RUNNING container, not the config: the two differ until a restart.
    if docker inspect "$CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
            | grep -x 'AIDC_MCP_SESSION_CREATE=true' >/dev/null; then
        printf '  session_create: offered (this server can create sessions; %s is mounted)\n' \
            "$(docker inspect "$CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' \
                2>/dev/null | sed -n 's/^AIDC_HOST_HOME=//p' | head -1)"
    else
        printf '  session_create: not offered (mcp.session_create is off for this container)\n'
    fi
    mcp_run_args
    [ "$(mcp_running_settings)" = "$RUN_SETTINGS" ] \
        || printf '  settings:    changed since it started: aidc mcp start puts them in place (it restarts)\n'
    [ -z "$(mcp_running_env AIDC_MCP_ALLOWED_SESSIONS)" ] || printf '  sessions:    only %s\n' "$(mcp_running_env AIDC_MCP_ALLOWED_SESSIONS)"
    python3 -B "$AIDC_SCRIPTS/mcp_connect.py" status || true
    # What the server says of itself: its faces, the mesh face's state, failed audit publishes
    # and deliveries (its /status, read in its own container with its own token)
    local said
    if said=$(docker exec "$CONTAINER" sh -c "$MCP_STATUS_SCRIPT" sh "$(mcp_status_jq)" 2>/dev/null); then
        printf '%s\n' "$said" | aidc_printable
    else
        printf '  faces:       (the server did not answer /status)\n'
    fi
    if [ -f "${AUDIT_DIR}/access.log" ]; then
        last_access=$(tail -1 "${AUDIT_DIR}/access.log" 2>/dev/null | head -c 200)
        [ -n "$last_access" ] && printf '  last event:  %s\n' "$last_access"
    fi
}

mcp_logs() {
    if [ "${1:-}" = "--follow" ] || [ "${1:-}" = "-f" ]; then
        exec docker logs -f "$CONTAINER"
    else
        exec docker logs "$CONTAINER"
    fi
}

mcp_token() {
    local sub="${1:-}" tok
    case "$sub" in
        rotate)
            require_docker   # rotate restarts the running server to pick up the new token
            tok=$(aidc_mcp_token_new) || exit 1
            aidc_mcp_token_file_write "$tok" || exit 1
            info "wrote new token to $TOKEN_FILE"
            if docker ps --filter "name=${CONTAINER}$" --format '{{.Names}}' | grep -x "$CONTAINER" >/dev/null; then
                info "restarting $CONTAINER to pick up the new token"
                docker restart "$CONTAINER" >/dev/null
            fi
            info "put it in the orchestrator's entry for this server (the cluster's server keeps its own)"
            printf '%s\n' "$tok"
            ;;
        show)
            # The file's token, as the cluster's token show prints it (lib/mcp-token.sh).
            tok=$(aidc_mcp_token_file_read) || exit 1
            [ -n "$tok" ] || die "no token in $TOKEN_FILE; run 'aidc mcp start' first"
            printf '%s\n' "$tok"
            ;;
        ""|help|-h|--help)
            cat <<'EOF'
aidc mcp token rotate   - generate a new token + restart server, print new token
aidc mcp token show     - print the current token
EOF
            ;;
        *) err "unknown 'aidc mcp token' verb: $sub"; exit 2 ;;
    esac
}

# ---- dispatch ----------------------------------------------------------------

VERB="${1:-}"
shift || true

case "$VERB" in
    start)   require_docker; mcp_start "$@" ;;
    stop)    require_docker; mcp_stop "$@" ;;
    status)  require_docker; mcp_status "$@" ;;
    logs)    require_docker; mcp_logs "$@" ;;
    token)   mcp_token "$@" ;;
    connect|disconnect) require_docker; exec python3 -B "$AIDC_SCRIPTS/mcp_connect.py" "$VERB" "$@" ;;
    ""|help|-h|--help)
        cat <<'EOF'
aidc mcp <verb> [args]

The server of your default connection, or of the one --on names. On a cluster it is your own
server in your namespace (aidc mcp help --on <cluster>).

Verbs:
  start              Launch the aidc-mcp server container, or restart it when its settings changed
  stop               Tear it down
  status             Running state, bind address, last event
  logs [--follow]    Container stdout
  connect <connection> [--ssh HOST]
                     Let it use another of your machines, or sessions with no container: create,
                     list, prompt and end them, and nothing else
  disconnect <connection>
                     Take that away again
  token rotate       New bearer token + restart, prints the new token
  token show         Print the current token
EOF
        ;;
    *) err "unknown 'aidc mcp' verb: $VERB (try: aidc mcp help)"; exit 2 ;;
esac
