#!/usr/bin/env bash
# encryption.sh <folder>: exit 1, saying why, when the repo or the user's config requires encrypted
# storage and a place a session with no container writes is not shown to be encrypted (SEC-10).
set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=../lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=../lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=../lib/encryption.sh
. "$AIDC_SCRIPTS/lib/encryption.sh"
load_config "$1" "$1"
who=$(aidc_enc_required "$1" "") || exit 0
bare=""
for path in "$1" "${HOME}/.claude" /tmp; do
    answer=$(aidc_enc_path "$path")
    case "$answer" in yes*) ;; *) bare="${bare}  ${path}: ${answer#* }"$'\n' ;; esac
done
[ -n "$bare" ] || exit 0
err "${who} requires encrypted storage (require_encryption), and these are not shown to be encrypted:"
printf '%s' "$bare" >&2
exit 1
