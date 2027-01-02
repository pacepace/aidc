#!/usr/bin/env bash
# sessions.sh: this machine's sessions on Docker, a row each (scripts/list-all.sh). A Docker that is
# not running is no failure: many a machine has it and works in a cluster.
if ! docker info >/dev/null 2>&1; then
    printf '[aidc] %s: Docker does not answer, so its sessions are not shown\n' "${AIDC_CONNECTION:-local}" >&2
    exit 0
fi
AIDC_LIST_ROWS=1 exec bash "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/cmd-list.sh"
