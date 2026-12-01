#!/usr/bin/env bash
# desc: Show or edit aidc configuration.
#
# Usage:
#   aidc config                  # show merged (global + cwd-project) config
#   aidc config global           # show ~/.config/aidc/config.yaml
#   aidc config <session>        # show session's frozen config-snapshot.yaml (either backend)
#   aidc config edit             # $EDITOR on cwd-project config (created if missing)
#   aidc config global edit      # $EDITOR on global config (created if missing)

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"

GLOBAL_CFG="${HOME}/.config/aidc/config.yaml"
PROJECT_CFG=".aidc/config.yaml"

editor_open() {
    local target="$1"
    local dir
    dir=$(dirname "$target")
    mkdir -p "$dir"
    if [ ! -f "$target" ]; then
        default_config_yaml > "$target"
        info "created $target from template"
    fi
    exec "${EDITOR:-vim}" "$target"
}

# ---- arg dispatch ------------------------------------------------------------

ARG="${1:-}"
ARG2="${2:-}"

case "$ARG" in
    -h|--help)
        cat <<'EOF'
aidc config                  Show merged config (global + cwd-project).
aidc config global           Show global config file (~/.config/aidc/config.yaml).
aidc config <session>        Show a session's frozen config-snapshot.yaml, on Docker or in
                             the configured cluster (where the session lives; --backend to say).
aidc config edit             Edit per-project config (creates if missing).
aidc config global edit      Edit global config (creates if missing).
EOF
        exit 0 ;;
    "")
        load_config "$(pwd -P)"
        emit_loaded_config_yaml
        ;;
    global)
        if [ "$ARG2" = "edit" ]; then
            editor_open "$GLOBAL_CFG"
        elif [ -f "$GLOBAL_CFG" ]; then
            cat "$GLOBAL_CFG"
        else
            info "$GLOBAL_CFG does not exist; defaults:"
            default_config_yaml
        fi
        ;;
    edit)
        # Per-project edit. We need a repo root with .aidc/ -- use cwd.
        editor_open "$(pwd -P)/$PROJECT_CFG"
        ;;
    *)
        # Treat as a session name. Validate, then look up its frozen snapshot where the session
        # lives: --backend says, else the configured cluster is asked first (as the dispatcher
        # does for a verb that names a session) and Docker otherwise.
        validate_session_name "$ARG"
        backend="${AIDC_BACKEND_FLAG:-}"
        if [ -z "$backend" ]; then
            rc=0
            where=$(bash "$AIDC_SCRIPTS/k8s/session-where.sh" "$ARG") || rc=$?
            case "$rc" in
                0) backend=kubernetes ;;
                2) info "the configured cluster did not answer; trying Docker for '$ARG' (--backend kubernetes to insist)" ;;
                3) info "the configured cluster answered with an error, not whether '$ARG' is there (${where}); trying Docker (--backend kubernetes to insist)" ;;
            esac
        fi
        case "$backend" in kubernetes|k8s) exec bash "$AIDC_SCRIPTS/k8s/config-snapshot.sh" "$ARG" ;; esac
        require_docker
        if ! session_exists "$ARG"; then
            die "no such session: $ARG"
        fi
        host_audit=$(aidc_session_audit_dir "$ARG")
        snap=""
        if [ -n "$host_audit" ] && [ -f "${host_audit}/config-snapshot.yaml" ]; then
            snap="${host_audit}/config-snapshot.yaml"
        fi
        if [ -n "$snap" ]; then
            cat "$snap"
        else
            die "could not locate config-snapshot.yaml for session $ARG"
        fi
        ;;
esac
