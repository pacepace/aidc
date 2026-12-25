#!/usr/bin/env bash
# aidc-copy-claims <folder>: copies every volume mounted at <folder>/old/<n> into <folder>/new/<n>
# and compares the two (aidc user move, scripts/k8s/user-move.sh). Run as root in a pod of its own,
# with nothing else using them. What is in new/ from a copy that stopped is replaced; old/ is only
# read. Exits 0 when every copy is the same.
set -euo pipefail
export LC_ALL=C
if [ -d /dev/shm ]; then export TMPDIR=/dev/shm; fi   # what sort sets aside holds file names: never on the node's disk

# contents <folder>: a line for each thing in it: kind, mode, owner, time, size, link and content.
# A folder's size and link count are the file system's own business; a socket is nobody's data.
contents() (
    cd "$1"
    find . ! -type s -printf '%p\0%y %m %U %G %T@ %l\0' | tr '\n\0' ' \n' | paste - - | sort
    find . -type f -printf '%p\0%s %n\0' | tr '\n\0' ' \n' | paste - - | sort
    if [ ${#ACLS[@]} != 0 ] && command -v getfacl >/dev/null 2>&1; then find . ! -type l -print0 | sort -z | xargs -0 -r getfacl -s -n; fi
    find . -type f -print0 | sort -z | xargs -0 -r sha256sum -z | tr '\n\0' ' \n' | sort -k2
)

copy_one() {
    local old="$1" new="$2" a b
    find "$new/" -mindepth 1 -delete
    # Asked for only where there are any: on a disk without them tar says so for every single file.
    ACLS=()
    if ! command -v getfacl >/dev/null 2>&1 || [ -n "$(getfacl -R -p -s "$old" 2>/dev/null | head -c 1)" ]; then ACLS=(--acls); fi
    tar -C "$old" --format=posix --xattrs --xattrs-include='*' ${ACLS[@]+"${ACLS[@]}"} --numeric-owner --sparse --warning=no-file-ignored -cf - . \
        | tar -C "$new" --xattrs --xattrs-include='*' ${ACLS[@]+"${ACLS[@]}"} --numeric-owner --same-permissions --delay-directory-restore -xf -
    a=$(contents "$old" | sha256sum) && b=$(contents "$new" | sha256sum) || return 1
    [ "$a" = "$b" ] || { echo "not the same:" >&2; diff <(contents "$old") <(contents "$new") | head -20 >&2; return 1; }
}

root="${1:?aidc-copy-claims: a folder}"
# All of them before the first is copied: a full volume does not fit one of its own size (a copy takes
# a little more), and the rest can be half an hour's work.
full=0
for old in "$root"/old/*; do
    n="${old##*/}"; [ -d "$root/new/$n" ] || continue
    has=$(du -sk "$old/" | cut -f1) size=$(df -Pk "$root/new/$n" | awk 'NR == 2 { print $2 }')
    [ $((has * 105 / 100)) -gt "$size" ] || continue
    echo "${n} is too full to copy: $((has / 1024)) MiB, and its new volume holds $((size / 1024)) MiB. Give the claim ${n} (not ${n}-enc) more room, then move again: kubectl patch pvc ${n} --type=merge -p '{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"<size>\"}}}}' in their namespace" >&2; full=1
done
[ "$full" = 0 ] || exit 1
for old in "$root"/old/*; do
    n="${old##*/}"
    [ -d "$root/new/$n" ] || { echo "aidc-copy-claims: no new volume for ${n}" >&2; exit 1; }
    copy_one "$old" "$root/new/$n" || { echo "failed ${n}" >&2; exit 1; }
    echo "copied ${n}: $(du -sh "$old/" | cut -f1), compared"
done
