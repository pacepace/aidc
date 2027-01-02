#!/usr/bin/env bash
# usable.sh: exit 0 when this machine has the programs a cluster needs: kubectl, and yq for its settings.
[ "${AIDC_NO_YQ:-}" != 1 ] && command -v kubectl >/dev/null 2>&1 && command -v yq >/dev/null 2>&1
