#!/usr/bin/env bash
# The machine's encrypted folder (storage.encrypted_dir) on Docker: sessions' volumes in it, and
# mounts that fail rather than be made in the clear while it is locked. Sourced.

# shellcheck source=../lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=../lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=../lib/encryption.sh
. "$AIDC_SCRIPTS/lib/encryption.sh"

# _aidc_storage_takes_volumes: do sessions' volumes go into the folder? Not when Docker's own
# storage is encrypted already, nor when Docker runs in a VM (a Mac, Docker Desktop), whose
# volumes are in the VM's disk file and cannot be folders of this machine.
_aidc_storage_takes_volumes() {
    [ -n "$(aidc_storage_dir)" ] || return 1
    # The aidc-mcp container cannot see the machine: aidc mcp start answered for it.
    case "${AIDC_STORAGE_VOLUMES:-}" in yes) return 0 ;; no) return 1 ;; esac
    [ "$(uname -s)" != Darwin ] || return 1
    case "$(docker info -f '{{.OperatingSystem}}' 2>/dev/null)" in *"Docker Desktop"*|*OrbStack*) return 1 ;; esac
    case "$(aidc_enc_docker)" in yes*) return 1 ;; esac
}

# aidc_volume_create <label> <name>: one of the volumes sessions share. One that exists stays as
# it is, where it is (aidc storage move moves it).
aidc_volume_create() {
    local dir
    if ! _aidc_storage_takes_volumes; then docker volume create --label "$1" "$2" >/dev/null; return; fi
    aidc_storage_require || return 1
    dir="$(aidc_storage_dir)/docker/_shared/$2"
    aidc_mkdir_host "$dir" || return 1
    docker volume create --label "$1" --driver local -o type=none -o o=bind -o "device=${dir}" "$2" >/dev/null
}

# aidc_storage_strict_binds <compose file>: with the folder set, every folder of this machine is
# mounted in the form that fails when it is not there. The short form has Docker make it, root's
# and in the clear, when a container starts before the disk is unlocked. /tmp is left: a restart of
# the machine empties it, and there making the folder again is right.
aidc_storage_strict_binds() {
    [ -n "$(aidc_storage_dir)" ] || return 0
    _aidc_has_yq || { printf '[aidc] error: storage.encrypted_dir needs yq\n' >&2; return 1; }
    # The comments first: yq moves one that follows a rewritten entry into the next, and breaks it.
    aidc_yq '(.services[].volumes | select(. != null)) |= (... comments="") |
        (.services[].volumes[] | select(tag == "!!str" and test("^/") and (test("^/(tmp|var/run)/") | not))) |=
        (split(":") | {"type": "bind", "source": .[0], "target": .[1], "read_only": (.[2] == "ro"), "bind": {"create_host_path": false}})' \
        -i "$1" >/dev/null || { printf '[aidc] error: could not make the mounts in %s strict\n' "$1" >&2; return 1; }
}

# aidc_storage_session_volumes <compose file> <session>: a new session's volumes in the folder, and
# volumes for what it would write to its container's own layer: its Docker's storage, /tmp and
# /var/tmp. New sessions only: a volume that exists cannot be pointed elsewhere.
aidc_storage_session_volumes() {
    local file="$1" base v
    _aidc_storage_takes_volumes || return 0
    base="$(aidc_storage_dir)/docker/$2"
    # A killed session of this name whose files could not be removed: not this one's to inherit.
    aidc_storage_session_forget "$2" || return 1
    AIDC_VOL_SESSION="$2" aidc_yq '
        .volumes.inner-docker.name = "aidc-" + strenv(AIDC_VOL_SESSION) + "-inner-docker" |
        .volumes.tmp.name = "aidc-" + strenv(AIDC_VOL_SESSION) + "-tmp" |
        .volumes.var-tmp.name = "aidc-" + strenv(AIDC_VOL_SESSION) + "-var-tmp" |
        .services.dev.volumes += ["inner-docker:/var/lib/docker:rw", "tmp:/tmp:rw", "var-tmp:/var/tmp:rw"]' -i "$file" >/dev/null || return 1
    for v in $(aidc_yq '.volumes | to_entries | .[] | select(.value.external != true) | .key' "$file"); do
        aidc_mkdir_host "${base}/${v}" || { printf '[aidc] error: cannot make %s\n' "${base}/${v}" >&2; return 1; }
        AIDC_VOL="$v" AIDC_VOL_DIR="${base}/${v}" aidc_yq '
            .volumes[strenv(AIDC_VOL)].driver = "local" |
            .volumes[strenv(AIDC_VOL)].driver_opts = {"type": "none", "o": "bind", "device": strenv(AIDC_VOL_DIR)}' -i "$file" >/dev/null || return 1
    done
}

# _aidc_storage_image: an image of aidc's own to work as root in: this version's, or after an update
# without a rebuild, the newest there is.
_aidc_storage_image() {
    local i="aidc/audit:${AIDC_VERSION_TAG:-latest}"
    docker image inspect "$i" >/dev/null 2>&1 || i=$(docker images -q aidc/audit 2>/dev/null | head -1)
    [ -n "$i" ] && printf '%s\n' "$i"
}

# Works on /from and /to: each file's checksum, and each entry's kind, owner, mode and link.
# shellcheck disable=SC2016  # run by the container's shell
AIDC_STORAGE_ROOT_SH='set -eu; set -o pipefail
list() { cd "$1"; find . -type f -print0 | sort -z | xargs -0 -r cksum; find . -mindepth 1 -exec stat -c "%F %u:%g %a %N" {} + | sort; }
case "$1" in
    copy) cp -a /from/. /to/ ;;
    compare) list /from > /tmp/a; list /to > /tmp/b; cmp -s /tmp/a /tmp/b ;;
    empty) find /to -mindepth 1 -delete ;;
esac'

# aidc_storage_as_root ready | copy <from> <to> | compare <a> <b> | empty <folder>: on folders, or
# (the first of copy and compare) a Docker volume, whose files belong to other users.
aidc_storage_as_root() {
    local do="$1" img from=()
    img=$(_aidc_storage_image) || return 1
    case "$do" in
        ready) return 0 ;;
        empty) ;;
        *)  case "$2" in
                /*) from=(--mount "type=bind,src=$2,dst=/from,readonly") ;;
                *) from=(--mount "type=volume,src=$2,dst=/from,readonly") ;;
            esac
            shift ;;
    esac
    docker run --rm --network none -u 0 ${from[@]+"${from[@]}"} --mount "type=bind,src=$2,dst=/to" \
        --entrypoint sh "$img" -c "$AIDC_STORAGE_ROOT_SH" sh "$do" >/dev/null
}

# aidc_storage_session_forget <session>: remove a killed session's volumes' files, which Docker
# leaves when the volume goes, and which are mostly other users'.
aidc_storage_session_forget() {
    local base
    base=$(aidc_storage_dir)
    [ -n "$base" ] && [ -n "$1" ] || return 0
    aidc_resolve_local "${base}/docker/$1" >/dev/null 2>&1 || return 0
    [ -d "$AIDC_LOCAL_PATH" ] || return 0
    aidc_storage_as_root empty "${base}/docker/$1" 2>/dev/null && rmdir "$AIDC_LOCAL_PATH" 2>/dev/null \
        || { printf '[aidc] warning: could not remove %s, which holds what the session kept\n' "${base}/docker/$1" >&2; return 1; }
}

# The volumes that hold what sessions wrote and outlive them: the git agent's home and copies, and
# each session's Claude folder. (The accounts' logins and the Python versions are no repo's.)
AIDC_STORAGE_SHARED="aidc-git-home aidc-git-cred aidc-git-run aidc-git-requests aidc-claude-config"

# _aidc_volume_in_folder <name>: is that volume a folder in the encrypted folder?
_aidc_volume_in_folder() {
    case "$(docker volume inspect -f '{{.Options.device}}' "$1" 2>/dev/null)" in "$(aidc_storage_dir)"/*) return 0 ;; esac
    return 1
}

# aidc_storage_volumes_todo: the shared volumes to move, one a line.
aidc_storage_volumes_todo() {
    local v
    command -v docker >/dev/null 2>&1 && _aidc_storage_takes_volumes || return 0
    docker volume ls -q >/dev/null 2>&1 || { err "Docker does not answer: start it, so that its volumes can be moved too"; return 1; }
    for v in $AIDC_STORAGE_SHARED; do
        docker volume inspect "$v" >/dev/null 2>&1 || continue
        _aidc_volume_in_folder "$v" || printf '%s\n' "$v"
    done
}

# aidc_storage_volumes_busy <volumes>: the containers that keep them, or a folder that is moved, in
# use, and how to stop each. A stopped service of aidc's own is no obstacle: its start makes it again.
aidc_storage_volumes_busy() {
    local v c
    command -v docker >/dev/null 2>&1 || return 0
    {
        docker ps --filter label=aidc.session --format '{{.Label "aidc.session"}}' 2>/dev/null
        docker ps --format '{{.Names}}' --filter name='^aidc-mcp$' --filter name='^aidc-claude-broker$' --filter name='^aidc-git-(dev|squid)$' 2>/dev/null
        for v in $1; do docker ps -a --filter "volume=$v" --format '{{.Names}} {{.Label "aidc.session"}}' 2>/dev/null; done \
            | while read -r c v; do case "$c" in aidc-git-dev|aidc-git-squid|aidc-claude-broker) ;; *) echo "${v:-$c}/uses" ;; esac; done
    } | sort -u | while IFS= read -r c; do
        case "$c" in
            aidc-mcp) echo "the MCP server: aidc mcp stop --backend docker" ;;
            aidc-claude-broker) echo "the Claude account broker: aidc claude broker stop --backend docker" ;;
            git|git/uses) ;;
            aidc-git-dev|aidc-git-squid) echo "the git container: aidc git stop --backend docker" ;;
            */uses) echo "session ${c%/uses} keeps a volume that is moved: aidc kill ${c%/uses} (its own volumes cannot be moved)" ;;
            *) echo "session ${c} is running: aidc kill ${c}, or docker stop its containers" ;;
        esac
    done | sort -u
}

# aidc_storage_volumes_move <volumes>: each copied and compared, then made again as a folder.
aidc_storage_volumes_move() {
    local v dir label c
    for v in $1; do
        info "moving Docker's volume ${v}"
        dir="$(aidc_storage_dir)/docker/_shared/${v}"
        # A copy that was interrupted; the volume itself is still Docker's, or it would not be here.
        [ ! -d "$dir" ] || aidc_storage_as_root empty "$dir" || { err "could not clear an interrupted copy in ${dir}"; return 1; }
        mkdir -p "$dir" || return 1
        aidc_storage_as_root copy "$v" "$dir" && aidc_storage_as_root compare "$v" "$dir" \
            || { err "${v} and its copy differ, or it could not be copied; ${v} is as it was"; return 1; }
        case "$v" in aidc-claude-*) label=aidc.claude=volume ;; *) label=aidc.git=volume ;; esac
        # aidc's own services only, and by their full names: their start makes them again.
        for c in $(docker ps -a --filter "volume=$v" --format '{{.Names}}'); do
            case "$c" in aidc-git-dev|aidc-git-squid|aidc-claude-broker) docker rm "$c" >/dev/null || return 1 ;; esac
        done
        docker volume rm "$v" >/dev/null || { err "Docker would not let go of ${v}; it is as it was"; return 1; }
        docker volume create --label "$label" --driver local -o type=none -o o=bind -o "device=${dir}" "$v" >/dev/null \
            || { err "${v}'s files are in ${dir}, but the volume could not be made again: aidc git start and aidc claude broker start make it from them"; return 1; }
    done
}
# shellcheck disable=SC2034  # read by lib/storage-move.sh and lib/encryption.sh
AIDC_STORAGE_VOLUMES_TODO=aidc_storage_volumes_todo AIDC_STORAGE_VOLUMES_BUSY=aidc_storage_volumes_busy \
    AIDC_STORAGE_VOLUMES_MOVE=aidc_storage_volumes_move AIDC_ENC_DOCKER_ASK=aidc_storage_docker \
    AIDC_STORAGE_AS_ROOT=aidc_storage_as_root

# aidc_storage_docker: aidc_enc_docker's answer, saying what of it is in the folder. A volume in the
# folder is encrypted; what a session writes outside its volumes (a package it installs) and its
# containers' logs are in Docker's storage all the same, so the answer stays no (SEC-10).
aidc_storage_docker() {
    local r v vols out=""
    r=$(aidc_enc_docker)
    case "$r" in no*) ;; *) echo "$r"; return 0 ;; esac
    if ! _aidc_storage_takes_volumes; then echo "$r"; return 0; fi
    case "$(aidc_storage_state)" in open*) ;; *) echo "$r"; return 0 ;; esac
    vols=$(docker volume ls -q 2>/dev/null) || { echo "unknown Docker does not say which volumes it has"; return 0; }
    for v in $(printf '%s\n' "$vols" | grep -E "^(aidc-.*-(dev-home|state|aidc-log|squid-log|inner-docker|tmp|var-tmp)|aidc-sovl-.*|$(printf '%s' "$AIDC_STORAGE_SHARED" | tr ' ' '|'))$"); do
        _aidc_volume_in_folder "$v" || out="${out:+${out} }${v}"
    done
    if [ -n "$out" ]; then echo "no volumes not in your encrypted folder: ${out} (aidc storage move; a session's own go with aidc kill)"
    else echo "${r}; sessions' homes, /tmp and own Docker are in your encrypted folder, what they install elsewhere and their logs are not"; fi
}
