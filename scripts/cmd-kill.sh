#!/usr/bin/env bash
# desc: Tear down a session; preserve its audit dir.
#
# Usage: aidc kill <name>
#
# Order matters:
#   1. Pause the dev container -- freeze further outbound activity.
#   2. Best-effort finalize the audit sidecar so meta.json gets killed_at.
#   3. Remove adhoc port-forwarders and live TCP egress relays: they are attached to
#      the session's networks, and compose cannot remove a network something outside
#      it still uses.
#   4. `docker compose down -v` to remove containers, networks, anonymous
#      volumes. Named volumes labelled aidc-* go too.
#   5. Force-remove the dev container if it lingered (rare; defensive).
#   6. Make sure the session's networks are gone. aidc-mcp tells sessions apart by
#      the network's id, so a leftover one would outlive the session there.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
# shellcheck source=docker/lib.sh
. "$AIDC_SCRIPTS/docker/lib.sh"

case "${1:-}" in
    -h|--help)
        cat <<'EOF'
aidc kill <name>

Tear down a session (proxy stack + dev container) and preserve its audit dir.
Pauses the dev container, finalizes the audit sidecar (stamps killed_at),
runs `docker compose down -v`, and sweeps any adhoc port-forwards / overlay
volumes that escaped compose.
EOF
        exit 0 ;;
esac

NAME="${1:-}"
validate_session_name "$NAME"
# shellcheck source=docker/storage.sh
. "$AIDC_SCRIPTS/docker/storage.sh"
aidc_storage_require || exit 1
require_docker
aidc_retire_auth_bridge
if ! session_exists "$NAME"; then
    # No containers, but its compose file (which carries its secrets and outlives a
    # reboot) or a network may be left over.
    LEFT_FILES=$(aidc_remove_session_compose "$NAME")
    aidc_storage_session_forget "$NAME" || true
    [ -n "$LEFT_FILES" ] && info "removed the leftover compose file: ${LEFT_FILES}"
    # A network may be left over (from a kill that could not remove
    # it). aidc-mcp still counts the session as alive while it exists, so remove it.
    if docker network inspect "aidc-${NAME}-net" >/dev/null 2>&1 \
            || docker network inspect "aidc-${NAME}-egress" >/dev/null 2>&1; then
        remove_session_networks "$NAME" || \
            die "could not remove the leftover network(s) of '${NAME}'; remove by hand: docker network rm aidc-${NAME}-net aidc-${NAME}-egress"
        printf "Session '%s' had no containers left; removed its leftover network(s).\n" "$NAME"
        exit 0
    fi
    if [ -n "$LEFT_FILES" ]; then
        # A create that stopped after compose was asked to start it, with the account broker's
        # folder for it made (one that stopped before that forgot the folder itself).
        dk_claude_session_forget "$NAME"
        printf "Session '%s' had no containers left; removed its leftover compose file.\n" "$NAME"
        exit 0
    fi
    die "no such session: $NAME"
fi

DEV="$(container_name "$NAME" dev)"
AUDIT_CT="$(container_name "$NAME" audit)"
PROJECT="$(compose_project_name "$NAME")"
COMPOSE_FILE=$(aidc_session_compose_find "$NAME")

# The audit dir, for the final message.
AUDIT_HOST=$(aidc_session_audit_dir "$NAME")

info "pausing $DEV"
docker pause "$DEV" >/dev/null 2>&1 || true

info "finalizing audit (best-effort)"
docker exec "$AUDIT_CT" /usr/local/bin/finalize.sh >/dev/null 2>&1 || \
    info "audit finalize failed or audit container not running (continuing)"

# Adhoc port-forward sidecars (aidc-${NAME}-fwd-*) run outside the compose
# project, so compose-down doesn't touch them, and they are attached to the
# session's networks, so they must go first or those networks survive the down.
remove_adhoc_forwards "$NAME" "cleaning up adhoc port-forwards"
# Live TCP egress relays (`aidc egress add`) are outside the project and on its
# networks for the same reason.
aidc_egress_remove_adhoc "$NAME" "cleaning up live TCP egress relays"

# `docker compose down` needs the file we rendered at create time. If it's
# gone (an older session whose /tmp copy was cleared), `-p $PROJECT` with no file still works for
# stop+rm of named containers but won't catch volumes; try both.
info "stopping compose project $PROJECT"
if [ -f "$COMPOSE_FILE" ]; then
    docker compose -p "$PROJECT" -f "$COMPOSE_FILE" down -v --remove-orphans
else
    docker compose -p "$PROJECT" down -v --remove-orphans || true
fi

# Defensive cleanup: if anything escaped compose, kill it by container name.
for role in dev squid refresher policy audit; do
    ct="$(container_name "$NAME" "$role")"
    docker rm -f "$ct" >/dev/null 2>&1 || true
done

# Container-only-path overlay volumes (aidc-sovl-${NAME}-*) are normally
# declared in the rendered compose, so `docker compose down -v` removes
# them. Defensive sweep here for the case where a session died mid-create
# before compose tracked them.
sovl_vols=$(docker volume ls --filter "name=aidc-sovl-${NAME}-" -q 2>/dev/null || true)
if [ -n "$sovl_vols" ]; then
    info "cleaning up container-only-path overlay volumes"
    printf '%s\n' "$sovl_vols" | xargs docker volume rm >/dev/null 2>&1 || true
fi

aidc_storage_session_forget "$NAME" || true

# Drop the rendered compose file (it carries the session's secrets), wherever it is.
aidc_remove_session_compose "$NAME" >/dev/null

# The git container forgets the session (its token and any git mode of its own), so a mode never
# outlives the session it was given to. Best effort: a git container that is not running prunes
# it at the next aidc git start.
if [ "$(docker inspect -f '{{.State.Running}}' "$DK_GIT_CT" 2>/dev/null)" = true ]; then
    docker exec -u gitreq -e HOME=/var/lib/gitctl/gitreq "$DK_GIT_CT" git-requests forget "$NAME" >/dev/null 2>&1 \
        || info "the git container did not forget ${NAME}'s git mode; aidc git start prunes it"
fi

# The session's Claude config dir in the account broker's volume, when it had one (its
# conversation goes with it, as dev-home's does): scripts/docker/broker.sh.
dk_claude_session_forget "$NAME"

# Anything else still attached (another session joined with `aidc network`) keeps a
# network alive past the down; detach it and remove the network, or say so loudly.
remove_session_networks "$NAME" || \
    die "session '${NAME}' is down but its network remains, so aidc-mcp still treats it as a live session. Remove it by hand: docker network rm aidc-${NAME}-net aidc-${NAME}-egress"
# A mark a failed network move left (aidc_mcp_moving_mark) would have aidc-mcp hold this session's
# queue until it lapsed: the session is gone now, said at once.
aidc_mcp_moving_clear "$NAME"

if [ -n "$AUDIT_HOST" ]; then
    printf "Session '%s' killed. Audit preserved at %s\n" "$NAME" "$AUDIT_HOST"
else
    printf "Session '%s' killed.\n" "$NAME"
fi
