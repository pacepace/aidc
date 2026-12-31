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
    if [ "$rc" = 0 ] && [ "$state" = STARTING ]; then
        printf '  not up yet. If it stays so, its volume may be full: raise kubernetes.sync_size, then aidc sync start (now %s)\n' "$AIDC_K8S_SYNC_SIZE"
    fi
    [ "$rc" = 0 ] && [ "$state" = RUNNING ] || return 0
    id=$(sync_device_id)
    printf '  device ID:  %s\n' "${id:-unknown (aidc sync logs)}"
    printf '  folders:    %s (your disk'"'"'s .claude/projects, both ways), %s (.claude-shared, from your machines only: Receive Only here); LAN/VPN only\n' \
        "$AIDC_SYNC_PROJECTS_ID" "$AIDC_SYNC_SHARED_ID"
    k8s_claim_use "$ns" "$K8S_SYNC_NAME" syncthing /var/syncthing/config "its volume" "sync stops when it is full; raise kubernetes.sync_size, then aidc sync start"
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
    local sessions=ask replace=0 me
    for arg in "$@"; do
        case "$arg" in
            --skip-hooks) skip=1 ;;
            --sessions) sessions=yes ;;
            --no-sessions) sessions=no ;;
            --replace-template) replace=1 ;;
            *) die "unknown argument for aidc sync push-settings: ${arg} (--skip-hooks leaves out the hooks that cannot run in the cluster; --sessions writes the template into running sessions without asking, --no-sessions only lists them; --replace-template replaces a template another machine pushed without asking)" ;;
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
    me=$(sync_machine_id) || exit 1
    me="${me} $(sync_machine_name)"
    sync_template_origin_check "$tmpl" "$me" "$replace"
    printf '%s\n' "$tmpl" | k8s_kubectl -n "$ns" exec -i "deployment/${K8S_SYNC_NAME}" -c syncthing -- \
        sh -c "$SYNC_TEMPLATE_WRITE" sh "$me" || die "could not copy settings.json"
    info "settings.json: the template new cluster sessions start from (pushed from ${me#* })"
    # The status line's script: a synced name arrives by sync, and any other file directly under
    # ~/.claude is copied. What does neither leaves the sessions' line empty, so it is said.
    cmd=$(jq -r '.statusLine.command // empty | select(type == "string")' "${src}/settings.json" 2>/dev/null || true)
    script=$(aidc_sync_statusline_file "$cmd" "$src")
    case " ${AIDC_SYNC_SHARED_NAMES} " in
        *" ${script%%/*} "*)
            files="${files}${script}"$'\n'
            info "status line: ${script} (synced; cluster sessions run it through aidc, which reads its usage)" ;;
        *)
            case "$script" in
                '')
                    # shellcheck disable=SC2016,SC2088  # the literal text a settings file holds
                    case "$cmd" in
                        *'~/'*|*'$HOME/'*|*'${HOME}/'*|*"${HOME}/"*|*/Users/*|*/home/*)
                            info "WARNING: the status line stays empty in cluster sessions: its command names a file outside this machine's ~/.claude (${cmd}); keep the script as ~/.claude/statusline-command.sh, which is synced" ;;
                    esac ;;
                .*|*/*|settings.*|*[!A-Za-z0-9._-]*)
                    info "WARNING: the status line stays empty in cluster sessions: ~/.claude/${script} does not go to the cluster; keep the script as ~/.claude/statusline-command.sh, which is synced" ;;
                *)
                    if [ -f "${src}/${script}" ]; then
                        k8s_kubectl -n "$ns" exec -i "deployment/${K8S_SYNC_NAME}" -c syncthing -- \
                            sh -c 'umask 022 && n="$1" && t=$(mktemp "/var/syncthing/shared/.$n.XXXXXX") && cat > "$t" && chmod 0755 "$t" && mv -f "$t" "/var/syncthing/shared/$n"' \
                            sh "$script" < "${src}/${script}" || die "could not copy the status line script"
                        info "status line: ${script} (cluster sessions run it through aidc, which reads its usage)"
                    else
                        info "WARNING: the status line stays empty in cluster sessions: there is no ~/.claude/${script} here"
                    fi ;;
            esac ;;
    esac
    # These scripts reach the cluster by sync, not by this push: say which
    # are not there yet.
    files=$(printf '%s' "$files" | sort -u)
    if [ -n "$files" ]; then
        # shellcheck disable=SC2086,SC2016  # one argument a path; $f is the pod's
        if ! missing=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_SYNC_NAME}" -c syncthing -- \
            sh -c 'for f do test -e "/var/syncthing/shared/$f" || printf "%s\n" "$f"; done' sh $files </dev/null 2>/dev/null); then
            info "note: could not ask the cluster whether these scripts are there yet (aidc sync status)"
            missing=""
        fi
        while IFS= read -r f2; do
            [ -n "$f2" ] || continue
            info "note: this script is not in the cluster yet: ~/.claude/${f2} (it arrives by sync: aidc sync status; until then a hook that runs it fails, or the status line is empty)"
        done <<<"$missing"
    fi
    # Last, so a session that cannot be written stops nothing above.
    sync_sessions_settings "$tmpl" "$sessions"
}

# sync_machine_id: this machine's own id for the template's origin, made once and kept in its
# aidc config dir. A host name alone is no identity: machines can share one (WSL distributions
# on one PC, cloned VMs) and a Mac's can change with the network it joins.
sync_machine_id() {
    local f="${HOME}/.config/aidc/machine-id" id=""
    [ ! -f "$f" ] || id=$(head -c 64 "$f" | tr -cd '0-9a-f')
    if [ "${#id}" != 32 ]; then
        id=$(od -An -N16 -tx1 /dev/urandom | tr -cd '0-9a-f')
        [ "${#id}" = 32 ] || die "could not make this machine's id for the settings template"
        mkdir -p "${HOME}/.config/aidc" && printf '%s\n' "$id" > "$f" \
            || die "could not write ${f} (this machine's id for the settings template)"
    fi
    printf '%s' "$id"
}

# sync_machine_name: this machine's short host name, the label the template's origin carries.
sync_machine_name() {
    local n
    n=$(hostname -s 2>/dev/null) || n=""
    [ -n "$n" ] || n=$(uname -n | cut -d. -f1)
    printf '%s' "${n:-this-machine}"
}

# The cluster's template, read before a push replaces it: its SHA-256 and the machine that
# pushed it, "<id> <host name>" ("none" for either it has not got).
SYNC_TEMPLATE_READ='f=/var/syncthing/shared; c=""; o=""; [ ! -f "$f/settings.template.json" ] || c=$(sha256sum < "$f/settings.template.json" | cut -c1-64); [ ! -f "$f/settings.template.from" ] || o=$(head -n1 "$f/settings.template.from"); printf "%s|%s\n" "${c:-none}" "${o:-none}"'

# The template written, with the machine it came from ($1, "<id> <host name>").
SYNC_TEMPLATE_WRITE='set -e; umask 022; f=/var/syncthing/shared; t=$(mktemp "$f/.settings.template.XXXXXX"); cat > "$t"; mv -f "$t" "$f/settings.template.json"; o=$(mktemp "$f/.settings.template.from.XXXXXX"); printf "%s\n" "$1" > "$o"; mv -f "$o" "$f/settings.template.from"'

# sync_template_origin_check <template> <this machine> <replace 0|1>: returns when the push may
# replace the cluster's template; dies, having pushed nothing, when it may not. The template is
# this machine's own settings.json, so a push from another machine replaces one machine's
# settings with another's in every session started after it (seen 2026-12-16: a push from a
# machine set up for another project replaced the template and, with --sessions, a running
# session's copy). Another machine's template, or one pushed before its origin was recorded,
# with other content, is replaced only on a yes at a terminal or with --replace-template.
sync_template_origin_check() {
    local tmpl="$1" me="$2" replace="$3" got="" cur="" from="" want answer
    if got=$(k8s_kubectl -n "$ns" exec "deployment/${K8S_SYNC_NAME}" -c syncthing -- sh -c "$SYNC_TEMPLATE_READ" </dev/null 2>/dev/null); then
        IFS='|' read -r cur from <<<"$got"
    fi
    if [ -z "$cur" ] || [ -z "$from" ]; then
        [ "$replace" = 1 ] || die "nothing pushed: could not read which machine pushed the cluster's template (aidc sync status); --replace-template pushes without asking"
        info "could not read which machine pushed the cluster's template; replacing it (--replace-template)"
        return 0
    fi
    want=$(printf '%s\n' "$tmpl" | sync_sha256)
    [ "$cur" != none ] && [ "$cur" != "$want" ] || return 0
    [ "${from%% *}" != "${me%% *}" ] || return 0
    me="${me#* }"
    if [ "$from" = none ]; then
        from="a machine aidc did not record (pushed before it kept the origin)"
    else
        from="${from#* }"
        [ "$from" != "$me" ] || from="another machine also named ${from}"
    fi
    if [ "$replace" = 1 ]; then
        info "the cluster's template was pushed from ${from}; replacing it with ${me}'s (--replace-template)"
        return 0
    fi
    if [ ! -t 0 ]; then
        die "nothing pushed: the cluster's template was pushed from ${from}, not from this machine (${me}), and differs from this machine's settings.json. Push from that machine, or replace it with this machine's: aidc sync push-settings --replace-template"
    fi
    printf 'The cluster'"'"'s template was pushed from %s, not from this machine (%s), and differs from this machine'"'"'s settings.json. Replace it with this machine'"'"'s? [y/N] ' "$from" "$me" >&2
    read -r answer || answer=""
    case "$answer" in
        y|Y|yes|YES) return 0 ;;
        *) die "nothing pushed: the cluster's template is left as ${from} pushed it" ;;
    esac
}

# sync_sha256: the SHA-256 of stdin, as 64 hex characters.
sync_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi
}

# The session's own copy, read and written as the session user: its settings.json, and the
# marker holding the SHA-256 of what aidc last copied there (empty for a copy made before aidc
# kept it). A session's settings.json is copied from the template once; afterwards it is the
# session's, so a template pushed later reaches a running session only by this.
SYNC_SETTINGS_READ='d=/home/vscode/.claude; c=""; m=""; [ ! -f "$d/settings.json" ] || c=$(sha256sum < "$d/settings.json" | cut -c1-64); [ ! -f "$d/.aidc-settings-from-template" ] || m=$(head -c 64 "$d/.aidc-settings-from-template"); printf "%s|%s\n" "${c:-none}" "${m:-none}"'
SYNC_SETTINGS_WRITE='set -e; umask 077; d=/home/vscode/.claude; t=$(mktemp "$d/.settings.XXXXXX"); cat > "$t"; if [ -f "$d/settings.json" ] && [ ! -L "$d/settings.json" ]; then cp "$d/settings.json" "$d/.settings.before.$$" && mv -f "$d/.settings.before.$$" "$d/settings.json.aidc-before"; fi; mv -f "$t" "$d/settings.json"; sha256sum < "$d/settings.json" | cut -c1-64 > "$d/.aidc-settings-from-template"'

# sync_sessions_settings <template> <ask|yes|no>: each running session whose own settings.json
# is not the template just pushed, named with whether it was changed in the session; then, as
# asked, the template written into them (each one's copy kept as settings.json.aidc-before).
sync_sessions_settings() {
    local tmpl="$1" mode="$2" want rows s ready got cur mark why behind="" n=0 answer rc=0
    want=$(printf '%s\n' "$tmpl" | sync_sha256)
    if ! rows=$(k8s_kubectl -n "$ns" get statefulset -l app=dev --request-timeout=10s \
        -o jsonpath='{range .items[*]}{.metadata.labels.aidc/session}{"\t"}{.status.readyReplicas}{"\n"}{end}' </dev/null 2>/dev/null); then
        info "note: could not list the cluster's sessions; a running session keeps its own settings.json (aidc sync push-settings again to check them)"
        return 0
    fi
    while IFS=$'\t' read -r s ready; do
        [ -n "$s" ] && [ "${ready:-0}" != 0 ] || continue
        if ! got=$(k8s_kubectl -n "$ns" exec "${s}-dev-0" -c dev -- su vscode -s /bin/sh -c "$SYNC_SETTINGS_READ" </dev/null 2>/dev/null); then
            info "note: could not read ${s}'s settings.json; it is left as it is"
            continue
        fi
        IFS='|' read -r cur mark <<<"$got"
        [ "$cur" != "$want" ] || continue
        if [ "$cur" = none ]; then why="it has none"
        elif [ "$mark" = none ]; then why="copied before aidc kept a record of what it copied: whether it was changed in the session cannot be told"
        elif [ "$cur" = "$mark" ]; then why="not changed in the session since aidc copied it"
        else why="CHANGED IN THE SESSION since aidc copied it: writing the template replaces those changes"
        fi
        behind="${behind}${s}"$'\n'; n=$((n + 1))
        info "  ${s}: its settings.json is not this template (${why})"
    done <<<"$rows"
    if [ "$n" = 0 ]; then
        info "every running session's settings.json is this template"
        return 0
    fi
    info "${n} running session(s) keep their own settings.json, listed above: a pushed template reaches only new sessions"
    case "$mode" in
        no) info "write it into them: aidc sync push-settings --sessions"; return 0 ;;
        ask)
            if [ ! -t 0 ]; then
                info "not a terminal, so not asked: aidc sync push-settings --sessions writes it into them"
                return 0
            fi
            printf 'Write the template into these %s session(s)? Each one'"'"'s copy is kept as settings.json.aidc-before. [y/N] ' "$n" >&2
            read -r answer || answer=""
            case "$answer" in y|Y|yes|YES) ;; *) info "left as they are"; return 0 ;; esac ;;
    esac
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        if printf '%s\n' "$tmpl" | k8s_kubectl -n "$ns" exec -i "${s}-dev-0" -c dev -- su vscode -s /bin/sh -c "$SYNC_SETTINGS_WRITE" >/dev/null 2>&1; then
            info "  ${s}: written; its Claude reads it at its next start (aidc restart ${s})"
        else
            err "  ${s}: could not write its settings.json; it is left as it was"
            rc=1
        fi
    done <<<"$behind"
    [ "$rc" = 0 ] || die "the template did not reach every session (above)"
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
