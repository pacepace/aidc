#!/usr/bin/env bash
# aidc git attach (also aidc attach git): the git agent's tmux (its Claude in window claude, a
# shell beside it), as the git user, where the user logs in to Claude and answers the agent's
# questions. The git agent is an aidc session under a reserved name.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=backend.sh
. "$AIDC_SCRIPTS/git/backend.sh"
# shellcheck source=../lib/attach.sh
. "$AIDC_SCRIPTS/lib/attach.sh"
aidc_attach_args "$@"
[ -z "$ATTACH_NAME" ] || die "aidc git attach takes no session name (got: ${ATTACH_NAME})"
gb_require
gb_target
gb_exec_tty "${AIDC_ATTACH_CMD[@]}" "$ATTACH_MODE" "${AIDC_ATTACH_AGAIN:-aidc git attach${AIDC_BACKEND_FLAG:+ --backend ${AIDC_BACKEND_FLAG}}${AIDC_ACT_AS_SWITCH:-}}"
