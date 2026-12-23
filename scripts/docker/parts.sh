#!/usr/bin/env bash
# aidc's own running parts on Docker, for `aidc upgrade <part>` (scripts/part-upgrade.sh): whether
# each runs, and its own start code run again. k8s/parts.sh is the same for a cluster. Sourced.

# shellcheck source=lib.sh
# shellcheck source=../lib/parts.sh
declare -F parts_merge >/dev/null || . "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/lib/parts.sh"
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
        mcp)
            AIDC_BACKEND_FLAG=docker AIDC_MCP_RECREATE=1 bash "$AIDC_SCRIPTS/cmd-mcp.sh" start || return 1
            # aidc update left the folder of the version it ran from (install.sh, do_prune): it
            # runs from this one's now, so the old one goes.
            case "$AIDC_ROOT" in
                "$HOME"/.local/share/aidc/aidc-*) bash "$AIDC_ROOT/install.sh" --prune \
                    || info "could not remove the older versions (install.sh --prune)" ;;
            esac ;;
        broker) AIDC_BACKEND_FLAG=docker bash "$AIDC_SCRIPTS/cmd-claude.sh" broker start ;;
    esac
}

# parts_versions: everything of aidc's that runs here, "part|<name>|<version>|<state>" or
# "session|<name>|<version>|<state>" a line. <state> is current, behind (its image is not the one
# this version has, whatever the tag: what cmd-upgrade.sh goes by too, as a release can leave an
# image the same under a new tag), or "unknown <why>". Returns 2, saying why on stdout, when docker
# did not answer. A session is its dev container and its proxy's four; one behind makes it behind.
# The git container's proxy left running alone is not the git container: that one is off.
parts_versions() {
    local names out ids="" n image id kind who v st want
    names=$(docker ps --filter 'name=^/?aidc-' --format '{{.Names}}' 2>&1) \
        || { printf 'docker did not answer: %s' "$(printf '%s' "$names" | head -n1)"; return 2; }
    [ -n "$names" ] || return 0
    # shellcheck disable=SC2086  # one name each
    out=$(docker inspect -f '{{.Name}}|{{.Config.Image}}|{{.Image}}' $names 2>/dev/null) || true
    [ -n "$out" ] || { printf 'docker did not say what they run'; return 2; }
    while IFS='|' read -r n image id; do
        n="${n#/}"
        case "$n" in
            "$DK_GIT_PROXY") printf '%s\n' "$names" | grep -x "$DK_GIT_CT" >/dev/null || continue; kind=part who=git ;;
            "$DK_GIT_CT") kind=part who=git ;;
            aidc-mcp) kind=part who=mcp ;;
            "$DK_BROKER_CT") kind=part who=broker ;;
            aidc-*-dev|aidc-*-squid|aidc-*-refresher|aidc-*-policy|aidc-*-audit)
                kind=session who="${n#aidc-}"; who="${who%-*}" ;;
            *) continue ;;
        esac
        case "$image" in
            aidc/*:*) v="${image##*:}" ;;
            *) printf '%s|%s|?|unknown it runs %s\n' "$kind" "$who" "$image"; continue ;;
        esac
        # This version's image of that kind, each asked once.
        image="${image%:*}:${AIDC_VERSION_TAG}"
        case "$ids" in
            *"|${image}="*) want="${ids#*"|${image}="}"; want="${want%%|*}" ;;
            *) want=$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null || true); ids="${ids}|${image}=${want}|" ;;
        esac
        st=behind
        if [ "$want" = "$id" ]; then st=current v="$AIDC_VERSION_TAG"
        elif [ "$v" = "$AIDC_VERSION_TAG" ]; then
            # With no such image here (removed since), it still runs this version.
            if [ -z "$want" ]; then st=current; else v="${v}, built again since"; fi
        fi
        printf '%s|%s|%s|%s\n' "$kind" "$who" "$v" "$st"
    done <<<"$out" | parts_merge
}

part_taint() { aidc_session_taint "$1"; }
# parts_images_ready <part or session...>: whether what these move onto is here, asked before
# anything is restarted; says which image is missing when not. Only a session's: a part's start
# builds its own when it is missing, a session's upgrade does not.
parts_images_ready() {
    local role missing=""
    case " $* " in *" session:"*) ;; *) return 0 ;; esac
    for role in dev-base $AIDC_PROXY_ROLES; do
        docker image inspect "aidc/${role}:${AIDC_VERSION_TAG}" >/dev/null 2>&1 || missing="${missing} aidc/${role}:${AIDC_VERSION_TAG}"
    done
    [ -z "$missing" ] || { err "not built on this machine:${missing}"; return 1; }
}
session_roll() { bash "$AIDC_SCRIPTS/cmd-upgrade.sh" "$1" --yes; }
