#!/usr/bin/env bash
# desc: Restart a session's dev container in place. Faster than kill+create; preserves memory.
#
# Usage: aidc restart <name>
#
# Restarts ONLY the dev container. The proxy stack (squid, refresher, policy,
# audit) keeps running. The dev-home volume + repo bind-mount + memory bind-mount
# all persist, so Claude can pick up where it left off via --continue (default
# for the aidc-claude wrapper).
#
# Use when:
#   - Claude got into a weird state
#   - You want a fresh shell + restarted dockerd inside the dev container
#   The container's own ~/.claude.json, its settings.json copy and its login live
#   on the dev-home volume and survive a restart untouched.
#
# Use `aidc kill` + `aidc create` instead when you want a fresh image (after
# rebuilding it) or when you want to drop the dev-home volume entirely.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"

case "${1:-}" in
    -h|--help)
        cat <<'EOF'
aidc restart <name>

Restart ONLY the dev container in place; the proxy stack keeps running. Faster
than kill+create and preserves memory (claude --continue resumes). Adhoc port
forwards are dropped (re-add via 'aidc proxy <name> add ...'); declared --port
forwards ride the compose stack and come back.

Network attachments (aidc network / --network) all survive: this restarts the
container rather than recreating it, and endpoints are container state.
TCP egress relays (aidc egress / --egress-tcp) survive too: they are separate
containers that forward to an address, not to the dev container.

Use 'aidc upgrade <name>' to swap onto a freshly rebuilt image instead.
EOF
        exit 0 ;;
esac

NAME="${1:-}"
validate_session_name "$NAME"
# shellcheck source=lib/encryption.sh
. "$AIDC_SCRIPTS/lib/encryption.sh"
aidc_storage_require || exit 1
require_docker
session_exists "$NAME" || die "no such session: $NAME"

DEV="$(container_name "$NAME" dev)"

# Adhoc port forwards must NOT survive restart (per CLI-14). The user
# re-adds them explicitly after the container is back. Declared ports
# (CLI-13) ride in compose and come back automatically.
remove_adhoc_forwards "$NAME" "removing adhoc port-forwards (re-add via 'aidc proxy ${NAME} add ...' after restart)"

info "restarting $DEV"
docker restart "$DEV" >/dev/null

# Wait for tmux to come back up after the entrypoint runs: about 2s, but over 10s on a machine
# busy with image builds, where giving up reported a failed restart that had worked.
i=0
while [ $i -lt 120 ]; do
    if docker exec -u vscode "$DEV" tmux has-session -t main 2>/dev/null; then
        info "tmux session 'main' is back; aidc-claude (with --continue) should be running in window 0"
        # `docker restart` keeps the container's earlier logs: read only this start's.
        relay_transcript_warnings "$(docker logs --since "$(docker inspect -f '{{.State.StartedAt}}' "$DEV")" "$DEV" 2>&1 || true)"
        info "attach with: aidc attach $NAME"
        exit 0
    fi
    i=$((i + 1))
    sleep 0.5
done
err "tmux didn't come back up within 60s; check: docker logs $DEV"
exit 1
