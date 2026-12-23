#!/usr/bin/env bash
# aidc storage setup and move (docs/design-14-encrypted-storage.md): make the machine's encrypted
# folder ready, and put what aidc and Claude keep here into it, with a link where each was.
#
# The order is what makes an interruption harmless: copy beside the target, compare, rename the
# copy into place, rename the original aside, link. Until the originals are removed, on a yes,
# nothing that was here is gone; run again, it goes on from where it stopped.
#
# Bash 3.2 compatible. Sourced by cmd-storage.sh after lib/config.sh and lib/encryption.sh.

# shellcheck source=common.sh
declare -F die >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=config.sh
declare -F aidc_storage_dir >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/config.sh"
# shellcheck source=encryption.sh
declare -F aidc_enc_path >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/encryption.sh"

# aidc_storage_setup [<folder>]: the folder made, marked, and named in the user's config.
aidc_storage_setup() {
    local want="${1:-}" dir cfg up r
    dir=$(aidc_storage_dir)
    if [ -n "$want" ]; then
        # shellcheck disable=SC2088  # the literal ~ a caller may quote
        case "$want" in
            /*|"~/"*) ;;
            *) err "give the folder's full path (or ~/...): ${want}"; return 1 ;;
        esac
        want=$(_aidc_expand_path "${want%/}")
        [ -z "$dir" ] || [ "$dir" = "$want" ] \
            || { err "storage.encrypted_dir in your config is already ${dir}: change it there if you mean ${want}"; return 1; }
    fi
    [ -n "${want:-$dir}" ] || { err "say which folder: aidc storage setup <a folder inside your encrypted disk>"; return 1; }
    want="${want:-$dir}"
    case "$want" in /*) ;; *) err "storage.encrypted_dir is not a full path: ${want}"; return 1 ;; esac
    if [ -d "$want" ] && [ "$(_aidc_dev_of "$want")" != "$(_aidc_dev_of "$(dirname "$want")")" ]; then
        err "${want} is where the encrypted disk is mounted: name a folder inside it (${want}/aidc)"; return 1
    fi
    up="$want"; while [ ! -d "$up" ]; do up=$(dirname "$up"); done
    r=$(aidc_enc_path "$up")
    case "$r" in yes*) ;; *) err "${up} is not shown to be encrypted: ${r#* }. Is its disk unlocked?"; return 1 ;; esac
    # On an M-series Mac the empty mount point of a locked volume passes for encrypted: only the
    # person can tell it from a folder they mean to have on the Mac's own disk.
    if [ "$(uname -s)" = Darwin ] && [ ! -f "${want}/${AIDC_STORAGE_MARKER}" ] \
            && [ "$(_aidc_dev_of "$up")" = "$(_aidc_dev_of "$(aidc_host_home)")" ]; then
        printf '%s is on this Mac'"'"'s own disk, not on a volume of its own. Use it all the same? [y/N] ' "$want" >&2
        r=""; read -r r || r=""
        case "$r" in y|Y|yes|YES) ;; *) info "nothing was made"; return 1 ;; esac
    fi
    ( umask 0077; mkdir -p "$want" ) || { err "cannot make ${want}"; return 1; }
    if [ -z "$dir" ]; then
        cfg="${HOME}/.config/aidc/config.yaml"
        if grep -E '^storage[[:space:]]*:' "$cfg" >/dev/null 2>&1; then
            err "your config has a storage: section with no encrypted_dir: add '  encrypted_dir: ${want}' to it (${cfg}), then run this again"; return 1
        fi
        mkdir -p "$(dirname "$cfg")"
        # A last line with no newline would swallow the first of ours.
        if [ -s "$cfg" ] && [ -n "$(tail -c1 "$cfg")" ]; then echo >> "$cfg"; fi
        printf 'storage:\n  encrypted_dir: %s\n' "$want" >> "$cfg" || { err "cannot write ${cfg}"; return 1; }
        info "storage.encrypted_dir: ${want} is in your config (${cfg})"
    fi
    : > "${want}/${AIDC_STORAGE_MARKER}" || { err "cannot write in ${want}"; return 1; }
    info "${want} is ready. What is here already stays where it is until: aidc storage move"
}

# _aidc_storage_list <folder or file>: every file with its checksum, every folder, every link and
# where it leads: two copies are the same when their lists are.
_aidc_storage_list() {
    if [ -f "$1" ]; then cksum < "$1"; return; fi
    (
        cd "$1" || exit 1
        set -o pipefail
        find . -type f -print0 | LC_ALL=C sort -z | xargs -0 cksum || exit 1
        find . -type d | LC_ALL=C sort || exit 1
        find . -type l | LC_ALL=C sort | while IFS= read -r l; do printf '%s -> %s\n' "$l" "$(readlink "$l")"; done
    )
}

# _aidc_storage_escaping <folder>: links in it that lead out of it by a relative path, which
# would lead elsewhere from its new place.
_aidc_storage_escaping() {
    local l t d rest part depth
    find "$1" -type l | while IFS= read -r l; do
        t=$(readlink "$l")
        case "$t" in /*) continue ;; esac
        d="${l#"$1"/}"; depth=0
        case "$d" in */*) depth=$(printf '%s' "${d%/*}" | awk -F/ '{print NF}') ;; esac
        rest="${t}/"
        while [ -n "$rest" ]; do
            part="${rest%%/*}"; rest="${rest#*/}"
            case "$part" in ..) depth=$((depth - 1)) ;; ''|.) ;; *) depth=$((depth + 1)) ;; esac
            if [ "$depth" -lt 0 ]; then printf '%s -> %s\n' "$l" "$t"; break; fi
        done
    done
}

# aidc_storage_state_of <src> <dst>: done, link (a link elsewhere), resume (moved aside, not yet
# linked), both, move, or none.
aidc_storage_state_of() {
    if [ -L "$1" ]; then
        if [ "$(readlink "$1")" = "$2" ]; then echo "done"; else echo link; fi
    elif [ -e "$1" ]; then
        if [ -e "$2" ]; then echo both; else echo move; fi
    elif [ -e "$2" ]; then echo resume
    elif [ -e "${1}${AIDC_STORAGE_LEFT}" ]; then echo lost
    else echo none; fi
}

# _aidc_storage_foreign <folder>: does it hold files of another user (aidc's containers write as
# root and as their own users), which this user may be unable to read, copy as they are, or remove?
_aidc_storage_foreign() { [ -d "$1" ] && [ -n "$(find "$1" ! -user "$(id -u)" 2>/dev/null | head -1)" ]; }

# _aidc_storage_same <a> <b>: the same content in both.
_aidc_storage_same() {
    local a
    if _aidc_storage_foreign "$1" || _aidc_storage_foreign "$2"; then "$AIDC_STORAGE_AS_ROOT" compare "$1" "$2"; return; fi
    a=$(_aidc_storage_list "$1") && [ "$a" = "$(_aidc_storage_list "$2")" ]
}

# _aidc_storage_remove <file or folder>: gone, whoever's the files in it are.
_aidc_storage_remove() {
    ! _aidc_storage_foreign "$1" || "$AIDC_STORAGE_AS_ROOT" empty "$1" || return 1
    rm -rf -- "$1"
}

# _aidc_storage_swap <src> <dst>: the original renamed aside and the link in its place.
_aidc_storage_swap() {
    [ ! -e "${1}${AIDC_STORAGE_LEFT}" ] || { err "${1}${AIDC_STORAGE_LEFT} is there from an earlier move: remove it first"; return 1; }
    mv "$1" "${1}${AIDC_STORAGE_LEFT}" || { err "could not move ${1}"; return 1; }
    ln -s "$2" "$1" || { mv "${1}${AIDC_STORAGE_LEFT}" "$1"; err "could not link ${1}"; return 1; }
}

# aidc_storage_move_one <src> <dst> <dir|file>: return 1, having said why, with src still in use as
# it was, unless the link is in its place.
aidc_storage_move_one() {
    local src="$1" dst="$2" kind="$3" part="${2}.partial" bad need free
    case "$(aidc_storage_state_of "$src" "$dst")" in
        done) return 0 ;;
        link) err "${src} is a link of your own (to $(readlink "$src")): left as it is"; return 1 ;;
        both)   # an earlier run stopped before it moved the original aside, if they are the same
            _aidc_storage_same "$src" "$dst" \
                || { err "${src} and ${dst} are both there and differ: aidc cannot tell which is right. Move one away, then run this again"; return 1; }
            _aidc_storage_swap "$src" "$dst"; return ;;
        lost) err "${src} was moved aside (${src}${AIDC_STORAGE_LEFT}) but its copy is not in the folder: rename it back, then run this again"; return 1 ;;
        resume) ln -s "$dst" "$src"; return ;;
        none)
            [ "$kind" = dir ] || return 0   # a file its owner has not made yet: moved once it is
            mkdir -p "$(dirname "$src")" && ( umask 0077; mkdir -p "$dst" ) && ln -s "$dst" "$src"; return ;;
    esac
    if [ "$kind" = dir ]; then
        bad=$(_aidc_storage_escaping "$src")
        [ -z "$bad" ] || { err "these links lead out of ${src} and would break; make them full paths or remove them:"; printf '%s\n' "$bad" | sed 's/^/  /' >&2; return 1; }
    fi
    # An interrupted copy of our own, before the room is measured: it takes what the copy needs.
    [ ! -e "$part" ] || _aidc_storage_remove "$part" || { err "could not remove an interrupted copy (${part})"; return 1; }
    need=$(du -sk "$src" | awk '{print $1}'); free=$(df -Pk "$(dirname "$dst")" | awk 'NR == 2 {print $4}')
    [ "${free:-0}" -gt "$((need + need / 20 + 1024))" ] \
        || { err "not enough room for ${src}: it takes $((need / 1024)) MiB and $((free / 1024)) MiB are free in $(dirname "$dst")"; return 1; }
    if _aidc_storage_foreign "$src"; then
        ( umask 0077; mkdir "$part" ) && "$AIDC_STORAGE_AS_ROOT" copy "$src" "$part"
    else cp -a "$src" "$part"; fi || { err "could not copy ${src}; nothing was changed"; return 1; }
    _aidc_storage_same "$src" "$part" \
        || { err "${src} and its copy differ: something is writing there. Nothing was changed; stop it and run this again"; return 1; }
    mv "$part" "$dst" || { err "could not move ${src}"; return 1; }
    _aidc_storage_swap "$src" "$dst"
}

# aidc_storage_in_use: what is running that writes to what is moved, one a line, with how to stop it.
aidc_storage_in_use() {
    local me
    me=$(id -u)
    ! pgrep -u "$me" -x claude >/dev/null 2>&1 || echo "Claude is running on this machine: exit every one ($(pgrep -u "$me" -x claude | wc -l | tr -d ' ') running)"
    ! pgrep -u "$me" -x syncthing >/dev/null 2>&1 || echo "Syncthing is running: stop it (Linux: systemctl --user stop syncthing; Mac: brew services stop syncthing)"
}

# aidc_storage_todo: the items that are not in the folder yet, as aidc_storage_items gives them.
aidc_storage_todo() {
    local dir what src name kind
    dir=$(aidc_storage_dir)
    aidc_storage_items | while IFS='|' read -r what src name kind; do
        case "${src}/" in "${dir}"/*) continue ;; esac     # its own setting puts it there
        case "$(aidc_storage_state_of "$src" "${dir}/${name}")" in
            done) ;;
            none) [ "$kind" != dir ] || printf '%s|%s|%s|%s\n' "$what" "$src" "$name" "$kind" ;;
            *) printf '%s|%s|%s|%s\n' "$what" "$src" "$name" "$kind" ;;
        esac
    done
}

# aidc_storage_left: the originals a move left, one a line; only those whose link is in place.
aidc_storage_left() {
    local dir what src name kind
    dir=$(aidc_storage_dir)
    aidc_storage_items | while IFS='|' read -r what src name kind; do
        if [ -e "${src}${AIDC_STORAGE_LEFT}" ] && [ "$(aidc_storage_state_of "$src" "${dir}/${name}")" = "done" ] && [ -e "${dir}/${name}" ]; then
            printf '%s\n' "${src}${AIDC_STORAGE_LEFT}"
        fi
    done
}

_aidc_storage_size() { du -sh "$1" 2>/dev/null | awk '{print $1}'; }

# aidc_storage_move <yes 0|1>: everything aidc_storage_items names, and what the hooks add for
# Docker, then the question about the originals. AIDC_STORAGE_VOLUMES_TODO, _BUSY and _MOVE name
# the caller's functions for Docker's shared volumes (docker/storage.sh); unset, there are none.
# AIDC_STORAGE_AS_ROOT names the one that works on files this user does not own.
aidc_storage_move() {
    local yes="$1" dir todo busy foreign vols="" what src name kind left r
    dir=$(aidc_storage_dir)
    [ -n "$dir" ] || { err "no encrypted folder is set: aidc storage setup <a folder inside your encrypted disk>"; return 1; }
    aidc_storage_require || return 1
    todo=$(aidc_storage_todo)
    [ -z "${AIDC_STORAGE_VOLUMES_TODO:-}" ] || vols=$("$AIDC_STORAGE_VOLUMES_TODO") || return 1
    if [ -n "${todo}${vols}" ]; then
        echo "To be moved into ${dir}, with a link left where each was:"
        [ -z "$todo" ] || printf '%s\n' "$todo" | while IFS='|' read -r what src name kind; do
            if [ -e "$src" ]; then printf '  %-8s %s (%s)\n' "$(_aidc_storage_size "$src")" "$src" "$what"
            else printf '  %-8s %s (%s)\n' "-" "$src" "$what"; fi
        done
        [ -z "$vols" ] || printf '%s\n' "$vols" | sed "s/^/  -        Docker's volume /"
        foreign=$(printf '%s\n' "$todo" | while IFS='|' read -r what src name kind; do
            if [ -n "$src" ] && _aidc_storage_foreign "$src"; then printf '%s\n' "$src"; fi; done)
        if [ -n "$foreign" ] && ! { [ -n "${AIDC_STORAGE_AS_ROOT:-}" ] && "$AIDC_STORAGE_AS_ROOT" ready; }; then
            err "files of aidc's containers are in these, which only a container can move: start Docker (and aidc rebuild, if this version's images are not built), then run this again:"
            printf '%s\n' "$foreign" | sed 's/^/  /' >&2
            return 1
        fi
        busy=$(aidc_storage_in_use; [ -z "${AIDC_STORAGE_VOLUMES_BUSY:-}" ] || "$AIDC_STORAGE_VOLUMES_BUSY" "$vols")
        if [ -n "$busy" ]; then
            err "not while something writes there:"
            printf '%s\n' "$busy" | sed 's/^/  /' >&2
            return 1
        fi
        if [ "$yes" != 1 ]; then
            printf 'Go on? The originals stay until you say otherwise%s [y/N] ' "${vols:+ (a Docker volume is replaced once its copy is compared)}" >&2
            r=""; read -r r || r=""
            case "$r" in y|Y|yes|YES) ;; *) info "nothing was moved"; return 1 ;; esac
        fi
        while IFS='|' read -r what src name kind; do
            [ -n "$src" ] || continue
            info "moving ${src}"
            aidc_storage_move_one "$src" "${dir}/${name}" "$kind" || return 1
        done <<EOF_TODO
$todo
EOF_TODO
        [ -z "$vols" ] || "$AIDC_STORAGE_VOLUMES_MOVE" "$vols" || return 1
        info "moved, and every copy compared with its original"
    else
        info "everything is in ${dir} already"
    fi
    left=$(aidc_storage_left)
    [ -n "$left" ] || return 0
    echo "The originals are still here, not encrypted:"
    printf '%s\n' "$left" | while IFS= read -r src; do printf '  %-8s %s\n' "$(_aidc_storage_size "$src")" "$src"; done
    echo "Removing them frees the space; what was written on a plain disk can still be read from it until it is overwritten."
    printf 'Remove the originals now? [y/N] ' >&2
    r=""; read -r r || r=""
    case "$r" in
        y|Y|yes|YES) ;;
        *) info "kept; aidc storage move asks again"; return 0 ;;
    esac
    printf '%s\n' "$left" | while IFS= read -r src; do
        case "$src" in /*"$AIDC_STORAGE_LEFT") _aidc_storage_remove "$src" || exit 1 ;; esac
    done || { err "could not remove all of them"; return 1; }
    info "removed"
}
