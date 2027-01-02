#!/usr/bin/env bash
# sessions.sh: the user's sessions in this cluster, a row each (scripts/list-all.sh).
set -uo pipefail
# shellcheck source=../lib/audit.sh
. "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/lib/audit.sh"
aidc_audit_warn_k8s || true
[ -z "${AIDC_ACT_AS:-}" ] || printf '[aidc] as %s\n' "$AIDC_ACT_AS" >&2
AIDC_LIST_ROWS=1 exec bash "$AIDC_SCRIPTS/k8s/session-list.sh"
