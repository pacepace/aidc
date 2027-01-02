#!/usr/bin/env bash
# versions.sh <list|taint|ready|roll>: what of aidc's runs on this machine's Docker (lib/parts-answer.sh).
set -uo pipefail
# shellcheck source=parts.sh
. "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/docker/parts.sh"
# shellcheck source=../lib/parts-answer.sh
. "$AIDC_SCRIPTS/lib/parts-answer.sh"
parts_answer "$@"
