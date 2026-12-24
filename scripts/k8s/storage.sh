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

# The user's workloads, so that nothing uses the storage while it is locked. How many of each ran
# is kept on them; start_all puts it back.
STOPPED=aidc/stopped-for-lock
storage_workloads() { k8s_kubectl -n "$ns" get deployments,statefulsets -o json --request-timeout=20s; }
stop_all() {
    local all kind name n
    all=$(storage_workloads) || die "the cluster did not answer; nothing was stopped"
    while read -r kind name n; do
        [ -n "$kind" ] || continue
        k8s_kubectl -n "$ns" patch "$kind" "$name" --type=merge \
            -p "{\"metadata\":{\"annotations\":{\"${STOPPED}\":\"${n}\"}},\"spec\":{\"replicas\":0}}" >/dev/null || { start_all; die "could not stop ${name}; started again what was stopped"; }
    done <<<"$(printf '%s' "$all" | jq -r '.items[] | select((.spec.replicas // 1) > 0) | "\(.kind | ascii_downcase) \(.metadata.name) \(.spec.replicas // 1)"')"
    k8s_kubectl -n "$ns" wait --for=delete pod --all --timeout=120s >/dev/null 2>&1 || true
}
start_all() {
    local all kind name n rc=0
    all=$(storage_workloads) || { err "the cluster did not answer: run aidc storage unlock${ME} again to start what was stopped"; return 1; }
    while read -r kind name n; do
        [ -n "$kind" ] || continue
        k8s_kubectl -n "$ns" patch "$kind" "$name" --type=merge \
            -p "{\"metadata\":{\"annotations\":{\"${STOPPED}\":null}},\"spec\":{\"replicas\":${n}}}" >/dev/null || { err "could not start ${name}"; rc=1; }
    done <<<"$(printf '%s' "$all" | jq -r --arg a "$STOPPED" '.items[] | select(.metadata.annotations[$a] // "" | test("^[0-9]+$")) | "\(.kind | ascii_downcase) \(.metadata.name) \(.metadata.annotations[$a])"')"
    return "$rc"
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
        info "what you have on the cluster is still on its unencrypted disk: aidc storage move --cluster${ME} moves it"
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

storage_unlock() {
    storage_request status || exit 1
    case "$R_KEY" in
        open) info "your storage is already open" ;;
        missing) die "${AIDC_K8S_USER} has no encrypted storage yet: aidc storage setup --cluster${ME}" ;;
        *)
            open_with_key "still locked"
            info "your storage is open" ;;
    esac
    start_all || exit 1
    info "what waited for it starts by itself (aidc list${ME})"
}

storage_lock() {
    local a
    storage_request status || exit 1
    case "$R_KEY" in
        locked) info "your storage is already locked"; return 0 ;;
        missing) die "${AIDC_K8S_USER} has no encrypted storage" ;;
    esac
    [ "$R_HELD" != yes ] || die "aidc holds your key and would open it again: aidc storage keys release${ME} first"
    if [ "$YES" != 1 ]; then
        [ -t 0 ] || die "this stops every session of ${AIDC_K8S_USER} on the cluster, their git container and MCP server: --yes says so"
        printf 'This stops every session of %s on the cluster, their git container and MCP server, until you unlock.\nWork Claude is in the middle of is cut off. Type yes: ' "$AIDC_K8S_USER" >&2
        read -r a || a=""; [ "$a" = yes ] || die "nothing was stopped"
    fi
    info "stopping what uses it"
    stop_all
    storage_request lock || { start_all; exit 1; }
    if [ "$R_RESULT" != ok ]; then start_all || true; die "not locked, and what was stopped is started again: ${R_TEXT}"; fi
    info "locked. aidc storage unlock${ME} opens it and starts everything again"
}

storage_keys() {
    local verb="${1:-}" pass wrapped new
    case "$verb" in
        "")
            storage_request status || exit 1
            printf 'storage: %s\nkey held by aidc: %s\n' "$R_KEY" "$([ "$R_HELD" = yes ] && echo 'yes: it opens by itself after a restart' || echo 'no: after a restart it waits for you')" ;;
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
            info "your storage has a new key; the old recovery key opens nothing" ;;
        *) die "aidc storage keys: hold, release, passphrase or replace (got: ${verb})" ;;
    esac
}

VERB="${1:?a verb}"; shift
RECOVERY=0 YES=0 REST=()
for a in "$@"; do case "$a" in --recovery) RECOVERY=1 ;; --yes) YES=1 ;; --cluster) ;; -*) die "aidc storage ${VERB}: unknown option ${a}" ;; *) REST+=("$a") ;; esac; done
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
