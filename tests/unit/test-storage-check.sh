#!/usr/bin/env bash
# Unit tests for aidc storage check (docs/design-14-encrypted-storage.md): what each kind of disk is
# judged to be, on made-up disks, since no one machine has them all. What matters most is that
# nothing unproven comes out as encrypted.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored); every tool asked about
# disks, and docker, is a stub first on PATH, and the tests refuse to run without them.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/storage-check-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
BIN="$SCRATCH/bin" SYS="$SCRATCH/sys" H="$SCRATCH/home"
mkdir -p "$BIN" "$SYS/class/block" "$SYS/fs/btrfs" "$H/.claude" "$SCRATCH/repo"
: > "$SCRATCH/swaps"

assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}

# The stubs answer from variables: MNT is "<source> <fstype>" for every path, MNT_FILE maps a path
# prefix to one ("<prefix> <source> <fstype>" a line, first match wins).
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$BIN/$1"; chmod +x "$BIN/$1"; }
# shellcheck disable=SC2016  # the stubs' own variables
{
stub findmnt '
while [ $# -gt 0 ]; do case "$1" in -T) p="$2"; shift 2 ;; -o) o="$2"; shift 2 ;; *) shift ;; esac; done
m="${MNT:-}"
if [ -n "${MNT_FILE:-}" ]; then while read -r pre rest; do case "$p" in "$pre"*) m="$rest"; break ;; esac; done < "$MNT_FILE"; fi
case "$o" in SOURCE) echo "${m% *}" ;; FSTYPE) echo "${m##* }" ;; esac'
stub zfs '[ "${ZFS:-}" != fail ] || exit 1; echo "${ZFS:-off}"'
stub docker '
case "$1" in
    context) echo "${CTX:-unix:///var/run/docker.sock}" ;;
    info) [ "${DOCKER_DOWN:-}" != 1 ] || exit 1; echo "${DOCKER_ROOT-/var/lib/docker}|${DOCKER_OS:-Ubuntu}|${DOCKER_ST:-[]}" ;;
    *) exit 1 ;;
esac'
stub uname 'case "${1:-}" in -r) echo "${UNAME_R:-6.8.0-generic}" ;; *) echo "${UNAME_S:-Linux}" ;; esac'
stub df 'printf "Filesystem x\n/dev/disk3s5 x\n"'
stub diskutil '[ -n "${DISKUTIL:-}" ] || exit 1; printf "%b\n" "$DISKUTIL"'
stub hdiutil 'printf "%b\n" "${HDIUTIL:-}"'
stub sysctl 'echo "${ARM:-0}"'
}
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$BIN"
export AIDC_SYSFS="$SYS" AIDC_PROC_SWAPS="$SCRATCH/swaps"
unset DOCKER_HOST AIDC_SYNCTHING_CONFIG XDG_STATE_HOME XDG_CONFIG_HOME
for t in findmnt zfs docker uname df diskutil hdiutil sysctl; do
    [ "$(command -v "$t")" = "$BIN/$t" ] || { echo "refusing to run: $t is not the stub"; exit 1; }
done

# disk <name> [<slave>...]: a made-up disk; crypt <name>: a LUKS layer on something.
disk() { local n="$1" s; shift; mkdir -p "$SYS/class/block/$n/slaves"; for s in "$@"; do mkdir -p "$SYS/class/block/$n/slaves/$s"; done; }
crypt() { disk "$1" "$2"; mkdir -p "$SYS/class/block/$1/dm"; echo "CRYPT-LUKS2-0123-$1" > "$SYS/class/block/$1/dm/uuid"; }
disk xsda1; disk xsdb1
crypt xdm0 xsda1; crypt xdm1 xsdb1
disk xlvm0 xdm0                       # a volume on an encrypted disk
disk xmd0 xdm0 xdm1                   # a RAID of two encrypted disks
disk xmd1 xdm0 xsdb1                  # one leg bare
disk zram0
disk loop77; mkdir -p "$SYS/class/block/loop77/loop"; echo "$SCRATCH/image" > "$SYS/class/block/loop77/loop/backing_file"
mkdir -p "$SYS/fs/btrfs/good/devices/xdm0" "$SYS/fs/btrfs/good/devices/xdm1" "$SYS/fs/btrfs/bad/devices/xlvm0" "$SYS/fs/btrfs/bad/devices/xsdb1"

# shellcheck source=../../scripts/lib/encryption.sh
. "$AIDC_ROOT/scripts/lib/encryption.sh"
# is <mount "source fstype">: the state alone.
is() { local r; r=$(MNT="$1" aidc_enc_path "$SCRATCH/repo"); echo "${r%% *}"; }

echo "=== Linux disks ==="
assert_eq "a LUKS disk" yes "$(is '/dev/xdm0 xfs')"
assert_eq "a volume built on one" yes "$(is '/dev/xlvm0 ext4')"
assert_eq "a RAID of encrypted disks" yes "$(is '/dev/xmd0 ext4')"
assert_eq "a RAID with one bare disk is a bare copy" no "$(is '/dev/xmd1 ext4')"
assert_eq "a plain disk" no "$(is '/dev/xsda1 ext4')"
assert_eq "a disk the system does not list" unknown "$(is '/dev/xnone ext4')"
assert_eq "a plain disk under WSL is Windows' to say" unknown "$(UNAME_R=5.15-microsoft-WSL2 is '/dev/xsda1 ext4')"
printf '%s\n' "$SCRATCH/image /dev/xdm0 ext4" "$SCRATCH /dev/loop77 ext4" > "$SCRATCH/map"; : > "$SCRATCH/image"
assert_eq "a file mounted as a disk is what the file is on" yes "$(MNT_FILE="$SCRATCH/map" is x)"
sed -i.bak 's/xdm0/xsda1/' "$SCRATCH/map"
assert_eq "...bare when that is" no "$(MNT_FILE="$SCRATCH/map" is x)"
crypt xint xsda1; echo CRYPT-INTEGRITY-x > "$SYS/class/block/xint/dm/uuid"
crypt xver xdm0; echo CRYPT-VERITY-x > "$SYS/class/block/xver/dm/uuid"
assert_eq "an integrity layer encrypts nothing" no "$(is '/dev/xint ext4')"
assert_eq "...nor does verity, but what is under it can" yes "$(is '/dev/xver ext4')"
echo "=== file systems ==="
assert_eq "ZFS with encryption" yes "$(ZFS=aes-256-gcm is 'pool/a zfs')"
assert_eq "ZFS without" no "$(ZFS=off is 'pool/a zfs')"
assert_eq "ZFS that does not answer" unknown "$(ZFS=fail is 'pool/a zfs')"
assert_eq "btrfs with every disk encrypted" yes "$(is '/dev/xdm1[/@home] btrfs')"
assert_eq "btrfs with one that is not, whichever the mount names" no "$(is '/dev/xlvm0[/@home] btrfs')"
assert_eq "memory" yes "$(is 'tmpfs tmpfs')"
assert_eq "gocryptfs" yes "$(is '/c fuse.gocryptfs')"
assert_eq "a network drive" unknown "$(is 'nas:/x nfs4')"
assert_eq "no answer at all" unknown "$(is ' ')"
mkdir -p "$SCRATCH/plain"; ln -s "$SCRATCH/plain" "$SCRATCH/link"; ln -s "$SCRATCH/nowhere" "$SCRATCH/dead"
printf '%s\n' "$SCRATCH/plain /dev/xsda1 ext4" "$SCRATCH /dev/xdm0 ext4" > "$SCRATCH/map2"
r=$(MNT_FILE="$SCRATCH/map2" aidc_enc_path "$SCRATCH/link"); assert_eq "a link is judged by where it leads" no "${r%% *}"
r=$(MNT_FILE="$SCRATCH/map2" aidc_enc_path "$SCRATCH/dead"); assert_eq "a link to nothing is not vouched for" unknown "${r%% *}"
r=$(MNT_FILE="$SCRATCH/map2" aidc_enc_path "$SCRATCH/plain/not/yet"); assert_eq "a folder not made yet, by where it would be" no "${r%% *}"

echo "=== the encrypted folder (storage.encrypted_dir) ==="
CH="$SCRATCH/cfghome"; E="$CH/crypt/aidc"; mkdir -p "$CH/.config/aidc" "$CH/crypt"
cfg() { printf '%b' "$1" > "$CH/.config/aidc/config.yaml"; }
state() { HOME="$CH" MNT="/dev/xdm0 xfs" aidc_storage_state; }
req() { HOME="$CH" MNT="${1:-/dev/xdm0 xfs}" aidc_storage_require 2>"$SCRATCH/err"; echo $?; }
cfg 'profile: multi\n'
assert_eq "not set: off" off "$(state)"
assert_eq "...and nothing is refused, on a plain disk" 0 "$(req '/dev/xsda1 ext4')"
cfg 'storage:\n  encrypted_dir: ""\n'
assert_eq "set to nothing is not set" off "$(state)"
cfg 'storage:\n  encrypted_dir: ~/crypt/aidc/   # mine\n'
assert_eq "locked: nothing under the mount point" "locked $E" "$(state)"
assert_eq "...is refused" 1 "$(req)"
assert_eq "...saying to unlock it" 1 "$(grep -c "Unlock its disk.*aidc storage setup" "$SCRATCH/err")"
mkdir -p "$E"
assert_eq "a folder without the marker is not the real one, on an encrypted disk or not" "locked $E" "$(state)"
: > "$E/.aidc-storage"
assert_eq "open" "open $E" "$(state)"
assert_eq "...is let through" 0 "$(req)"
assert_eq "the real folder on a plain disk is refused" 1 "$(req '/dev/xsda1 ext4')"
assert_eq "...saying why" 1 "$(grep -c "not shown to be encrypted: a plain disk" "$SCRATCH/err")"
assert_eq "one nothing can vouch for is refused" 1 "$(req 'nas:/x nfs4')"
r=$(_aidc_dev_of() { if [ "$1" = "$E" ]; then echo 7; else echo 8; fi; }; state)
assert_eq "the mount point itself is refused, open or not" "bad $E is where the encrypted disk is mounted: name a folder inside it ($E/aidc)" "$r"
r=$(AIDC_HOST_HOME=/home/someone; export AIDC_HOST_HOME; aidc_yq() { return 1; }; req '/dev/xsda1 ext4')
assert_eq "in the aidc-mcp container, which cannot see the disks, it is not judged" 0 "$r"
cfg 'storage:\n  encrypted_dir: crypt/aidc\n'
assert_eq "a path that is not a full one is refused" 1 "$(req)"
r=$(_aidc_has_yq() { return 1; }; cfg 'storage:\n  encrypted_dir: "~/crypt/aidc"\n'; state)
assert_eq "read without yq too" "open $E" "$r"
mkdir -p "$SCRATCH/evil/.aidc"; printf 'storage:\n  encrypted_dir: /tmp/x\n' > "$SCRATCH/evil/.aidc/config.yaml"; cfg 'profile: multi\n'
r=$(cd "$SCRATCH/evil" && HOME="$CH" load_config "$PWD" "$PWD" && state)
assert_eq "a repo's config does not set it" off "$r"
cfg 'storage:\n  encrypted_dir: ~/crypt/aidc\n'; rm "$E/.aidc-storage"
for c in "create x --repo $SCRATCH/repo --backend docker" "restart x --backend docker" "upgrade x --yes --backend docker" "kill x --backend docker" \
         "mcp start --backend docker" "sync setup" "sync prune --older-than 30d" "sync push-settings"; do
    # shellcheck disable=SC2086  # words
    out=$(cd "$SCRATCH/repo" && HOME="$CH" MNT='/dev/xdm0 xfs' bash "$AIDC_ROOT/scripts/aidc" $c </dev/null 2>&1); rc=$?
    assert_eq "locked: aidc ${c%% --*} refuses" "1 1" "$([ "$rc" != 0 ] && echo 1) $(printf '%s\n' "$out" | grep -c 'your encrypted folder is not there')"
done
assert_eq "...and nothing was made under the mount point or for Claude" "" "$(find "$E" "$CH/.claude" "$CH/aidc-audit" -mindepth 1 2>/dev/null)"
out=$(HOME="$CH" MNT='/dev/xdm0 xfs' bash "$AIDC_ROOT/scripts/aidc" storage check --backend docker 2>&1)
assert_eq "check works while locked, and says so" 1 "$(printf '%s\n' "$out" | grep -c "^your folder: .*locked, or not made yet")"

echo "=== a Mac ==="
export UNAME_S=Darwin
INT='   Protocol:   Apple Fabric\n   Device Location:   Internal'
assert_eq "FileVault on" yes "$(DISKUTIL="$INT\n   FileVault:   Yes (Unlocked)" is x)"
assert_eq "an M-series Mac's own disk without FileVault" yes "$(ARM=1 DISKUTIL="$INT\n   FileVault:   No" is x)"
assert_eq "an Intel one without" no "$(DISKUTIL="$INT\n   FileVault:   No" is x)"
assert_eq "an M-series Mac's external drive without" no "$(ARM=1 DISKUTIL='   Device Location:   External\n   FileVault:   No' is x)"
IMG='   Protocol:   Disk Image\n   Device Location:   External\n   FileVault:   No'
assert_eq "an encrypted disk image" yes "$(DISKUTIL="$IMG" HDIUTIL='=====\nimage-path      : /i.dmg\nimage-encrypted : TRUE\n/dev/disk3s5\tuuid\t/v' is x)"
assert_eq "an image listed after an encrypted one is not taken for it" unknown "$(DISKUTIL="$IMG" HDIUTIL='=====\nimage-path : /i\nimage-encrypted : TRUE\n/dev/disk9 x\n=====\n/dev/disk3s5 x' is x)"
assert_eq "a disk diskutil does not know" unknown "$(DISKUTIL='' is x)"
unset UNAME_S

echo "=== Docker ==="
d() { local r; r=$(MNT="${1:-/dev/xdm0 ext4}" aidc_enc_docker); echo "${r%% *}"; }
assert_eq "its folder on an encrypted disk" yes "$(d)"
assert_eq "...on a plain one" no "$(d '/dev/xsda1 ext4')"
assert_eq "Docker on another machine" unknown "$(DOCKER_HOST=ssh://elsewhere d)"
assert_eq "...by its context" unknown "$(CTX=tcp://10.0.0.1:2376 d)"
assert_eq "Docker that does not answer" unknown "$(DOCKER_DOWN=1 d)"
assert_eq "Docker that does not name its folder" unknown "$(DOCKER_ROOT='' d)"
printf '%s\n' "/var/lib/containerd /dev/xsda1 ext4" "/ /dev/xdm0 ext4" > "$SCRATCH/map3"
mkdir -p "$SCRATCH/none"
if [ -d /var/lib/containerd ]; then
    assert_eq "containerd's store counts when images are kept there" no \
        "$(MNT_FILE="$SCRATCH/map3" DOCKER_ST='[["driver-type","io.containerd.snapshotter.v1"]]' d)"
fi

mkdir -p "$SCRATCH/moved" "$H/.docker/desktop/vms"
printf '%s\n' "$SCRATCH/moved /dev/xsda1 ext4" "/ /dev/xdm0 ext4" > "$SCRATCH/map5"
dd_() { local r; r=$(HOME="$H" DOCKER_OS='Docker Desktop' MNT_FILE="$SCRATCH/map5" aidc_enc_docker); echo "${r%% *}"; }
assert_eq "Docker Desktop's disk file where it is by default" yes "$(dd_)"
printf '{\n  "DataFolder": "%s"\n}\n' "$SCRATCH/moved" > "$H/.docker/desktop/settings-store.json"
assert_eq "...moved to a plain drive in its settings" no "$(dd_)"
rm -r "$H/.docker"; assert_eq "...nowhere to be found" unknown "$(dd_)"

mkdir -p "$H/.colima/default"
vm_() { local r; r=$(HOME="$H" MNT_FILE="$SCRATCH/map5" _aidc_enc_docker_vm "/var/lib/docker|${2:-Ubuntu}|[]" "$1"); echo "${r%% *}"; }
assert_eq "Colima, known by its socket: its own folder" yes "$(vm_ "unix://$H/.colima/default/docker.sock")"
assert_eq "...another VM is not judged by Colima's folder left behind" unknown "$(vm_ "unix://$H/.rd/docker.sock")"
mkdir -p "$H/.orbstack/data"
assert_eq "OrbStack's folder without its disk file: cannot tell" unknown "$(vm_ "" OrbStack)"
: > "$H/.orbstack/data/data.img.raw"; assert_eq "...with it" yes "$(vm_ "" OrbStack)"
rm "$H/.orbstack/data/data.img.raw"; ln -s "$SCRATCH/moved/data.img" "$H/.orbstack/data/data.img"; : > "$SCRATCH/moved/data.img"
assert_eq "...linked from a plain drive" no "$(vm_ "" OrbStack)"
rm -r "$H/.colima" "$H/.orbstack"

echo "=== the command ==="
git init -q "$SCRATCH/repo"; export HOME="$H"; export GIT_CONFIG_NOSYSTEM=1
run() { bash "$AIDC_ROOT/scripts/aidc" storage check "$SCRATCH/repo" 2>&1; }
out=$(MNT='/dev/xdm0 ext4' run); rc=$?
assert_eq "all encrypted: exit 0, said" "0 yes" "$rc $(case "$out" in *"seen from here are encrypted."*) echo yes ;; esac)"
ln -s "$SCRATCH/plain" "$H/.claude/projects"
printf '%s\n' "$SCRATCH/plain /dev/xsda1 ext4" "/ /dev/xdm0 ext4" > "$SCRATCH/map4"
out=$(MNT_FILE="$SCRATCH/map4" run); rc=$?
assert_eq "one part of Claude's folder linked to a plain disk: exit 1, named" "1 yes" \
    "$rc $(case "$out" in *"NOT encrypted:  Claude's folder ($H/.claude/projects)"*"1 of "*) echo yes ;; esac)"
rm "$H/.claude/projects"
printf 'Filename Type Size Used Priority\n/dev/xsda1 partition 1 0 -2\n' > "$SCRATCH/swaps"
out=$(MNT='/dev/xdm0 ext4' run); rc=$?
assert_eq "bare swap is noted and does not count" "0 yes" "$rc $(case "$out" in *"swap is not shown to be encrypted"*) echo yes ;; esac)"
git -C "$SCRATCH/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m x
git -C "$SCRATCH/repo" worktree add -q "$SCRATCH/wt" -b wt
out=$(MNT='/dev/xdm0 ext4' bash "$AIDC_ROOT/scripts/aidc" storage check "$SCRATCH/wt" 2>&1)
assert_eq "a worktree's history is looked at too" yes "$(case "$out" in *"its git history ($SCRATCH/repo/.git)"*) echo yes ;; *) echo "$out" ;; esac)"
mkdir -p "$H/.config/aidc"
printf 'sync:\n  peers:\n    - {name: laptop, device_id: AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA, address: 192.168.1.2}\n    - {name: away, device_id: x, address: no-such-host.invalid}\n' > "$H/.config/aidc/config.yaml"
out=$(MNT='/dev/xdm0 ext4' run)
assert_eq "machines the conversations sync to are named" yes "$(case "$out" in *"synced between: laptop away."*) echo yes ;; *) echo "$out" ;; esac)"
echo "=== the command, with a cluster ==="
cat > "$BIN/kubectl" <<'STUB_STORAGE_KUBECTL'
#!/usr/bin/env bash
case "$*" in
    *"get storageclass"*)
        [ "${K_FORBID:-}" != 1 ] || { echo 'Error from server (Forbidden): storageclasses is forbidden' >&2; exit 1; }
        a='{}'; case "$*" in *"${K_BARE:-none}"*) ;; *) a='{"aidc/encrypted":"true"}' ;; esac
        printf '{"metadata":{"name":"c","creationTimestamp":"2026-01-01T00:00:00Z","annotations":%s},"provisioner":"p"}' "$a" ;;
    *"get nodes"*) [ "${K_NODES:-}" != junk ] || { echo 'not json'; exit 0; }
        echo 'Warning: something is deprecated' >&2; echo '{"items":[{"metadata":{"name":"n1","annotations":{"aidc/encrypted":"true"}}}]}' ;;
    *"get runtimeclass"*) echo '{}' ;;
esac
STUB_STORAGE_KUBECTL
chmod +x "$BIN/kubectl"
printf 'backend: kubernetes\nkubernetes: {context: lab, user: alice, storage_class: user-disk, session_storage_class: session-disk}\n' > "$H/.config/aidc/config.yaml"
out=$(MNT='/dev/xdm0 ext4' run); rc=$?
assert_eq "machine and cluster encrypted: exit 0" "0 yes" "$rc $(case "$out" in *"The cluster:"*"seen from here are encrypted."*) echo yes ;; *) echo "$out" ;; esac)"
out=$(MNT='/dev/xdm0 ext4' K_BARE=session-disk run); rc=$?
assert_eq "one class not declared: exit 1, with how to declare it" "1 yes" "$rc $(case "$out" in *"does not say"*"kubectl annotate storageclass"*) echo yes ;; *) echo "$out" ;; esac)"
out=$(MNT='/dev/xdm0 ext4' K_FORBID=1 run)
assert_eq "a missing right is said as that" yes "$(case "$out" in *"no right to read storage class user-disk: an admin runs aidc user add alice again"*) echo yes ;; *) echo "$out" ;; esac)"
out=$(MNT='/dev/xdm0 ext4' K_NODES=junk run); rc=$?
assert_eq "nodes' answer that cannot be read: not a pass" "1 yes" "$rc $(case "$out" in *"cannot read the nodes"*) echo yes ;; *) echo "$out" ;; esac)"
out=$(MNT='/dev/xdm0 ext4' K_BARE=session-disk bash "$AIDC_ROOT/scripts/aidc" storage check "$SCRATCH/repo" --backend docker 2>&1); rc=$?
assert_eq "--backend docker leaves the cluster out" "0 no" "$rc $(case "$out" in *"The cluster:"*) echo yes ;; *) echo no ;; esac)"
assert_eq "no such command: exit 2" 2 "$(bash "$AIDC_ROOT/scripts/aidc" storage shred >/dev/null 2>&1; echo $?)"

echo
echo "storage check: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
