#!/usr/bin/env bash
# desc: Show whether what aidc stores is on encrypted disks (check).
#
# Usage: aidc storage check [<repo path>]

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=lib/encryption.sh
. "$AIDC_SCRIPTS/lib/encryption.sh"

usage() {
    cat <<'EOT'
aidc storage check [<repo path>]

Says, for each place on this machine and, when you have one, your cluster that holds a repo's content, whether its disk is encrypted:
the repo (the one you are in, unless you name another), Claude's folder, the audit records,
Docker's storage, /tmp, and the sync database when there is one; on the cluster your disks and
the nodes' own. --backend docker leaves the cluster out. Changes nothing.

"cannot tell" means just that: aidc found nothing that says either way. Swap is shown for you to
judge and does not count.

storage.encrypted_dir in your config names a folder inside an encrypted mount for what aidc and
Claude keep on this machine. While it is locked aidc refuses what would write here.

The machines your conversations sync to are named, not checked: run it on each.

Exits 0 when every place seen from here is encrypted, 1 when one is not or cannot be told.
EOT
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    check) shift ;;
    "") usage >&2; exit 2 ;;
    *) err "aidc storage: unknown command $1"; usage >&2; exit 2 ;;
esac
REPO=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -*) die "aidc storage check: unknown option $1" ;;
        *) [ -z "$REPO" ] || die "one repo at a time (got: $REPO and $1)"; REPO="$1"; shift ;;
    esac
done
if [ -n "$REPO" ]; then
    [ -d "$REPO" ] || die "no such folder: ${REPO}"
    REPO=$(cd "$REPO" && pwd)
else
    REPO=$(git rev-parse --show-toplevel 2>/dev/null || true)
fi
load_config "$REPO" "$REPO"

BAD=0 ALL=0
say() { # <what> <path> <"state why">
    local word
    case "$3" in
        yes*) word="encrypted:" ;;
        no*) word="NOT encrypted:"; BAD=$((BAD + 1)) ;;
        *) word="cannot tell:"; BAD=$((BAD + 1)) ;;
    esac
    ALL=$((ALL + 1))
    printf '%-15s %s%s: %s\n' "$word" "$1" "${2:+ ($2)}" "${3#* }"
}

echo "This machine:"
# The encrypted folder first: locked, the places linked into it have nothing to be judged by.
STATE=$(aidc_storage_state)
case "$STATE" in
    off) ;;
    open*) printf '%-15s %s\n' "your folder:" "${STATE#* }, open (storage.encrypted_dir)" ;;
    locked*) printf '%-15s %s\n' "your folder:" "${STATE#* } is not there: locked, or not made yet (storage.encrypted_dir)" ;;
    *) printf '%-15s %s\n' "your folder:" "${STATE#* } (storage.encrypted_dir)" ;;
esac
aidc_enc_places "$REPO" "$AIDC_AUDIT_DIR" > /dev/null   # sets AIDC_ENC_PLACES
while IFS='|' read -r what path; do
    [ -n "$what" ] || continue
    say "$what" "$path" "$(aidc_enc_path "$path")"
done <<EOT
$AIDC_ENC_PLACES
EOT
say "Docker's storage" "" "$(aidc_enc_docker)"
aidc_enc_swap | while read -r state why; do
    [ "$state" = yes ] || printf '%-15s %s\n' "note:" "swap is not shown to be encrypted (${why}): memory can be written there"
done
# The cluster too, when there is one: a repo is worked on in both, and its conversations synced.
HOWTO=""
if [ "${AIDC_BACKEND_FLAG:-}" != docker ] && bash "$AIDC_SCRIPTS/k8s/session-where.sh" --configured; then
    # shellcheck source=k8s/lib.sh
    . "$AIDC_SCRIPTS/k8s/lib.sh"
    # shellcheck source=k8s/manifests.sh
    . "$AIDC_SCRIPTS/k8s/manifests.sh"
    # shellcheck source=k8s/encryption.sh
    . "$AIDC_SCRIPTS/k8s/encryption.sh"
    k8s_require || exit 1
    echo; echo "The cluster:"
    before=$BAD
    places=$(k8s_enc_places "$(k8s_user_ns "$AIDC_K8S_USER")")
    while IFS='|' read -r what answer; do say "$what" "" "$answer"; done <<EOT
$places
EOT
    [ "$BAD" = "$before" ] || HOWTO="$K8S_ENC_HOWTO"
fi
# Conversations are copied to every synced machine, whose disks only they can see.
# Read as written: a machine that is off, or whose name does not resolve now, still has copies.
# shellcheck source=k8s/lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
PEERS=$(_k8s_cfg_json '.sync.peers' '[]' | jq -r 'map(.name // .address // "one with no name") | join(" ")' 2>/dev/null) \
    || PEERS="(sync.peers in your config is not a list)"
echo
[ -z "$PEERS" ] || printf 'Conversations are synced between: %s. Run aidc storage check on each: this cannot see their disks.\n\n' "$PEERS"
[ -z "$HOWTO" ] || printf 'On the cluster, %s\n\n' "$HOWTO"
if [ "$BAD" = 0 ]; then echo "All ${ALL} places seen from here are encrypted."; exit 0; fi
echo "${BAD} of ${ALL} places are not shown to be encrypted."
exit 1
