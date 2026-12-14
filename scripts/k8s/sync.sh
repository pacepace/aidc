#!/usr/bin/env bash
# aidc sync start|stop|status|logs|push-settings, on Kubernetes: the user's Syncthing pod, the
# cluster's end of the two folders it shares with their own machines over the LAN or VPN
# (K8S-18, Q-K11): aidc-claude-projects (the disk's .claude/projects, every session's
# conversations and memory, both ways) and aidc-claude-shared (the disk's .claude-shared,
# CLAUDE.md, rules, skills and the like, from the machines only). cmd-sync.sh sends these verbs
# here and answers `aidc sync help` itself; `aidc sync setup`, `aidc sync pair` and `aidc sync
# reconcile` are the machine's own side. Two more verbs serve `aidc sync pair`: `peers` (the
# configured peers as another machine dials them, checked, with no cluster asked) and
# `device-id` (the running pod's).

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=tunnel.sh
. "$AIDC_SCRIPTS/k8s/tunnel.sh"
# shellcheck source=../lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
# shellcheck source=../lib/claude-sync.sh
. "$AIDC_SCRIPTS/lib/claude-sync.sh"


# sync_peers [machine]: the configured peers, "<name> <device-id> <ipv4> <port>" a line; dies on
# one that cannot be used, saying why. A name is resolved here, as a relay's is (NET-15). The
# address is the one the cluster's pod dials (a peer's cluster_address, for a machine the
# cluster reaches on another network than the user's other machines do; its address when it has
# none); with "machine", the one the other machines dial (its address).
sync_peers() {
    local for_machine="${1:-}" json n i name id addr port ip
    json=$(_k8s_cfg_json '.sync.peers' '[]')
    n=$(printf '%s' "$json" | jq 'length' 2>/dev/null) || die "sync.peers is not a list"
    for ((i = 0; i < n; i++)); do
        name=$(printf '%s' "$json" | jq -r ".[$i].name // \"peer$i\"")
        id=$(printf '%s' "$json" | jq -r ".[$i].device_id // \"\"")
        if [ "$for_machine" = machine ]; then
            addr=$(printf '%s' "$json" | jq -r ".[$i].address // \"\"")
        else
            addr=$(printf '%s' "$json" | jq -r ".[$i].cluster_address // .[$i].address // \"\"")
        fi
        port=$(printf '%s' "$json" | jq -r ".[$i].port // ${K8S_SYNC_PORT}")
        grep -Eqx '[A-Za-z0-9._-]{1,63}' <<<"$name" || die "sync.peers: the name ${name} is not a plain name"
        grep -Eqx '[A-Z2-7]{7}(-[A-Z2-7]{7}){7}' <<<"$id" \
            || die "sync.peers ${name}: device_id is not a Syncthing device ID (its Actions > Show ID)"
        k8s_port_ok "$port" || die "sync.peers ${name}: port ${port} is not a port"
        [ -n "$(printf '%s' "$json" | jq -r ".[$i].address // \"\"")" ] \
            || die "sync.peers ${name}: no address (the machine's LAN or VPN address)"
        if aidc_egress_is_ipv4 "$addr"; then
            ip="$addr"
        else
            ip=$(aidc_egress_resolve_explained "$addr") || die "sync.peers ${name}: cannot resolve ${addr} here"
        fi
        sync_private_ip "$ip" || die "sync.peers ${name}: ${ip} is a public address: Syncthing reaches only your own machines, on your LAN or VPN (Q-K11)"
        printf '%s %s %s %s\n' "$name" "$id" "$ip" "$port"
    done
}

# sync_private_ip <ipv4>: 0 for a private, shared (CGNAT, VPN) or link-local address.
sync_private_ip() {
    local a b
    IFS=. read -r a b _ <<<"$1"
    case "$a" in
        10) return 0 ;;
        172) [ "$b" -ge 16 ] && [ "$b" -le 31 ] ;;
        192) [ "$b" = 168 ] ;;
        100) [ "$b" -ge 64 ] && [ "$b" -le 127 ] ;;
        169) [ "$b" = 254 ] ;;
        *) return 1 ;;
    esac
}

# sync_state: RUNNING, STARTING or NOT RUNNING; returns 2 when the cluster did not answer.
sync_state() { k8s_deployment_state "$ns" "$K8S_SYNC_NAME"; }

# sync_device_id: the pod's device ID, "" when it cannot be read.
sync_device_id() {
    local out
    out=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_SYNC_NAME}" -c syncthing -- \
        /bin/syncthing device-id --home=/var/syncthing/config </dev/null 2>/dev/null) || out=""
    [ -n "$out" ] || out=$(k8s_kubectl -n "$ns" logs "deployment/${K8S_SYNC_NAME}" -c syncthing 2>/dev/null || true)
    printf '%s\n' "$out" | grep -Eo '[A-Z2-7]{7}(-[A-Z2-7]{7}){7}' | head -n1
}

sync_start() {
    local peers sel
    peers=$(sync_peers)
    [ -n "$peers" ] || info "no sync.peers in your config: the pod starts, reaching no machine until you add one (then aidc sync start again)"
    k8s_ensure_claim "$ns" "$K8S_SYNC_CLAIM" "Syncthing" k8s_render_sync_claim || exit 1
    k8s_render_sync_config "$peers" | k8s_kubectl apply -f - >/dev/null || die "could not write Syncthing's settings"
    sel=$(k8s_node_selector) || exit 1
    k8s_render_sync "$sel" "$peers" | k8s_kubectl apply -f - >&2 || die "could not apply the Syncthing pod"
    # Settings are read at start: a running pod is restarted to take changed ones.
    k8s_kubectl -n "$ns" rollout restart "deployment/${K8S_SYNC_NAME}" >/dev/null 2>&1 || true
    k8s_kubectl -n "$ns" rollout status "deployment/${K8S_SYNC_NAME}" --timeout=300s >&2 \
        || die "Syncthing did not become ready; see: kubectl -n ${ns} describe pod -l app=${K8S_SYNC_NAME}"
    sync_status
}

sync_status() {
    local state rc=0 id
    state=$(sync_state) || rc=$?
    printf 'syncthing (kubernetes, %s): %s\n' "$ns" "$state"
    [ "$rc" = 0 ] && [ "$state" = RUNNING ] || return 0
    id=$(sync_device_id)
    printf '  device ID:  %s\n' "${id:-unknown (aidc sync logs)}"
    printf '  folders:    %s (your disk'"'"'s .claude/projects, both ways), %s (.claude-shared, from your machines only: Receive Only here); LAN/VPN only\n' \
        "$AIDC_SYNC_PROJECTS_ID" "$AIDC_SYNC_SHARED_ID"
    sync_live
}

# sync_live: what Syncthing itself says, from its REST API on the pod's loopback (its own API
# key, from the config it keeps): each peer connected or not, and each folder's state and
# errors. A pairing that never connects (a device not accepted on the machine, an address that
# changed) shows here, not only in the log.
sync_live() {
    local out conns peers p id name addr cid folder st
    out=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_SYNC_NAME}" -c syncthing -- sh -c '
        k=$(sed -n "s:.*<apikey>\(.*\)</apikey>.*:\1:p" /var/syncthing/config/config.xml | head -n1)
        get() { wget -q -O- --header "X-API-Key: $k" "http://127.0.0.1:8384/rest/$1" 2>/dev/null || echo null; echo; }
        get system/connections; get "db/status?folder=$1"; get "db/status?folder=$2"' \
        sh "$AIDC_SYNC_PROJECTS_ID" "$AIDC_SYNC_SHARED_ID" </dev/null 2>/dev/null) || out=""
    # Three JSON values, each on one line whatever Syncthing's own layout (it indents its answers).
    out=$(printf '%s\n' "$out" | jq -c . 2>/dev/null) || out=""
    conns=$(printf '%s\n' "$out" | sed -n 1p)
    peers=$(_k8s_cfg_json '.sync.peers' '[]')
    for p in $(printf '%s' "$peers" | jq -r 'keys[]'); do
        name=$(printf '%s' "$peers" | jq -r ".[$p].name // \"?\"")
        addr=$(printf '%s' "$peers" | jq -r ".[$p].cluster_address // .[$p].address // \"?\"")
        id=$(printf '%s' "$peers" | jq -r ".[$p].device_id // \"\"")
        cid=$(printf '%s' "$conns" | jq -r --arg id "$id" '
            if type != "object" then "unknown (Syncthing did not answer)"
            elif (.connections[$id].connected // false) then "connected"
            else "NOT CONNECTED (is this device accepted on that machine, and the address still \(.connections[$id].address // "right")?)" end' 2>/dev/null)
        printf '  peer:       %s %s %s: %s\n' "$name" "$addr" "$id" "${cid:-unknown}"
    done
    for folder in 2 3; do
        st=$(printf '%s\n' "$out" | sed -n "${folder}p" | jq -r '
            if type != "object" then "unknown (Syncthing did not answer)"
            else "\(.state // "?")\(if ((.errors // 0) + (.pullErrors // 0)) > 0 then ", \((.errors // 0) + (.pullErrors // 0)) ERRORS (aidc sync logs)" else "" end)\(if (.needFiles // 0) > 0 then ", \(.needFiles) files to fetch" else "" end)" end' 2>/dev/null)
        if [ "$folder" = 2 ]; then
            printf '  %s: %s\n' "$AIDC_SYNC_PROJECTS_ID" "${st:-unknown}"
        else
            printf '  %s: %s\n' "$AIDC_SYNC_SHARED_ID" "${st:-unknown}"
        fi
    done
}

sync_push_settings() {
    local src="${HOME}/.claude" cmd script tmpl skip=0 arg found kind f2 f3 f4 f5 f6 bad="" files="" out missing
    for arg in "$@"; do
        case "$arg" in
            --skip-hooks) skip=1 ;;
            *) die "unknown argument for aidc sync push-settings: ${arg} (--skip-hooks leaves out the hooks that cannot run in the cluster)" ;;
        esac
    done
    [ "$(sync_state 2>/dev/null || true)" = RUNNING ] || die "Syncthing is not running in ${ns}: aidc sync start"
    [ -f "${src}/settings.json" ] || { info "no ${src}/settings.json here: nothing pushed (new cluster sessions keep the template they have, if any)"; return 0; }
    # A hook whose script is not in the cluster fails every call it guards there. Each hook is
    # checked before anything is copied; one that cannot run stops the push, unless --skip-hooks
    # leaves it out of the template (said, never silently: it may be a guard).
    found=$(aidc_sync_settings_hooks "${src}/settings.json" "$src")
    out='[]'
    while IFS=$'\t' read -r kind f2 f3 f4 f5 f6; do
        case "$kind" in
            file) files="${files}${f3}"$'\n' ;;   # <event> <path>
            bad)                                  # <event> <group> <hook> <why> <command>
                bad=1
                out=$(printf '%s' "$out" | jq -c --arg e "$f2" --argjson g "$f3" --argjson h "$f4" '. + [[$e, $g, $h]]')
                if [ "$skip" = 1 ]; then
                    info "left out of the template: the ${f2} hook \"${f6}\": ${f5}"
                else
                    err "the ${f2} hook \"${f6}\" cannot run in a cluster session: ${f5}"
                fi ;;
        esac
    done <<<"$found"
    if [ -n "$bad" ] && [ "$skip" != 1 ]; then
        die "nothing pushed. Put the hook's script under ~/.claude/hooks/ (synced to the cluster) and name it there, or leave such hooks out of the template: aidc sync push-settings --skip-hooks"
    fi
    tmpl=$(aidc_sync_settings_template "${src}/settings.json" "$src" "$out") || die "${src}/settings.json is not JSON"
    printf '%s\n' "$tmpl" | k8s_kubectl -n "$ns" exec -i "deployment/${K8S_SYNC_NAME}" -c syncthing -- \
        sh -c 'umask 022 && t=$(mktemp /var/syncthing/shared/.settings.template.XXXXXX) && cat > "$t" && mv -f "$t" /var/syncthing/shared/settings.template.json' \
        || die "could not copy settings.json"
    info "settings.json: the template new cluster sessions start from"
    cmd=$(jq -r '.statusLine.command // empty' "${src}/settings.json" 2>/dev/null || true)
    script=""
    # shellcheck disable=SC2088  # the literal ~ a settings file holds
    case "$cmd" in
        "~/.claude/"*) script="${src}/${cmd#\~/.claude/}" ;;
        "${src}/"*) script="$cmd" ;;
    esac
    script="${script%% *}"
    if [ -n "$script" ] && [ -f "$script" ]; then
        k8s_kubectl -n "$ns" exec -i "deployment/${K8S_SYNC_NAME}" -c syncthing -- \
            sh -c 'umask 022 && n="$1" && t=$(mktemp "/var/syncthing/shared/.$n.XXXXXX") && cat > "$t" && chmod 0755 "$t" && mv -f "$t" "/var/syncthing/shared/$n"' \
            sh "$(basename -- "$script")" < "$script" || die "could not copy the status line script"
        info "status line: $(basename -- "$script") (cluster sessions run it through aidc, which reads its usage)"
    fi
    # The scripts the template's hooks run reach the cluster by sync, not by this push: say which
    # are not there yet.
    files=$(printf '%s' "$files" | sort -u)
    if [ -n "$files" ]; then
        # shellcheck disable=SC2086,SC2016  # one argument a path; $f is the pod's
        if ! missing=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_SYNC_NAME}" -c syncthing -- \
            sh -c 'for f do test -e "/var/syncthing/shared/$f" || printf "%s\n" "$f"; done' sh $files </dev/null 2>/dev/null); then
            info "note: could not ask the cluster whether the hooks' scripts are there yet (aidc sync status)"
            missing=""
        fi
        while IFS= read -r f2; do
            [ -n "$f2" ] || continue
            info "note: a hook's script is not in the cluster yet: ~/.claude/${f2} (it arrives by sync: aidc sync status; a session started before it does fails that hook's calls)"
        done <<<"$missing"
    fi
}

VERB="${1:-}"
shift || true
case "$VERB" in
    ""|help|-h|--help) exec bash "$AIDC_SCRIPTS/cmd-sync.sh" help ;;
    peers) sync_peers machine; exit 0 ;;
esac
k8s_require || exit 1
ns=$(k8s_user_ns "$AIDC_K8S_USER")
case "$VERB" in
    start) sync_start ;;
    stop)
        info "stopping Syncthing in ${ns} (its identity and your history are kept)"
        k8s_deployment_stop "$ns" "$K8S_SYNC_NAME" || die "could not stop Syncthing" ;;
    status) sync_status ;;
    device-id)
        [ "$(sync_state 2>/dev/null || true)" = RUNNING ] || exit 1
        id=$(sync_device_id); [ -n "$id" ] || exit 1
        printf '%s\n' "$id" ;;
    logs) k8s_deployment_logs "$ns" "$K8S_SYNC_NAME" syncthing "${1:-}" ;;
    push-settings) sync_push_settings "$@" ;;
    *) err "unknown 'aidc sync' verb: ${VERB} (try: aidc sync help)"; exit 2 ;;
esac
