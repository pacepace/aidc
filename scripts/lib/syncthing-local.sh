#!/usr/bin/env bash
# This machine's own Syncthing, configured over its REST API (`aidc sync pair`): the options
# that keep it to the LAN or VPN, the cluster's pod and the user's other machines as devices,
# and the two folders of lib/claude-sync.sh. The API is asked on the GUI address Syncthing's
# own config file names, with that file's API key, the way `aidc sync status` asks the pod's.
# Sourced by cmd-sync.sh after lib/claude-sync.sh; self-contained
# (tests/unit/test-lib-self-contained.sh): failures are said here, on stderr.

# The name the cluster's pod is given as a device here. A later run that cannot ask the cluster
# for the pod's ID keeps the device of this name in the folders instead of dropping it.
AIDC_ST_CLUSTER_NAME="aidc-cluster"

# aidc_st_config_file: Syncthing's config.xml on this machine. AIDC_SYNCTHING_CONFIG names it
# outright (and is then the only place looked); otherwise the places Syncthing itself uses on
# macOS and Linux. Returns 1, saying what to do, when there is none.
aidc_st_config_file() {
    local f
    if [ -n "${AIDC_SYNCTHING_CONFIG:-}" ]; then
        [ -f "$AIDC_SYNCTHING_CONFIG" ] && { printf '%s' "$AIDC_SYNCTHING_CONFIG"; return 0; }
        printf '[aidc] error: AIDC_SYNCTHING_CONFIG names %s, which is not a file\n' "$AIDC_SYNCTHING_CONFIG" >&2
        return 1
    fi
    for f in "${HOME}/Library/Application Support/Syncthing/config.xml" \
             "${XDG_STATE_HOME:-${HOME}/.local/state}/syncthing/config.xml" \
             "${XDG_CONFIG_HOME:-${HOME}/.config}/syncthing/config.xml"; do
        [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    done
    printf '[aidc] error: no Syncthing config on this machine: install Syncthing and start it once (it writes its config at first start), or name the file in AIDC_SYNCTHING_CONFIG\n' >&2
    return 1
}

# aidc_st_open: AIDC_ST_URL and AIDC_ST_KEY from the config file, and one request to see that
# Syncthing answers. Returns 1, saying why.
aidc_st_open() {
    local cfg addr tls
    cfg=$(aidc_st_config_file) || return 1
    AIDC_ST_KEY=$(sed -n 's:.*<apikey>\(.*\)</apikey>.*:\1:p' "$cfg" | head -n1)
    addr=$(sed -n '/<gui[ >]/,/<\/gui>/s:.*<address>\(.*\)</address>.*:\1:p' "$cfg" | head -n1)
    tls=$(sed -n 's:.*<gui [^>]*tls="\([a-z]*\)".*:\1:p' "$cfg" | head -n1)
    [ -n "$AIDC_ST_KEY" ] || { printf '[aidc] error: no API key in %s\n' "$cfg" >&2; return 1; }
    case "$addr" in
        ''|/*|unix*) printf '[aidc] error: Syncthing'"'"'s GUI address in %s is "%s": aidc needs it on a TCP address (127.0.0.1:8384 is the default)\n' "$cfg" "$addr" >&2; return 1 ;;
        0.0.0.0:*|'[::]:'*|:*) addr="127.0.0.1:${addr##*:}" ;;
    esac
    if [ "$tls" = true ]; then AIDC_ST_URL="https://${addr}"; else AIDC_ST_URL="http://${addr}"; fi
    aidc_st GET system/ping >/dev/null 2>&1 || {
        printf '[aidc] error: Syncthing does not answer at %s: start it (on a Mac: brew services start syncthing; on Linux: systemctl --user start syncthing), then run this again\n' "$AIDC_ST_URL" >&2
        return 1
    }
}

# aidc_st <METHOD> <rest-path> [json-body]: one request to this machine's Syncthing; its answer
# on stdout. Never through a proxy (the address is this machine's own); -k because a GUI with
# TLS on serves Syncthing's self-signed certificate on loopback. Returns curl's failure.
aidc_st() {
    local method="$1" path="$2"
    if [ $# -ge 3 ]; then
        curl -fsSk --noproxy '*' --max-time 20 -X "$method" -H "X-API-Key: ${AIDC_ST_KEY}" \
            -H 'Content-Type: application/json' --data "$3" "${AIDC_ST_URL}/rest/${path}"
    else
        curl -fsSk --noproxy '*' --max-time 20 -X "$method" -H "X-API-Key: ${AIDC_ST_KEY}" \
            "${AIDC_ST_URL}/rest/${path}"
    fi
}

# aidc_st_my_id: this Syncthing's device ID.
aidc_st_my_id() {
    aidc_st GET system/status | jq -r '.myID // empty'
}

# aidc_st_lan_only <listen-port>: the options that keep this Syncthing to the LAN or VPN, as the
# cluster's pod has them: one TCP listener, no global or local discovery, no relays, no NAT
# traversal, no usage or crash reports. Returns 1, saying why.
aidc_st_lan_only() {
    local body
    body=$(jq -n -c --arg l "tcp://0.0.0.0:$1" '{listenAddresses: [$l], globalAnnounceEnabled: false,
        localAnnounceEnabled: false, relaysEnabled: false, natEnabled: false, urAccepted: -1,
        crashReportingEnabled: false}')
    aidc_st PATCH config/options "$body" >/dev/null \
        || { printf '[aidc] error: Syncthing refused the LAN/VPN-only options\n' >&2; return 1; }
}

# aidc_st_device <device-id> <name> <address>: that device added, or brought to this name and
# address (tcp://host:port, or "dynamic" for one that dials in and is never dialed). It never
# introduces other devices and never has folders accepted for it. Returns 1, saying why.
aidc_st_device() {
    local body
    body=$(jq -n -c --arg id "$1" --arg n "$2" --arg a "$3" '{deviceID: $id, name: $n, addresses: [$a],
        compression: "metadata", introducer: false, autoAcceptFolders: false, paused: false}')
    aidc_st PUT "config/devices/$1" "$body" >/dev/null \
        || { printf '[aidc] error: Syncthing refused the device %s (%s)\n' "$2" "$1" >&2; return 1; }
}

# aidc_st_folder <folder-id> <label> <path> <device-ids, one a line> <keep-cluster 0|1>: that
# folder, Send & Receive, shared with exactly those devices. One that exists keeps its other
# settings and must already be at <path> (aidc never repoints a folder: its files would be taken
# for deletions). With <keep-cluster> 1 a device named AIDC_ST_CLUSTER_NAME that the folder
# already has stays in it (the cluster could not be asked for its ID this time). Returns 1,
# saying why.
aidc_st_folder() {
    local id="$1" label="$2" path="$3" ids="$4" keep="$5" cur devs have body kept=""
    cur=$(aidc_st GET "config/folders/${id}" 2>/dev/null) || cur=""
    if [ "$keep" = 1 ] && [ -n "$cur" ]; then
        kept=$(aidc_st GET config/devices | jq -r --arg n "$AIDC_ST_CLUSTER_NAME" --argjson f "$cur" '
            [.[] | select(.name == $n) | .deviceID] as $c | $f.devices[]?.deviceID | select(IN($c[]))') || kept=""
    fi
    devs=$(printf '%s\n%s\n' "$ids" "$kept" | jq -R -s -c '[split("\n")[] | select(length > 0)] | unique | map({deviceID: .})')
    if [ -n "$cur" ]; then
        have=$(printf '%s' "$cur" | jq -r '.path // ""')
        # shellcheck disable=SC2088  # the literal ~ a Syncthing config may hold
        case "$have" in
            "$path"|"${path}/") ;;
            "~/"*) [ "${HOME}/${have#\~/}" = "$path" ] || [ "${HOME}/${have#\~/}" = "${path}/" ] \
                || { printf '[aidc] error: Syncthing already has the folder %s at %s, not %s: nothing changed (remove that folder in Syncthing first if it is not this one)\n' "$id" "$have" "$path" >&2; return 1; } ;;
            *) printf '[aidc] error: Syncthing already has the folder %s at %s, not %s: nothing changed (remove that folder in Syncthing first if it is not this one)\n' "$id" "$have" "$path" >&2; return 1 ;;
        esac
        body=$(jq -n -c --argjson d "$devs" '{type: "sendreceive", paused: false, devices: $d}')
        aidc_st PATCH "config/folders/${id}" "$body" >/dev/null \
            || { printf '[aidc] error: Syncthing refused the folder %s\n' "$id" >&2; return 1; }
        return 0
    fi
    body=$(jq -n -c --arg id "$id" --arg l "$label" --arg p "$path" --argjson d "$devs" '{id: $id, label: $l,
        path: $p, type: "sendreceive", devices: $d, rescanIntervalS: 3600, fsWatcherEnabled: true,
        fsWatcherDelayS: 10, ignorePerms: false, autoNormalize: true, paused: false}')
    aidc_st PUT "config/folders/${id}" "$body" >/dev/null \
        || { printf '[aidc] error: Syncthing refused the folder %s\n' "$id" >&2; return 1; }
}
