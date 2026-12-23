#!/usr/bin/env bash
# aidc's own running parts on Docker, for `aidc upgrade <part>` (scripts/part-upgrade.sh): whether
# each runs, and its own start code run again. k8s/parts.sh is the same for a cluster. Sourced.

# shellcheck source=lib.sh
declare -F dk_git_settings >/dev/null || . "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/docker/lib.sh"
# shellcheck source=broker.sh
declare -F dk_broker_state >/dev/null || . "$AIDC_SCRIPTS/docker/broker.sh"

parts_require() { require_docker; }

# part_has <part>: whether this backend has it; prints why when not.
part_has() {
    [ "$1" != sync ] || { printf 'on this machine Syncthing is your own program, not one aidc runs: update it the way you installed it (--backend kubernetes for the cluster'\''s)'; return 1; }
}

# part_state <part>: RUNNING or NOT RUNNING; returns 2, saying why on stdout, when docker did not
# answer.
part_state() {
    local ct out
    case "$1" in
        broker) dk_broker_state; return ;;
        git) ct="$DK_GIT_CT" ;;
        mcp) ct=aidc-mcp ;;
    esac
    if out=$(docker inspect -f '{{.State.Running}}' "$ct" 2>&1); then
        if [ "$out" = true ]; then printf 'RUNNING'; else printf 'NOT RUNNING'; fi
        return 0
    fi
    case "$out" in *"No such"*|*"no such"*) printf 'NOT RUNNING'; return 0 ;; esac
    printf 'docker did not answer: %s' "$(printf '%s' "$out" | head -n1)"
    return 2
}

# part_roll <part>: it again, from this aidc version's image.
part_roll() {
    case "$1" in
        git) bash "$AIDC_SCRIPTS/docker/git-setup.sh" ;;
        mcp) AIDC_BACKEND_FLAG=docker AIDC_MCP_RECREATE=1 bash "$AIDC_SCRIPTS/cmd-mcp.sh" start ;;
        broker) AIDC_BACKEND_FLAG=docker bash "$AIDC_SCRIPTS/cmd-claude.sh" broker start ;;
    esac
}
