#!/usr/bin/env bash
# aidc storage setup --cluster, unlock, lock, keys: a user's encrypted storage on a self-run cluster
# (docs/design-14-encrypted-storage.md; SEC-12). An admin has given them it (aidc user add
# --encrypted); the key is made here, on the user's machine, and is theirs.
#
# The key is 32 random bytes. The cluster keeps it encrypted with the user's passphrase
# (ConfigMap storage-key), so that any of their machines can unlock; the storage pod
# (storage/zfs-keys.sh) gets it sealed to its public key, for one request.
#
# No key or passphrase is an argument of any program: they go by stdin or a file descriptor.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=../lib/encryption.sh
. "$AIDC_SCRIPTS/lib/encryption.sh"

K8S_STORAGE_KEY=storage-key
ME="${AIDC_ACT_AS_SWITCH:-}"

# ask_secret <prompt>: one line from the terminal, unseen, or from stdin when it is not one.
ask_secret() {
    local v=""
    if [ -t 0 ]; then
        printf '%s: ' "$1" >&2; IFS= read -rs v || true; printf '\n' >&2
    else IFS= read -r v || true; fi
    printf '%s' "$v"
}

# The passphrase by a pipe: a here-string is a file on the disk in older bash.
# storage_wrap <passphrase>, storage_unwrap <passphrase> <text>: the key, on stdin or stdout, under the passphrase.
storage_wrap()   { openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -salt -a -A -pass fd:3 3< <(printf '%s\n' "$1"); }
storage_unwrap() { printf '%s\n' "$2" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -a -A -pass fd:3 3< <(printf '%s\n' "$1") 2>/dev/null; }
is_key() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

# storage_request <verb> [<key> [<new key>]]: asks the storage pod and waits. Sets R_RESULT, R_CODE, R_TEXT,
# R_KEY (open, locked, missing) and R_HELD. Asked again when another request used the public key first.
storage_request() {
    local _
    for _ in 1 2 3; do
        storage_request_once "$@" || return 1
        [ "$R_CODE" = not-sealed-for-this ] || return 0
    done
    err "the storage pod did not take the sealed key: ${R_TEXT}"; return 1
}
storage_request_once() {
    local verb="$1" id pub sealed="" out _; shift
    id=$(openssl rand -hex 16)
    if [ $# -gt 0 ]; then
        # From aidc's own namespace only: in the user's, others could put a key of theirs.
        pub=$(k8s_get "$(k8s_system_ns)" configmap "$K8S_STORAGE_PUBLIC" -o 'jsonpath={.data.key}') \
            || { err "cannot read the storage pod's public key: ${pub}"; return 1; }
        [ -n "$pub" ] || { err "this cluster has no encrypted storage: an admin runs aidc user add ${AIDC_K8S_USER} --encrypted"; return 1; }
        sealed=$(printf 'aidc1 %s %s %s %s' "$ns" "$id" "$verb" "$*" | openssl pkeyutl -encrypt -pubin -inkey <(printf '%s\n' "$pub") \
            -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 | openssl base64 -A) \
            || { err "openssl could not seal the key"; return 1; }
    fi
    # Not checked against the cluster's schema, whose download can take a minute on a slow link.
    jq -n --arg n "$K8S_STORAGE_REQUEST" --arg id "$id" --arg verb "$verb" --arg sealed "$sealed" \
        '{apiVersion: "v1", kind: "ConfigMap", metadata: {name: $n, labels: {"app.kubernetes.io/managed-by": "aidc"}}, data: {id: $id, verb: $verb, sealed: $sealed}}' \
        | k8s_kubectl -n "$ns" apply --validate=false -f - >/dev/null || { err "could not ask the storage pod"; return 1; }
    for _ in $(seq "${AIDC_STORAGE_WAIT:-60}"); do
        out=$(k8s_get "$ns" configmap "$K8S_STORAGE_STATE" -o json) || out=""
        if [ -n "$out" ] && [ "$(printf '%s' "$out" | jq -r '.data.id // ""')" = "$id" ]; then
            R_RESULT=$(printf '%s' "$out" | jq -r '.data.result'); R_CODE=$(printf '%s' "$out" | jq -r '.data.code')
            R_TEXT=$(printf '%s' "$out" | jq -r '.data.text'); R_KEY=$(printf '%s' "$out" | jq -r '.data.key'); R_HELD=$(printf '%s' "$out" | jq -r '.data.held')
            return 0
        fi
        sleep "${AIDC_STORAGE_POLL:-1}"
    done
    k8s_kubectl -n "$ns" delete configmap "$K8S_STORAGE_REQUEST" --ignore-not-found >/dev/null 2>&1 || true
    err "the storage pod does not answer: an admin looks at it (kubectl -n $(k8s_system_ns) get pods -l app=storage)"
    return 1
}
storage_must() { [ "$R_RESULT" = ok ] || die "$1: ${R_TEXT:-$R_CODE}"; }

# read_wrapped: WRAPPED, the key as the cluster keeps it, and WRAPPED_NEXT, the one a replacement
# that stopped half way was to put in its place.
read_wrapped() {
    local out
    out=$(k8s_get "$ns" configmap "$K8S_STORAGE_KEY" -o json) || die "cannot read ${AIDC_K8S_USER}'s key: ${out}"
    [ -n "$out" ] || { WRAPPED="" WRAPPED_NEXT=""; return 0; }
    WRAPPED=$(printf '%s' "$out" | jq -r '.data.key // ""'); WRAPPED_NEXT=$(printf '%s' "$out" | jq -r '.data.next // ""')
}
write_wrapped() { # <key, wrapped> [<next, wrapped>]
    jq -n --arg n "$K8S_STORAGE_KEY" --arg k "$1" --arg x "${2:-}" '{apiVersion: "v1", kind: "ConfigMap",
        metadata: {name: $n, labels: {"app.kubernetes.io/managed-by": "aidc"}}, data: ({key: $k} + (if $x != "" then {next: $x} else {} end))}' \
        | k8s_kubectl -n "$ns" apply --validate=false -f - >/dev/null
}
# The key kept on this machine, which sends it when it finds the storage locked (aidc storage keys
# keep): inside the machine's encrypted folder when there is one, so that a machine whose own disk
# is locked has nothing to send.
kept_file() {
    local d
    d=$(aidc_storage_dir)
    [ -z "$d" ] || [ -z "${AIDC_CONNECTION_DIR:-}" ] || d="${d}/connections/${AIDC_CONNECTION}"   # one a cluster
    printf '%s/storage-keys/%s' "${d:-${AIDC_CONNECTION_STATE:-${XDG_STATE_HOME:-${HOME}/.local/state}/aidc}}" "$ns"
}
kept_key() { # sets KEPT
    KEPT=""
    aidc_storage_require 2>/dev/null || return 0
    KEPT=$(cat "$(kept_file)" 2>/dev/null) || KEPT=""
    is_key "$KEPT" || KEPT=""
}
write_kept() {
    local f; f=$(kept_file)
    mkdir -p "${f%/*}" && chmod 700 "${f%/*}" && (umask 077; printf '%s\n' "$1" > "${f}.new") && mv -f "${f}.new" "$f"
}
# How the last look by cron went, on this machine: nobody sees what cron prints. "<time><tab>ok" or why not.
last_file() { printf '%s/storage-keys/%s.last' "${AIDC_CONNECTION_STATE:-${XDG_STATE_HOME:-${HOME}/.local/state}/aidc}" "$ns"; }
write_last() {
    local f; f=$(last_file)
    mkdir -p "${f%/*}" && printf '%s\t%s\n' "$(date +%s)" "$1" > "${f}.new" && mv -f "${f}.new" "$f"
}
# say_last: a line when the machine that keeps the key would not send it now.
say_last() {
    local at="" why=""
    [ ! -f "$(last_file)" ] || IFS=$'\t' read -r at why < "$(last_file)" || true
    if ! [[ "$at" =~ ^[0-9]+$ ]]; then echo "  it has not looked yet: cron does so each minute"
    elif [ $(($(date +%s) - at)) -gt 600 ]; then echo "  it last looked $((($(date +%s) - at) / 60)) minutes ago: is cron running here?"
    elif [ "$why" != ok ]; then printf '  its last look failed: %s\n' "$why"; fi
}
# login_ends: when this machine's login to the cluster does, if it is a token that says so. Past it
# the key cannot be sent.
login_ends() {
    k8s_kubectl config view --raw --minify -o 'jsonpath={.users[0].user.token}' 2>/dev/null \
        | jq -Rr 'split(".")[1] // empty | gsub("-"; "+") | gsub("_"; "/") | @base64d | fromjson | .exp // empty | todate' 2>/dev/null || true
}
# The line in this user's crontab: cron is on Linux and on a Mac, and runs with nobody logged in.
# It names the user, whoever aidc user use has made the usual one by the time it runs.
quoted() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
cron_set() { # on|off
    local all bin line="" mark="# aidc-storage-unlock:${AIDC_CONNECTION_DIR:+${AIDC_CONNECTION}/}${ns}"
    # What is there is written back: a crontab that could not be read must not be taken for none.
    all=$(crontab -l 2>&1) || case "$all" in *"no crontab"*) all="" ;; *) err "cannot read your crontab: ${all}"; return 1 ;; esac
    all=$(printf '%s\n' "$all" | awk -v m="$mark" 'substr($0, length($0) - length(m) + 1) != m')
    if [ "$1" = on ]; then
        # The installed command by its own name, which an update of aidc keeps.
        bin=$(command -v aidc 2>/dev/null) || bin=""
        [ -n "$bin" ] && [ "$bin" -ef "${AIDC_SCRIPTS}/aidc" ] || bin="${AIDC_SCRIPTS}/aidc"
        case "${bin}${PATH}${KUBECONFIG:-}" in *%*|*$'\n'*) err "cron cannot run a path with % in it"; return 1 ;; esac
        line="* * * * * PATH=$(quoted "$PATH")${KUBECONFIG:+ KUBECONFIG=$(quoted "$KUBECONFIG")} $(quoted "$bin") storage unlock --kept --on ${AIDC_CONNECTION:-cluster} --user ${AIDC_K8S_USER} >/dev/null 2>&1 ${mark}"
    fi
    printf '%s\n' "$all" ${line:+"$line"} | crontab -
}
# Machines that keep the key, named on the user's own ConfigMap so that a forgotten one is seen.
this_machine() { hostname 2>/dev/null | cut -d. -f1 | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-' | sed 's/^-*//; s/-*$//' | cut -c1-40; }
note() { k8s_kubectl -n "$ns" annotate configmap "$K8S_STORAGE_KEY" "$@" --overwrite >/dev/null 2>&1; }
machines() { k8s_get "$ns" configmap "$K8S_STORAGE_KEY" -o json | jq -r '(.metadata.annotations // {}) | keys[] | select(startswith("aidc/machine.")) | ltrimstr("aidc/machine.")' 2>/dev/null || true; }
LOCKED_BY_HAND=aidc/locked-by-hand
STOPPED=aidc/stopped-for-lock

new_passphrase() {
    local a b
    a=$(ask_secret "A passphrase for your storage (12 characters or more)")
    [ "${#a}" -ge 12 ] || die "too short: 12 characters or more"
    b=$(ask_secret "The same again"); [ "$a" = "$b" ] || die "they differ"
    printf '%s' "$a"
}
# get_key: KEY, from the passphrase or, with RECOVERY=1, the recovery key. KEY_NEXT with it when
# a replacement was left half way. PASS is the passphrase.
get_key() {
    KEY="" KEY_NEXT="" PASS=""
    if [ "${RECOVERY:-0}" = 1 ]; then
        KEY=$(ask_secret "Your recovery key" | tr -d ' -' | tr 'A-F' 'a-f')
        is_key "$KEY" || die "that is not a recovery key (64 letters and digits)"
        return 0
    fi
    read_wrapped
    [ -n "$WRAPPED" ] || die "${AIDC_K8S_USER} has no key yet: aidc storage setup --cluster${ME}"
    PASS=$(ask_secret "Your storage passphrase")
    KEY=$(storage_unwrap "$PASS" "$WRAPPED") || KEY=""
    is_key "$KEY" || die "that is not the passphrase (aidc storage unlock --recovery takes the recovery key)"
    [ -z "$WRAPPED_NEXT" ] || KEY_NEXT=$(storage_unwrap "$PASS" "$WRAPPED_NEXT") || KEY_NEXT=""
}
# open_with_key <what to say when it does not>: get_key, and the storage opened with it, which also
# proves it is the storage's own. After a replacement that stopped half way it may be the next
# one: KEY and WRAPPED are then that.
open_with_key() {
    get_key
    storage_request load "$KEY" || exit 1
    if [ "$R_CODE" = wrong-key ] && is_key "$KEY_NEXT"; then
        KEY="$KEY_NEXT" WRAPPED="$WRAPPED_NEXT"
        storage_request load "$KEY" || exit 1
    fi
    storage_must "$1"
}
show_recovery() {
    cat >&2 <<EOT

Your recovery key. It opens your storage without the passphrase. It is shown once and kept nowhere:
write it down where only you can reach it. With both the passphrase and this lost, so is your data.

    $(printf '%s' "$1" | sed 's/.\{8\}/& /g')

EOT
    [ -t 0 ] || return 0
    local a; printf 'Type yes when you have it: ' >&2; read -r a || a=""; [ "$a" = yes ] || die "$2"
}

storage_setup() {
    [ $# = 0 ] || die "aidc storage setup --cluster takes nothing else (got: $*)"
    local class sel pass key wrapped
    class=$(k8s_get "$ns" pvc disk -o 'jsonpath={.spec.storageClassName}') || die "cannot read ${AIDC_K8S_USER}'s disk: ${class}"
    [ -n "$class" ] || die "${AIDC_K8S_USER} is not set up on this cluster: an admin runs aidc user add ${AIDC_K8S_USER} --encrypted"
    k8s_kubectl get storageclass "$(k8s_user_storage_class "$AIDC_K8S_USER")" -o name --request-timeout=10s >/dev/null 2>&1 \
        || die "${AIDC_K8S_USER} has no encrypted storage: an admin runs aidc user add ${AIDC_K8S_USER} --encrypted"
    storage_request status || exit 1
    read_wrapped
    if [ "$R_KEY" = missing ]; then
        # A key kept by a setup that stopped before the storage was made opens nothing: a new one.
        pass=$(new_passphrase) || exit 1
        key=$(openssl rand -hex 32); is_key "$key" || die "openssl made no key"
        wrapped=$(printf '%s' "$key" | storage_wrap "$pass") || die "openssl could not encrypt the key"
        [ "$(storage_unwrap "$pass" "$wrapped")" = "$key" ] || die "the key does not come back from its passphrase; nothing was made"
        show_recovery "$key" "nothing was made"
        # The copy first: storage whose key nobody has would be of no use.
        write_wrapped "$wrapped" || die "could not keep the key; nothing was made"
        storage_request create "$key" || exit 1
        storage_must "the storage was not made"
        info "your encrypted storage is made and open"
    else
        [ -n "$WRAPPED" ] || die "the storage is there and the cluster has no copy of its key: aidc storage unlock --recovery, then aidc storage keys passphrase --recovery"
        info "your encrypted storage is already made (it is ${R_KEY})"
        [ "$R_KEY" = open ] || die "it is locked: aidc storage unlock${ME}, then this again"
    fi
    if [ "$class" != "$(k8s_user_storage_class "$AIDC_K8S_USER")" ]; then
        info "what you have on the cluster is still on its unencrypted disk: an admin moves it (aidc user move ${AIDC_K8S_USER})"
        return 0
    fi
    [ "$(k8s_get "$ns" pvc disk -o 'jsonpath={.status.phase}')" != Bound ] || return 0
    sel=$(k8s_node_selector) || exit 1
    k8s_kubectl -n "$ns" delete pod disk-init --ignore-not-found --wait=true >/dev/null 2>&1 || true
    k8s_render_user "$AIDC_K8S_USER" "$sel" true | yq ea 'select(.kind == "Pod")' - | k8s_kubectl apply -f - >/dev/null
    info "making your disk on it"
    k8s_kubectl -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded pod/disk-init --timeout=300s >/dev/null \
        || die "the disk did not bind; see: kubectl -n ${ns} describe pvc disk"
    k8s_kubectl -n "$ns" delete pod disk-init --wait=false >/dev/null 2>&1 || true
    info "your disk is ready"
}

# send_kept: what cron runs each minute on a machine that keeps the key. Quiet, and only one read
# of the cluster unless there is something to open. Storage its user locked stays locked. What the
# storage pod said long ago is not believed: it is asked.
send_kept() {
    local out rc=0
    out=$(send_kept_once 2>&1) || rc=$?
    if [ "$rc" = 0 ]; then write_last ok; else write_last "$(printf '%s' "$out" | tail -n 1 | cut -c1-300)"; fi
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    return "$rc"
}
send_kept_once() {
    local out f
    kept_key; [ -n "$KEPT" ] || die "the key is not there to send (is this machine's encrypted folder open?)"
    out=$(k8s_kubectl -n "$ns" get configmap "$K8S_STORAGE_STATE" "$K8S_STORAGE_KEY" --ignore-not-found -o json --request-timeout=20s) || exit 1
    [ "$(printf '%s' "$out" | jq -r --arg s "$K8S_STORAGE_STATE" --arg h "$LOCKED_BY_HAND" --argjson old "$K8S_STORAGE_STALE" '
        [(.items[] | select(.metadata.name == $s) | .data | if .key == "open" and now - (.at // "0" | tonumber) > $old then "locked" else .key end), (.items[] | .metadata.annotations[$h] // empty)] | join(" ")')" = locked ] || exit 0
    storage_request load "$KEPT" || exit 1
    if [ "$R_CODE" = wrong-key ]; then
        # The key was replaced elsewhere: this one opens nothing, and asking each minute would not help.
        f=$(kept_file); mv -f "$f" "${f}.refused"; cron_set off
        die "the key this machine keeps is not the storage's any more: aidc storage keys keep${ME}"
    fi
    storage_must "still locked"
    info "opened with the key this machine keeps"
}

storage_unlock() {
    [ "$SEND_KEPT" = 0 ] || { send_kept || exit 1; return 0; }
    storage_request status || exit 1
    case "$R_KEY" in
        open) info "your storage is already open" ;;
        missing) die "${AIDC_K8S_USER} has no encrypted storage yet: aidc storage setup --cluster${ME}" ;;
        *)
            kept_key
            R_RESULT=""
            if [ -n "$KEPT" ] && [ "$RECOVERY" = 0 ]; then storage_request load "$KEPT" || exit 1; fi
            [ "$R_RESULT" = ok ] || open_with_key "still locked"
            info "your storage is open" ;;
    esac
    note "${LOCKED_BY_HAND}-" || true
    k8s_start_workloads "$ns" "$STOPPED" || exit 1
    info "what waited for it starts by itself (aidc list${ME})"
}

storage_lock() {
    local a
    storage_request status || exit 1
    case "$R_KEY" in
        locked)
            note "${LOCKED_BY_HAND}=yes" || die "could not tell the machines that keep your key to leave it locked"
            info "your storage is already locked, and stays so until you unlock it"; return 0 ;;
        missing) die "${AIDC_K8S_USER} has no encrypted storage" ;;
    esac
    [ "$R_HELD" != yes ] || die "aidc holds your key and would open it again: aidc storage keys release${ME} first"
    printf '%s\n' "$K8S_INNER_DOCKER_GOES" >&2
    if [ "$YES" != 1 ]; then
        [ -t 0 ] || die "this stops every session of ${AIDC_K8S_USER} on the cluster, their git container and MCP server: --yes says so"
        printf 'This stops every session of %s on the cluster, their git container and MCP server, until you unlock.\nWork Claude is in the middle of is cut off. Type yes: ' "$AIDC_K8S_USER" >&2
        read -r a || a=""; [ "$a" = yes ] || die "nothing was stopped"
    fi
    # First, or a machine that keeps the key would open it again within the minute.
    note "${LOCKED_BY_HAND}=yes" || die "could not tell the machines that keep your key to leave it locked; nothing was stopped"
    info "stopping what uses it"
    k8s_stop_workloads "$ns" "$STOPPED"
    storage_request lock || { note "${LOCKED_BY_HAND}-" || true; k8s_start_workloads "$ns" "$STOPPED"; exit 1; }
    if [ "$R_RESULT" != ok ]; then note "${LOCKED_BY_HAND}-" || true; k8s_start_workloads "$ns" "$STOPPED" || true; die "not locked, and what was stopped is started again: ${R_TEXT}"; fi
    info "locked. aidc storage unlock${ME} opens it and starts everything again"
}

storage_keys() {
    local verb="${1:-}" pass wrapped new f m
    case "$verb" in
        "")
            storage_request status || exit 1
            printf 'storage: %s\nkey held by aidc: %s\n' "$R_KEY" "$([ "$R_HELD" = yes ] && echo 'yes: it opens by itself after a restart' || echo 'no')"
            kept_key
            printf 'this machine: %s\n' "$(if [ -n "$KEPT" ]; then echo 'keeps the key, and opens the storage after a restart'; elif [ -e "$(kept_file).refused" ]; then echo 'kept a key that has since been replaced'; else echo 'does not keep the key'; fi)"
            [ -z "$KEPT" ] || { say_last; m=$(login_ends); [ -z "$m" ] || printf '  its login to the cluster ends %s: a new one before then: aidc login %s\n' "$m" "${AIDC_CONNECTION:-cluster}"; }
            m=$(machines | paste -sd' ' -); printf 'machines that keep it: %s\n' "${m:-none}"
            [ "$R_HELD" = yes ] || [ -n "$m" ] || printf 'after a restart of the server it waits for you: aidc storage unlock%s\n' "$ME" ;;
        keep)
            command -v crontab >/dev/null 2>&1 || die "crontab not found on PATH: cron is what sends the key"
            aidc_storage_require || exit 1
            open_with_key "the key is not kept"
            write_kept "$KEY" || die "could not write $(kept_file)"
            cron_set on || { rm -f "$(kept_file)"; die "could not add the line to your crontab; the key is not kept"; }
            rm -f "$(kept_file).refused" "$(last_file)"
            note "aidc/machine.$(this_machine)=$(date -u +%F)" || true
            [ "$(uname)" = Darwin ] || pgrep -x 'cron|crond' >/dev/null 2>&1 || err "cron does not seem to be running on this machine: start it, or the key is not sent"
            info "this machine keeps your key ($(kept_file)) and opens the storage within a minute or two of a restart, while it is on"
            m=$(login_ends); [ -z "$m" ] || info "its login to the cluster ends ${m}, and it cannot send the key after that: aidc storage keys${ME} says how it goes. A new login before then: aidc login ${AIDC_CONNECTION:-cluster}"
            [ "$(aidc_enc_path "$(dirname "$(kept_file)")" | cut -d' ' -f1)" = yes ] || info "that disk is not shown to be encrypted: whoever has it has the key (aidc storage check)" ;;
        forget)
            f=$(kept_file)
            cron_set off || die "could not take the line out of your crontab"
            rm -f "$f" "${f}.refused" "$(last_file)"
            note "aidc/machine.$(this_machine)-" || true
            info "this machine no longer keeps your key. One that you cannot reach: aidc storage keys replace${ME} makes its copy useless" ;;
        hold)
            open_with_key "the key is not held"; storage_request hold "$KEY" || exit 1; storage_must "the key is not held"
            info "aidc holds your key, in the cluster's control plane: your storage opens by itself after a restart. An admin of the cluster can read it" ;;
        release)
            storage_request unhold || exit 1; storage_must "the key is still held"
            info "aidc no longer holds your key: after a restart your storage waits for you" ;;
        passphrase)
            open_with_key "the passphrase is as it was"
            pass=$(new_passphrase) || exit 1
            wrapped=$(printf '%s' "$KEY" | storage_wrap "$pass") && [ "$(storage_unwrap "$pass" "$wrapped")" = "$KEY" ] || die "openssl could not encrypt the key; the passphrase is as it was"
            write_wrapped "$wrapped" || die "could not keep it; the passphrase is as it was"
            info "the passphrase is changed; your recovery key is the same" ;;
        replace)
            [ "$RECOVERY" = 0 ] || die "aidc storage keys passphrase --recovery first: a new key is kept under your passphrase"
            open_with_key "the key is as it was"
            new=$(openssl rand -hex 32); is_key "$new" || die "openssl made no key"
            wrapped=$(printf '%s' "$new" | storage_wrap "$PASS") && [ "$(storage_unwrap "$PASS" "$wrapped")" = "$new" ] || die "openssl could not encrypt the key; nothing changed"
            show_recovery "$new" "nothing changed: the old recovery key is still the one"
            # Both are kept until the storage has the new one, so stopping anywhere loses neither.
            write_wrapped "$WRAPPED" "$wrapped" || die "could not keep the new key; nothing changed"
            storage_request rekey "$KEY" "$new" || exit 1
            storage_must "the key is as it was"
            write_wrapped "$wrapped" || die "the storage has the new key, and the old copy is still kept beside it: run aidc storage unlock${ME} as usual"
            kept_key; [ -z "$KEPT" ] || write_kept "$new" || err "this machine still keeps the old key: aidc storage keys keep${ME}"
            for m in $(machines); do [ "$m" = "$(this_machine)" ] || note "aidc/machine.${m}-" || true; done
            info "your storage has a new key; the old recovery key opens nothing. On each other machine that kept the old one: aidc storage keys keep${ME}" ;;
        *) die "aidc storage keys: keep, forget, hold, release, passphrase or replace (got: ${verb})" ;;
    esac
}

VERB="${1:?a verb}"; shift
RECOVERY=0 YES=0 SEND_KEPT=0 REST=()
for a in "$@"; do case "$a" in --recovery) RECOVERY=1 ;; --yes) YES=1 ;; --kept) SEND_KEPT=1 ;; --cluster) ;; -*) die "aidc storage ${VERB}: unknown option ${a}" ;; *) REST+=("$a") ;; esac; done
command -v openssl >/dev/null 2>&1 || die "openssl not found on PATH"
k8s_require || exit 1
ns=$(k8s_user_ns "$AIDC_K8S_USER")
umask 077
case "$VERB" in
    setup) storage_setup ${REST[@]+"${REST[@]}"} ;;
    unlock|lock) [ ${#REST[@]} = 0 ] || die "aidc storage ${VERB} takes no name (got: ${REST[*]})"; "storage_$VERB" ;;
    keys) [ ${#REST[@]} -le 1 ] || die "one at a time (got: ${REST[*]})"; storage_keys ${REST[@]+"${REST[@]}"} ;;
    *) die "unknown: ${VERB}" ;;
esac
