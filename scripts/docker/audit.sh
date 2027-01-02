#!/usr/bin/env bash
# The kept audit trails on this machine (K8S-26), for `aidc audit`; k8s/audit.sh is the same for a cluster.
#
#   audit.sh rows          one row per trail (format: scripts/lib/audit.sh)
#   audit.sh trim <id>...  remove these trails
#   audit.sh where         where they are kept

set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=../lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=../lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=../lib/audit.sh
. "$AIDC_SCRIPTS/lib/audit.sh"

case "${1:-}" in
    rows) aidc_audit_docker_rows; exit ;;
    where) printf 'in %s' "$(aidc_audit_host_dir)"; exit ;;
    trim) shift ;;
    *) err "audit.sh: rows, where or trim"; exit 2 ;;
esac
# Ask again just before each removal whether a container mounts the trail, since a session could
# have been made with it in between (an upgrade or restart keeps its trail).
rc=0
if mounts=$(_aidc_audit_docker_mounts); then docker_ok=1; else docker_ok=0; fi
rows=$(aidc_audit_docker_rows)
for id in "$@"; do
    state=$(printf '%s\n' "$rows" | awk -F'\t' -v id="$id" '$2 == id { print $8; exit }')
    if [ -z "$state" ]; then
        err "no audit trail ${id} on this machine"; rc=1; continue
    fi
    if [ "$docker_ok" = 1 ] && printf '%s\n' "$mounts" | grep -xF -- "$id" >/dev/null; then
        err "${id} is now mounted by a session; not removed"; rc=1; continue
    fi
    if [ "$docker_ok" = 0 ] && [ "$state" != kept ]; then
        err "${id}: Docker cannot say whether its session still exists; not removed"; rc=1; continue
    fi
    if aidc_audit_docker_remove "$id"; then
        printf 'removed %s/%s\n' "$(aidc_audit_host_dir)" "$id"
    else
        err "${id}: could not remove $(aidc_audit_host_dir)/${id} (files owned by root? sudo rm -rf it)"; rc=1
    fi
done
exit "$rc"
