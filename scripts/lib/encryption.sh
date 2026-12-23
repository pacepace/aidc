#!/usr/bin/env bash
# Whether what holds a path is encrypted (docs/design-14-encrypted-storage.md). Reads only.
#
# Every answer is one line, "<state> <why>": state is yes, no or unknown. unknown is an answer of
# its own and callers treat it as "not shown to be encrypted": a wrong yes would let a repo that
# requires encryption onto a bare disk.
#
# Bash 3.2 compatible. AIDC_SYSFS and AIDC_PROC_SWAPS point the tests at made-up ones.

# shellcheck source=config.sh
declare -F aidc_host_home >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/config.sh"
# shellcheck source=common.sh
declare -F aidc_mcp_state_dir >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# aidc_enc_block <device>: a block device. Encrypted when it is a crypt layer, or when everything
# it is built from is (one bare leg of a RAID or a volume group is a bare copy of the data).
aidc_enc_block() {
    local sys="${AIDC_SYSFS:-/sys}/class/block" dev name uuid s sub any=""
    dev=$(readlink -f "$1" 2>/dev/null) || dev="$1"
    name="${dev##*/}"
    [ -e "${sys}/${name}" ] || { echo "unknown no such disk here: $1"; return 0; }
    uuid=$(cat "${sys}/${name}/dm/uuid" 2>/dev/null || true)
    # dm-integrity and dm-verity carry the CRYPT- prefix too and encrypt nothing: judged by what
    # is under them.
    case "$uuid" in CRYPT-LUKS*|CRYPT-PLAIN*|CRYPT-BITLK*|CRYPT-FVAULT2*|CRYPT-TCRYPT*|CRYPT-LOOPAES*) echo "yes encrypted disk ($1)"; return 0 ;; esac
    case "$name" in
        zram*) echo "yes in memory"; return 0 ;;
        loop*)
            s=$(cat "${sys}/${name}/loop/backing_file" 2>/dev/null || true)
            [ -n "$s" ] || { echo "unknown a loop device with no file: $1"; return 0; }
            aidc_enc_path "$s"; return 0 ;;
    esac
    for s in "${sys}/${name}/slaves/"*; do
        [ -e "$s" ] || continue
        any=1
        sub=$(aidc_enc_block "/dev/${s##*/}")
        case "$sub" in yes*) ;; no*) echo "no a plain disk ($1)"; return 0 ;; *) echo "$sub"; return 0 ;; esac
    done
    if [ -n "$any" ]; then echo "yes encrypted disk ($1)"; return 0; fi
    # WSL's disks are files on a Windows drive, which only Windows can speak for.
    case "$(uname -r)" in
        *[Mm]icrosoft*) echo "unknown WSL's disk is a file on Windows: is BitLocker on for its drive?" ;;
        *) echo "no a plain disk ($1)" ;;
    esac
}

# _aidc_enc_btrfs <device>: btrfs spans devices and the mount names one of them.
_aidc_enc_btrfs() {
    local fs="${AIDC_SYSFS:-/sys}/fs/btrfs" name d one
    name=$(readlink -f "$1" 2>/dev/null) || name="$1"
    for d in "$fs"/*/devices/"${name##*/}"; do
        [ -e "$d" ] || continue
        for one in "${d%/*}"/*; do
            one=$(aidc_enc_block "/dev/${one##*/}")
            case "$one" in yes*) ;; *) echo "$one"; return 0 ;; esac
        done
        echo "yes encrypted disk ($1)"; return 0
    done
    echo "unknown cannot see which disks this btrfs is on ($1)"
}

_aidc_enc_mac() { # <path>
    local dev info img
    dev=$(df -P "$1" 2>/dev/null | awk 'NR == 2 { print $1 }')
    info=$(diskutil info "$dev" 2>/dev/null) || { echo "unknown diskutil does not know ${dev:-this disk}"; return 0; }
    if printf '%s\n' "$info" | grep -E '^ *(FileVault|Encrypted): *Yes' >/dev/null; then
        echo "yes FileVault or an encrypted volume (${dev})"; return 0
    fi
    if printf '%s\n' "$info" | grep -E '^ *Protocol: *Disk Image' >/dev/null; then
        # hdiutil lists each image's settings, then its devices: the block our device is in.
        img=$(hdiutil info 2>/dev/null | awk -v d="$dev" '
            /^=====/ { enc = ""; path = "" }
            /^image-path/ { sub(/^[^:]*: */, ""); path = $0 }
            /^image-encrypted/ { enc = tolower($NF) }
            $1 == d { print enc " " path; exit }')
        case "$img" in
            "true "*) echo "yes encrypted disk image (${img#true })" ;;
            "false /"*) aidc_enc_path "${img#false }" ;;
            *) echo "unknown a disk image hdiutil does not describe (${dev})" ;;
        esac
        return 0
    fi
    # An M-series Mac encrypts its own disk whether or not FileVault is on.
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ] \
            && printf '%s\n' "$info" | grep -E '^ *Device Location: *Internal' >/dev/null; then
        echo "yes this Mac's own disk (M-series; FileVault is off)"; return 0
    fi
    echo "no FileVault is off (${dev})"
}

# aidc_enc_path <path>: what the path is stored on, links followed; a path not made yet is judged
# by the folder it would be made in.
aidc_enc_path() {
    local p="$1" src fs v
    while [ ! -e "$p" ] && [ ! -L "$p" ] && [ "$p" != / ]; do p=$(dirname "$p"); done
    [ -e "$p" ] || { echo "unknown a link to nothing: ${p}"; return 0; }
    if [ "$(uname -s)" = Darwin ]; then _aidc_enc_mac "$p"; return 0; fi
    p=$(readlink -f "$p")
    command -v findmnt >/dev/null 2>&1 || { echo "unknown findmnt is not here to ask"; return 0; }
    src=$(findmnt -n -T "$p" -o SOURCE 2>/dev/null | tail -n1)
    fs=$(findmnt -n -T "$p" -o FSTYPE 2>/dev/null | tail -n1)
    src="${src%%\[*}"
    case "$fs" in
        zfs)
            v=$(zfs get -H -o value encryption "$src" 2>/dev/null) || v=""
            case "$v" in
                off) echo "no ZFS without encryption (${src})" ;;
                ""|-) echo "unknown ZFS does not say (${src})" ;;
                *) echo "yes ZFS encryption (${src})" ;;
            esac ;;
        tmpfs|ramfs) echo "yes in memory" ;;
        ecryptfs|fuse.gocryptfs|fuse.cryfs|fuse.encfs) echo "yes ${fs#fuse.} (${src})" ;;
        btrfs) _aidc_enc_btrfs "$src" ;;
        "") echo "unknown nothing says what holds ${p}" ;;
        *) case "$src" in
               /dev/*) aidc_enc_block "$src" ;;
               *) echo "unknown a ${fs} mount: only its server can say (${src})" ;;
           esac ;;
    esac
}

# _aidc_enc_docker_vm <docker info> <docker socket>: Docker in a VM of its own keeps everything in a disk file, which
# Docker Desktop's settings can put on any drive. A product not known here is not guessed at.
_aidc_enc_docker_vm() {
    local f d
    case "$1|$2" in
        *OrbStack*)   # the disk file itself, not its folder: that stays behind when the disk is moved
            set -- "$HOME/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data"/data.img* "$HOME/.orbstack/data"/data.img* ;;
        *"Docker Desktop"*)
            for f in "$HOME/Library/Group Containers/group.com.docker/settings-store.json" \
                     "$HOME/Library/Group Containers/group.com.docker/settings.json" \
                     "$HOME/.docker/desktop/settings-store.json" "$HOME/.docker/desktop/settings.json"; do
                [ -f "$f" ] || continue
                d=$(sed -nE 's/.*"[Dd]ataFolder"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' "$f" | head -n1)
                [ -z "$d" ] || { aidc_enc_path "$d"; return 0; }
            done
            set -- "$HOME/Library/Containers/com.docker.docker/Data/vms" "$HOME/.docker/desktop/vms" ;;
        *"/colima/"*|*"/.colima/"*)   # its socket is in <its folder>/<profile>/, its disks beside that
            d="${2#unix://}"; d="${d%/*}"; set -- "${d%/*}" ;;
        *) echo "unknown aidc does not know where this Docker VM keeps its disk"; return 0 ;;
    esac
    for d in "$@"; do
        if [ -e "$d" ]; then aidc_enc_path "$d"; return 0; fi
    done
    echo "unknown cannot find the disk file of Docker's VM"
}

# aidc_enc_docker: where Docker keeps volumes, containers and their logs.
aidc_enc_docker() {
    local host root one
    host="${DOCKER_HOST:-$(docker context inspect -f '{{.Endpoints.docker.Host}}' 2>/dev/null || true)}"
    case "$host" in tcp:*|ssh:*|http*) echo "unknown Docker runs on another machine (${host})"; return 0 ;; esac
    root=$(docker info -f '{{.DockerRootDir}}|{{.OperatingSystem}}|{{json .DriverStatus}}' 2>/dev/null) \
        || { echo "unknown Docker does not answer"; return 0; }
    case "$(uname -s)|$root" in
        Darwin*|*"|Docker Desktop|"*) _aidc_enc_docker_vm "$root" "$host"; return 0 ;;
    esac
    case "$root" in
        *io.containerd.snapshotter*)
            one=$(aidc_enc_path /var/lib/containerd)
            case "$one" in yes*) ;; *) echo "$one"; return 0 ;; esac ;;
    esac
    case "$root" in /*) ;; *) echo "unknown Docker does not say where it keeps things"; return 0 ;; esac
    aidc_enc_path "${root%%|*}"
}

# aidc_enc_swap: "<state> <why>" for each swap area; nothing when there is none. A Mac encrypts its
# own swap always.
aidc_enc_swap() {
    local f type _
    [ -r "${AIDC_PROC_SWAPS:-/proc/swaps}" ] || return 0
    while read -r f type _; do
        case "$type" in
            file) aidc_enc_path "$f" ;;
            partition) aidc_enc_block "$f" ;;
        esac
    done < "${AIDC_PROC_SWAPS:-/proc/swaps}"
}

_aidc_enc_place() { # <what> <path>
    AIDC_ENC_PLACES="${AIDC_ENC_PLACES}$1|$2
"
}

# aidc_enc_places <repo or ""> <audit dir> [<workspace>]: the places on this machine that hold a repo's content,
# "<what>|<path>" a line, in AIDC_ENC_PLACES and on stdout. Docker's storage is asked apart.
aidc_enc_places() {
    local home common d
    home=$(aidc_host_home)
    AIDC_ENC_PLACES=""
    if [ -n "$1" ]; then
        _aidc_enc_place "the repo" "$1"
        # A worktree's history is in its main repository, which can be on another disk.
        common=$(cd "$1" && git rev-parse --git-common-dir 2>/dev/null) || common=""
        case "$common" in /*) case "$common" in "$1"/*) ;; *) _aidc_enc_place "its git history" "$common" ;; esac ;; esac
    fi
    if [ -n "${3:-}" ] && [ "$3" != "$1" ]; then _aidc_enc_place "the workspace" "$3"; fi
    _aidc_enc_place "Claude's folder" "${home}/.claude"
    # Any part of it can be a link to another disk, one repo's conversations too.
    for d in "${home}/.claude"/* "${home}/.claude/projects"/*; do
        if [ -L "$d" ]; then _aidc_enc_place "Claude's folder" "$d"; fi
    done
    _aidc_enc_place "Claude's settings and prompts" "${home}/.claude.json"
    _aidc_enc_place "audit records" "$2"
    # Every session copies its conversation here for the MCP server, whether one runs or not.
    _aidc_enc_place "the MCP server's copies of conversations" "$(aidc_mcp_state_dir)"
    # Originals aidc storage move left until their owner says to remove them.
    while IFS='|' read -r _ d _ _; do
        [ ! -e "${d}${AIDC_STORAGE_LEFT}" ] || _aidc_enc_place "the original aidc storage move left" "${d}${AIDC_STORAGE_LEFT}"
    done <<EOF_LEFT
$(AIDC_AUDIT_DIR="$2" aidc_storage_items)
EOF_LEFT
    # A session's scratch files are in this machine's /tmp only while share_scratchpad is on.
    [ "${AIDC_SHARE_SCRATCHPAD:-true}" = false ] || _aidc_enc_place "temporary files" /tmp
    while IFS='|' read -r _ d; do
        if [ -d "$d" ]; then _aidc_enc_place "sync database" "$d"; fi
    done <<EOF_SYNC
$(aidc_sync_db_dirs)
EOF_SYNC
    printf '%s' "$AIDC_ENC_PLACES"
}

# What aidc storage move renames an original to when the link takes its place.
AIDC_STORAGE_LEFT=".before-aidc-storage"

# aidc_sync_db_dirs: "<name in the encrypted folder>|<folder>" a line, each place Syncthing keeps
# its database and keys, there or not.
aidc_sync_db_dirs() {
    local home
    home=$(aidc_host_home)
    printf '%s\n' "syncthing|${XDG_STATE_HOME:-${home}/.local/state}/syncthing" \
        "syncthing-config|${XDG_CONFIG_HOME:-${home}/.config}/syncthing" \
        "syncthing-app|${home}/Library/Application Support/Syncthing"
    [ -z "${AIDC_SYNCTHING_CONFIG:-}" ] || printf 'syncthing-own|%s\n' "$(dirname "$AIDC_SYNCTHING_CONFIG")"
}

# aidc_storage_items: "<what>|<where it is>|<name in the folder>|<dir or file>" a line: what is kept
# on this machine for as long as it is used. aidc storage move moves these, and
# aidc_enc_places looks for what a move of them left.
aidc_storage_items() {
    local home name d
    home=$(aidc_host_home)
    printf '%s\n' "Claude's folder|${home}/.claude|claude|dir" \
        "Claude's settings and prompts|${home}/.claude.json|claude.json|file" \
        "audit records|${AIDC_AUDIT_DIR%/}|audit|dir" \
        "the MCP server's copies of conversations|$(aidc_mcp_state_dir)|aidc-mcp|dir"
    aidc_sync_db_dirs | awk -F'|' '!seen[$2]++' | while IFS='|' read -r name d; do
        if [ -d "$d" ] || [ -e "${d}${AIDC_STORAGE_LEFT}" ]; then printf 'sync database|%s|%s|dir\n' "$d" "$name"; fi
    done
}

# aidc_enc_required <repo> <workspace or "">: does the repo (from any folder inside it), or one
# beside it in the workspace the session is given whole, or the user's own config (load_config, run before), require encryption? Names who.
aidc_enc_required() {
    local f top
    top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || top="$1"
    for f in "$1/.aidc/config.yaml" "$top/.aidc/config.yaml" ${2:+"$2/.aidc/config.yaml" "$2"/*/.aidc/config.yaml}; do
        if [ -f "$f" ] && _aidc_requires_encryption "$f"; then printf '%s' "${f%/.aidc/config.yaml}"; return 0; fi
    done
    [ "${AIDC_REQUIRE_ENCRYPTION:-false}" = true ] || return 1
    printf 'your aidc config'
}

# aidc_enc_refusals <repo> <audit dir> <workspace>: each place on this machine not shown to be encrypted,
# "  <what> (<path>): <why>" a line; nothing when all are.
aidc_enc_refusals() {
    local what path r
    aidc_enc_places "$1" "$2" "$3" >/dev/null
    while IFS='|' read -r what path; do
        [ -n "$what" ] || continue
        r=$(aidc_enc_path "$path")
        case "$r" in yes*) ;; *) printf '  %s (%s): %s\n' "$what" "$path" "${r#* }" ;; esac
    done <<EOF_PLACES
$AIDC_ENC_PLACES
EOF_PLACES
    # Docker's own answer (docker/storage.sh, when loaded) counts volumes in the encrypted folder.
    r=$("${AIDC_ENC_DOCKER_ASK:-aidc_enc_docker}")
    case "$r" in yes*) ;; *) printf "  Docker's storage: %s\n" "${r#* }" ;; esac
}

# aidc_enc_require <repo> <workspace>: return 1, having said why, when encrypted storage is asked
# for (after load_config) and a place on this machine is not shown to be encrypted.
aidc_enc_require() {
    local who bare
    who=$(aidc_enc_required "$1" "$2") || return 0
    if [ -n "${AIDC_HOST_HOME:-}" ] && [ "$AIDC_HOST_HOME" != "$HOME" ]; then
        printf '[aidc] error: %s requires encrypted storage, and this machine'"'"'s disks cannot be examined from the aidc-mcp container: run aidc create on the machine itself\n' "$who" >&2
        return 1
    fi
    bare=$(aidc_enc_refusals "$1" "$AIDC_AUDIT_DIR" "$2")
    if [ -z "$bare" ]; then printf '[aidc] storage: encrypted, as %s requires\n' "$who" >&2; return 0; fi
    printf '[aidc] error: %s requires encrypted storage (require_encryption), and these are not shown to be encrypted:\n%s\n' "$who" "$bare" >&2
    printf '[aidc] put each on an encrypted disk (share_scratchpad: false takes /tmp off the list); aidc storage check shows them again\n' >&2
    return 1
}

# ---- the machine's encrypted folder (storage.encrypted_dir) ------------------

# The file that says a folder is the real one. Whether the path is encrypted cannot say it: on an
# M-series Mac the empty mount point left by a locked volume is on an encrypted disk too.
AIDC_STORAGE_MARKER=".aidc-storage"

_aidc_dev_of() { stat -c %d "$1" 2>/dev/null || stat -f %d "$1" 2>/dev/null; }

# aidc_storage_state: one line, "<state> <why>". off: not set. open: ready to be written to.
# locked: not there, which is what a locked volume looks like. bad: there, and not fit for use.
aidc_storage_state() {
    local dir r
    dir=$(aidc_storage_dir)
    [ -n "$dir" ] || { echo "off"; return 0; }
    case "$dir" in /*) ;; *) echo "bad storage.encrypted_dir is not a full path: ${dir}"; return 0 ;; esac
    # What a locked volume leaves is its mount point. Links into that would be written through, in
    # the clear; into a folder below it they lead nowhere, and nothing is written.
    if [ -d "$dir" ] && [ "$(_aidc_dev_of "$dir")" != "$(_aidc_dev_of "$(dirname "$dir")")" ]; then
        echo "bad ${dir} is where the encrypted disk is mounted: name a folder inside it (${dir}/aidc)"; return 0
    fi
    [ -f "${dir}/${AIDC_STORAGE_MARKER}" ] || { echo "locked ${dir}"; return 0; }
    r=$(aidc_enc_path "$dir")
    case "$r" in yes*) echo "open ${dir}" ;; *) echo "bad ${dir} is not shown to be encrypted: ${r#* }" ;; esac
}

# aidc_storage_require: return 1, having said why, when the folder is set and cannot be written to
# now. For every command that writes on this machine, before it does.
aidc_storage_require() {
    local r
    # In the aidc-mcp container the machine's disks cannot be seen. It does not start while the
    # folder is locked, and running it keeps the folder's disk from being closed.
    if [ -n "${AIDC_HOST_HOME:-}" ] && [ "$AIDC_HOST_HOME" != "$HOME" ]; then return 0; fi
    r=$(aidc_storage_state)
    case "$r" in
        off|open*) return 0 ;;
        locked*) printf '[aidc] error: your encrypted folder is not there: %s (storage.encrypted_dir). Unlock its disk and run this again; if you have not made it yet: aidc storage setup\n' "${r#* }" >&2 ;;
        *) printf '[aidc] error: %s (storage.encrypted_dir)\n' "${r#* }" >&2 ;;
    esac
    return 1
}
