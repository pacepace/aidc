#!/usr/bin/env bash
# disk-class.sh: the storage class of the user's disk in this cluster, on stdout: what `aidc connection
# add` needs to know and a login does not say. Nothing when the user has no disk there yet. Exit 1,
# saying why, when it could not be asked.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
export AIDC_K8S_LOGIN_QUIET=1
unset AIDC_ACT_AS
k8s_require || exit 1
have=$(k8s_get "$(k8s_user_ns "$AIDC_K8S_USER")" pvc disk -o 'jsonpath={.spec.storageClassName}') || die "$have"
printf '%s\n' "$have"
