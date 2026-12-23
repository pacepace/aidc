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

# aidc_storage_session_forget <session>: remove a killed session's volumes' files, which Docker
# leaves when the volume goes. Many are not this user's, so a container of aidc's own does it.
aidc_storage_session_forget() {
    local base
    base=$(aidc_storage_dir)
    [ -n "$base" ] && [ -n "$1" ] || return 0
    aidc_resolve_local "${base}/docker/$1" >/dev/null 2>&1 || return 0
    [ -d "$AIDC_LOCAL_PATH" ] || return 0
    docker run --rm --network none --entrypoint rm --mount "type=bind,src=${base}/docker,dst=/volumes" \
        "aidc/audit:${AIDC_VERSION_TAG:-latest}" -rf -- "/volumes/$1" >/dev/null 2>&1 || true
    [ ! -d "$AIDC_LOCAL_PATH" ] || { printf '[aidc] warning: could not remove %s\n' "${base}/docker/$1" >&2; return 1; }
}
