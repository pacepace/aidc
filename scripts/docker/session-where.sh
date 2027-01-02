#!/usr/bin/env bash
# session-where.sh <name>: whether <name> is a session on this machine's Docker (exit 0 or 1), as
# k8s/session-where.sh answers for a cluster.
set -uo pipefail
# shellcheck source=../lib/common.sh
. "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/lib/common.sh"
docker_has_dev_container "${1:-}"
