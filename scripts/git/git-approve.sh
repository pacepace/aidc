#!/usr/bin/env bash
# aidc git approve <id>: the git container runs a waiting session request (by gitctl's rules)
# and the session gets its result.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=backend.sh
. "$AIDC_SCRIPTS/git/backend.sh"
[ $# -eq 1 ] || die "usage: aidc git approve <id>"
printf '%s' "$1" | grep -E '^[0-9a-f]{32}$' >/dev/null || die "${1}: not a request id"
gb_require
gb_target
# --by-user: this approval is the user's own, from their machine. Only it approves a merge in a
# repo in admin merge mode (git.admin_merge), or any request when an orchestrator may decide none
# (git.orchestrator_approve: false); an orchestrator's answer, which the MCP server
# carries out, does not say it.
gb_exec_req git-requests approve "$1" --by-user 2>&1 | aidc_printable
exit "${PIPESTATUS[0]}"
