#!/usr/bin/env bash
# disks.sh: whether each place in this cluster that holds a repo's content is on an encrypted disk, a
# row each (cmd-storage.sh says how they are read). Changes nothing.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=encryption.sh
. "$AIDC_SCRIPTS/k8s/encryption.sh"
k8s_require || { [ -z "${K8S_LOGIN_ENDED:-}" ] || exit 4; exit 1; }
places=$(k8s_enc_places "$(k8s_user_ns "$AIDC_K8S_USER")")
bad=""
while IFS='|' read -r what answer; do
    case "$answer" in yes*|note*) ;; *) bad=1 ;; esac
    printf '%s||%s\n' "$what" "$answer"
done <<<"$places"
[ -z "$bad" ] || printf 'howto|%s\n' "$K8S_ENC_HOWTO"
