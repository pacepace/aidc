#!/usr/bin/env bash
# aidc's own running parts in the user's namespace, for `aidc upgrade <part>`
# (scripts/part-upgrade.sh): whether each runs, and its own start code run again. docker/parts.sh
# is the same for this machine. Sourced.

# shellcheck source=lib.sh
declare -F k8s_load_settings >/dev/null || . "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/k8s/lib.sh"
# shellcheck source=manifests.sh
declare -F k8s_node_selector >/dev/null || . "$AIDC_SCRIPTS/k8s/manifests.sh"

parts_require() { k8s_require || exit 1; }
part_has() { :; }

# part_state <part>: RUNNING, STARTING or NOT RUNNING; returns 2, saying why on stdout, when the
# cluster did not answer.
part_state() {
    local name
    case "$1" in
        git) name=git ;;
        mcp) name="$K8S_MCP_NAME" ;;
        broker) name="$K8S_BROKER_NAME" ;;
        sync) name="$K8S_SYNC_NAME" ;;
    esac
    k8s_deployment_state "$(k8s_user_ns "$AIDC_K8S_USER")" "$name"
}

# part_roll <part>: it again, from this aidc version's image.
part_roll() {
    case "$1" in
        git) bash "$AIDC_SCRIPTS/k8s/git-setup.sh" ;;
        mcp) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-mcp.sh" start ;;
        broker) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-claude.sh" broker start ;;
        sync) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-sync.sh" start ;;
    esac
}
