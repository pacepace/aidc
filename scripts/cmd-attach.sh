#!/usr/bin/env bash
# desc: Attach to a session's tmux inside the dev container.
#
# Usage: aidc attach <name> [--share|--watch|--take-over]

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/attach.sh
. "$AIDC_SCRIPTS/lib/attach.sh"

case "${1:-}" in
    -h|--help)
        printf 'aidc attach <name> [--share|--watch|--take-over]\n\nAttach to the session'"'"'s tmux (window 0 runs claude).\n\n%s\n' "$ATTACH_USAGE"
        exit 0 ;;
esac

aidc_attach_args "$@"
NAME="$ATTACH_NAME"
validate_session_name "$NAME"
require_docker
session_exists "$NAME" || die "no such session: $NAME"

DEV="$(container_name "$NAME" dev)"

# The long-lived tmux session `main` is started by aidc-tmux-start.sh.
#
# -u vscode: the container's entrypoint drops privileges to vscode before
# starting tmux, so the tmux socket lives in /tmp/tmux-1000/. docker exec
# without -u runs as the container's USER (root by default in our image),
# which can't see vscode's socket.
exec docker exec -it -u vscode "$DEV" "${AIDC_ATTACH_CMD[@]}" "$ATTACH_MODE" "aidc attach ${NAME}${AIDC_ATTACH_BACKEND:-}"
