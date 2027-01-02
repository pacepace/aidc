#!/usr/bin/env bash
# disks.sh [<repo>]: whether each place on this machine that holds a repo's content is on an encrypted
# disk, a row each (cmd-storage.sh says how they are read). Changes nothing.
set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=../lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=../lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=storage.sh
. "$AIDC_SCRIPTS/docker/storage.sh"
REPO="${1:-}"
load_config "$REPO" "$REPO"
# The encrypted folder first: locked, the places linked into it have nothing to be judged by.
STATE=$(aidc_storage_state)
case "$STATE" in
    off) ;;
    open*) printf 'folder|%s\n' "${STATE#* }, open (storage.encrypted_dir)" ;;
    locked*) printf 'folder|%s\n' "${STATE#* } is not there: locked, or not made yet (storage.encrypted_dir)" ;;
    *) printf 'folder|%s\n' "${STATE#* } (storage.encrypted_dir)" ;;
esac
aidc_enc_places "$REPO" "$AIDC_AUDIT_DIR" > /dev/null   # sets AIDC_ENC_PLACES
while IFS='|' read -r what path; do
    [ -z "$what" ] || printf '%s|%s|%s\n' "$what" "$path" "$(aidc_enc_path "$path")"
done <<<"$AIDC_ENC_PLACES"
printf "Docker's storage||%s\n" "$(aidc_storage_docker)"
aidc_enc_swap | while read -r state why; do
    [ "$state" = yes ] || printf 'swap|swap is not shown to be encrypted (%s): memory can be written there\n' "$why"
done
