#!/usr/bin/env bash
# desc: Keep what aidc stores on encrypted disks: check, setup, move, unlock, lock, keys.
#
# Usage: aidc storage check [<repo path>] | setup [<folder>|--cluster] | move [--yes] | unlock | lock | keys

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=docker/storage.sh
. "$AIDC_SCRIPTS/docker/storage.sh"
# shellcheck source=lib/storage-move.sh
. "$AIDC_SCRIPTS/lib/storage-move.sh"

usage() {
    cat <<'EOT'
aidc storage check [<repo path>]
aidc storage setup [<folder>]
aidc storage move [--yes]
aidc storage setup --cluster
aidc storage unlock [--recovery] | lock [--yes]
aidc storage keys [keep|forget|hold|release|passphrase|replace] [--recovery]

On this machine:

setup: make a folder inside your encrypted disk ready (~/crypt/aidc, say) and name it in your
config (storage.encrypted_dir). From then on aidc refuses to run while it is locked, and new
Docker sessions keep their volumes in it. Moves nothing.

move: put what aidc and Claude already keep on this machine into it, with a link where each was:
Claude's folder and settings, the audit records, the MCP server's state, the sync database, and on
Linux Docker's shared volumes. It shows the list and asks, compares every copy with its original,
and asks again before removing the originals. Everything that writes there has to be stopped first;
it names what is. --yes answers the first question only.

check: says, for each place on this machine and, when you have one, your cluster that holds a repo's content, whether its disk is encrypted:
the repo (the one you are in, unless you name another), Claude's folder, the audit records,
Docker's storage, /tmp, and the sync database when there is one; on the cluster your disks and
the nodes' own. --backend docker leaves the cluster out. Changes nothing.

"cannot tell" means just that: aidc found nothing that says either way. Swap is shown for you to
judge and does not count.

storage.encrypted_dir in your config names a folder inside an encrypted mount for what aidc and
Claude keep on this machine. While it is locked aidc refuses what would write here.

The machines your conversations sync to are named, not checked: run it on each.

Your encrypted storage on the cluster, once an admin has given you it (aidc user add <you>
--encrypted; a self-run cluster with ZFS):

setup --cluster: makes its key, under a passphrase of yours, and the storage. It shows a recovery
key once: with that and the passphrase both lost, your data is lost.

unlock: opens it, after a restart of the server or a lock, and starts what a lock stopped. With
--recovery it takes the recovery key instead of the passphrase.

lock: stops all your sessions there, your git container and MCP server, and closes it.

keys: says who has your key. keep: this machine does from now on, and sends it by itself, from your
crontab, when it finds the storage locked after a restart; forget: it stops. hold: aidc does, on
the cluster itself, and your storage opens with no machine of yours on (an admin of the cluster can
then read the key at any time); release: it stops. With neither, it waits for you.
passphrase: changes it. replace: a new key and recovery key, when one may have been seen.

Exits 0 when every place seen from here is encrypted, 1 when one is not or cannot be told.
EOT
}

case "${1:-}" in
    setup) for a in "$@"; do case "$a" in --cluster) CLUSTER=1 ;; -h|--help) usage; exit 0 ;; esac; done ;;
    unlock|lock|keys) for a in "$@"; do case "$a" in -h|--help) usage; exit 0 ;; esac; done; CLUSTER=1 ;;
esac
case " $* " in " move "*" --cluster "*) die "a user's storage on the cluster is moved by its admin: aidc user move <user>" ;; esac
if [ "${CLUSTER:-0}" = 1 ]; then
    [ "${AIDC_BACKEND_FLAG:-}" != docker ] || die "aidc storage $1 is about your storage on the cluster: drop --backend docker"
    exec bash "$AIDC_SCRIPTS/k8s/storage.sh" "$@"
fi
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    check) shift ;;
    setup)
        shift
        case "${1:-}" in -h|--help) usage; exit 0 ;; -*) die "aidc storage setup: unknown option $1" ;; esac
        [ $# -le 1 ] || die "one folder (got: $*)"
        aidc_storage_setup "${1:-}"; exit $? ;;
    move)
        shift; yes=0
        case "${1:-}" in -h|--help) usage; exit 0 ;; --yes) yes=1; shift ;; esac
        [ $# = 0 ] || die "aidc storage move: unknown argument $1"
        load_config
        aidc_storage_move "$yes"; exit $? ;;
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
        note) printf '%-15s %s%s %s\n' "note:" "$1" "${2:+ ($2)}" "${3#* }"; return 0 ;;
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
say "Docker's storage" "" "$(aidc_storage_docker)"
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
