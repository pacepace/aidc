#!/usr/bin/env bash
# attach.sh <name> [--share|--watch|--take-over]: a terminal on a session with no container.
set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=../lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=../lib/attach.sh
. "$AIDC_SCRIPTS/lib/attach.sh"
case " $* " in
    *" -h "*|*" --help "*) printf 'aidc attach <name> [--share|--watch|--take-over]\n\n%s\n' "$ATTACH_USAGE"; exit 0 ;;
esac
aidc_attach_args "$@"
socket=$(python3 -B "$AIDC_SCRIPTS/tmux/sessions.py" socket "$ATTACH_NAME") || exit
# From inside the user's own tmux too: this is another server, so nothing nests into itself.
unset TMUX
exec "${AIDC_ATTACH_CMD[@]}" "$ATTACH_MODE" "aidc attach ${ATTACH_NAME}${AIDC_ATTACH_BACKEND:-}" tmux -u -S "$socket"
