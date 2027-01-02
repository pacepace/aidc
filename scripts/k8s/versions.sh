#!/usr/bin/env bash
# versions.sh <list|taint|ready|roll>: what of aidc's runs in this cluster (lib/parts-answer.sh).
set -uo pipefail
# shellcheck source=parts.sh
. "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/k8s/parts.sh"
# shellcheck source=../lib/parts-answer.sh
. "$AIDC_SCRIPTS/lib/parts-answer.sh"
if [ "${1:-}" = list ]; then
    export AIDC_K8S_LOGIN_QUIET=1
    { k8s_load_settings && k8s_login_ok; } || { [ -z "${K8S_LOGIN_ENDED:-}" ] || exit 4; exit 1; }
else
    k8s_require || exit 1
fi
parts_answer "$@"
