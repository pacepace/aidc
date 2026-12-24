#!/usr/bin/env bash
# aidc-zfs-keys: makes, opens and locks each user's encrypted ZFS dataset, on the node that has the
# pool (docs/design-14-encrypted-storage.md, "A self-run cluster").
#
# A user asks by writing the ConfigMap storage-request in their own namespace; the answer goes to
# storage-state beside it. The namespace says whose dataset it is: a request names none. A key in
# a request is sealed to this pod's public key (ConfigMap storage-public-key in aidc's namespace)
# with the namespace, the request's id and its verb, so it serves that one request. The pair is
# replaced after every sealed request, and its private half is only ever in this pod's memory.
#
# Verbs: create, load, hold (keep the key for restarts), rekey: with a key. lock, unhold, status:
# without one.
#
# No key reaches a log, an argument list or a disk: zfs and openssl read it on stdin.

set -uo pipefail

SYSTEM_NS="${AIDC_SYSTEM_NAMESPACE:?}"
USER_NS_PREFIX="${AIDC_USER_NAMESPACE_PREFIX:?}"   # aidc-u-
PARENT="${AIDC_ZFS_PARENT:?}"                      # pool/dataset the users' datasets are made in
KEYS="${AIDC_KEYS_DIR:-/run/keys}"                 # a tmpfs
API="${AIDC_API:-https://kubernetes.default.svc}"
SA="${AIDC_SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
POLL="${AIDC_POLL_SECONDS:-3}"

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }

# The node's own zfs, which matches its kernel module. One that hangs is ended, so that the loop
# goes on for everyone else; a hang the kernel does not end is the liveness probe's (alive).
zfs_() {
    local cmd=(zfs)
    [ -z "${AIDC_HOST_ROOT:-}" ] || cmd=(chroot "$AIDC_HOST_ROOT" zfs)
    if command -v timeout >/dev/null 2>&1; then cmd=(timeout -k 10 "${AIDC_ZFS_TIMEOUT:-120}" "${cmd[@]}"); fi
    LC_ALL=C "${cmd[@]}" "$@"
}

# alive: when the loop last went round; the pod's liveness probe reads it.
alive() { date +%s > "$KEYS/alive"; }

# api <method> <path> [content type]: the body, if any, on stdin. Prints the answer; returns 1 on
# any error, 4 when there is no such object.
api() {
    local method="$1" path="$2" type="${3:-}" out code
    local args=(-sS --max-time 20 --cacert "$SA/ca.crt" -X "$method" -w '\n%{http_code}' -H @-)
    # The token is read from a descriptor, not an argument; a body then needs a file, in the tmpfs.
    if [ -n "$type" ]; then
        cat > "$KEYS/body" || return 1
        args+=(-H "Content-Type: $type" --data-binary "@$KEYS/body")
    fi
    out=$(printf 'Authorization: Bearer %s\n' "$(cat "$SA/token")" | curl "${args[@]}" "$API$path" 2>&1)
    rm -f "$KEYS/body"
    code="${out##*$'\n'}"
    case "$code" in
        2??) printf '%s' "${out%$'\n'*}" ;;
        404) return 4 ;;
        *) log "api: $method $path: ${code}" >&2; return 1 ;;
    esac
}

# put_object <collection path> <name>: server-side apply of the object on stdin.
put_object() {
    api PATCH "$1/$2?fieldManager=aidc-zfs-keys&force=true" application/apply-patch+yaml >/dev/null
}

# new_pair: a fresh key pair, its public half published. One that could not be published is marked,
# and round publishes it: until then what users seal is to the pair before it.
new_pair() {
    (umask 077; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$KEYS/new.pem" 2>/dev/null) \
        && openssl pkey -in "$KEYS/new.pem" -pubout -out "$KEYS/new.pub" 2>/dev/null \
        && mv "$KEYS/new.pem" "$KEYS/pair.pem" && mv "$KEYS/new.pub" "$KEYS/pair.pub" || return 1
    : > "$KEYS/unpublished"
    publish_pair
}
publish_pair() {
    jq -n --arg ns "$SYSTEM_NS" --rawfile k "$KEYS/pair.pub" '{apiVersion: "v1", kind: "ConfigMap",
        metadata: {name: "storage-public-key", namespace: $ns, labels: {"app.kubernetes.io/managed-by": "aidc"}},
        data: {key: $k}}' | put_object "/api/v1/namespaces/$SYSTEM_NS/configmaps" storage-public-key \
        && rm -f "$KEYS/unpublished"
}

# answer <namespace> <id> <ok|refused> <code> <text>
answer() {
    local ds status held=no
    ds=$(dataset "$1"); status=$(key_status "$ds")
    [ ! -s "$KEYS/held.$1" ] || held=yes
    jq -n --arg ns "$1" --arg id "$2" --arg result "$3" --arg code "$4" --arg text "$5" \
        --arg ds "$ds" --arg status "$status" --arg held "$held" --arg at "$(date +%s)" '{apiVersion: "v1", kind: "ConfigMap",
        metadata: {name: "storage-state", namespace: $ns, labels: {"app.kubernetes.io/managed-by": "aidc"}},
        data: {id: $id, result: $result, code: $code, text: $text, dataset: $ds, key: $status, held: $held, at: $at}}' \
        | put_object "/api/v1/namespaces/$1/configmaps" storage-state
    printf '%s' "$status" > "$KEYS/said.$1"; date +%s > "$KEYS/beat.$1"
    log "$1: $3 $4 ($status)"
}

dataset() { printf '%s/u-%s' "$PARENT" "${1#"$USER_NS_PREFIX"}"; }

# key_status <dataset>: open, locked, missing or unencrypted; unknown when zfs did not say.
key_status() {
    local out
    if ! out=$(zfs_ get -H -o value encryptionroot,keystatus "$1" 2>&1 </dev/null); then
        case "$out" in *"does not exist"*) echo missing ;; *) echo unknown ;; esac
        return 0
    fi
    case "$out" in
        "$1"$'\n'available) echo open ;;
        "$1"$'\n'unavailable) echo locked ;;
        *) echo unencrypted ;;
    esac
}

# unseal <namespace> <id> <verb> <sealed, base64>: the key (64 hex digits), or return 1. The text
# sealed is "aidc1 <namespace> <id> <verb> <key>[ <new key>]"; the rest of it is printed.
unseal() {
    local text
    text=$(printf '%s' "$4" | base64 -d 2>/dev/null | openssl pkeyutl -decrypt -inkey "$KEYS/pair.pem" \
        -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 2>/dev/null | tr -d '\0') || return 1
    case "$text" in "aidc1 $1 $2 $3 "*) text="${text#"aidc1 $1 $2 $3 "}" ;; *) return 1 ;; esac
    [[ "$text" =~ ^[0-9a-f]{64}(\ [0-9a-f]{64})?$ ]] || return 1
    printf '%s' "$text"
}

# hold <namespace> <key>: kept in a Secret in aidc's namespace, which is on the control plane's
# nodes, not on the disks it opens.
hold() {
    printf '%s' "$2" | jq -Rs --arg n "storage-key-$1" --arg ns "$SYSTEM_NS" '{apiVersion: "v1", kind: "Secret",
        metadata: {name: $n, namespace: $ns, labels: {"app.kubernetes.io/managed-by": "aidc"}}, stringData: {key: .}}' \
        | put_object "/api/v1/namespaces/$SYSTEM_NS/secrets" "storage-key-$1" || return 1
    : > "$KEYS/held.$1"; echo yes > "$KEYS/held.$1"
}

# held_key <namespace>: the key kept for it; return 4 when none is.
held_key() {
    local out rc=0
    out=$(api GET "/api/v1/namespaces/$SYSTEM_NS/secrets/storage-key-$1") || rc=$?
    [ "$rc" = 0 ] || return "$rc"
    printf '%s' "$out" | jq -r '.data.key // "" | @base64d'
}

# try_key <dataset> <key> [-n]: opens it (with -n, only says whether it would). Returns 1 when zfs
# says the key is another's, and 2 when it failed for any other reason, which TRY_TEXT says: a
# machine that keeps the key gives it up on the first and tries again on the second.
try_key() {
    TRY_TEXT=$(printf '%s\n' "$2" | zfs_ load-key ${3:+"$3"} -L prompt "$1" 2>&1) && return 0
    case "$TRY_TEXT" in *"ncorrect key"*) return 1 ;; esac
    TRY_TEXT="${TRY_TEXT//$2/<key>}"; TRY_TEXT="${TRY_TEXT:-zfs did not answer in time}"
    return 2
}
# answer_key <namespace> <id> <what try_key returned>: the refusal.
answer_key() {
    if [ "$3" = 1 ]; then answer "$1" "$2" refused wrong-key "that key does not open this storage"
    else answer "$1" "$2" refused zfs-failed "$TRY_TEXT"; fi
}

# serve_known <namespace> <id> <verb:status> <dataset> <key> <new key>: the verbs that depend on
# whether aidc holds the key.
serve_known() {
    local ns="$1" id="$2" ds="$4" key="$5" new="$6" out rc=0
    case "$3" in
        rekey:open)
            [ -z "$new" ] || try_key "$ds" "$key" -n || rc=$?
            if [ -z "$new" ]; then answer "$ns" "$id" refused bad-request "no new key"
            elif [ "$rc" != 0 ]; then answer_key "$ns" "$id" "$rc"
            # The held copy first: with a crash between the two, the old key still opens it by hand.
            elif [ -s "$KEYS/held.$ns" ] && ! hold "$ns" "$new"; then answer "$ns" "$id" refused cluster-failed "the held key could not be replaced"
            elif out=$(printf '%s\n%s\n' "$new" "$new" | zfs_ change-key -o keyformat=hex -o keylocation=prompt "$ds" 2>&1); then answer "$ns" "$id" ok rekeyed ""
            else
                [ ! -s "$KEYS/held.$ns" ] || hold "$ns" "$key" || log "$ns: the held key is not the storage's"
                answer "$ns" "$id" refused zfs-failed "${out//$new/<key>}"
            fi ;;
        rekey:locked) answer "$ns" "$id" refused locked "unlock the storage first" ;;
        lock:locked) answer "$ns" "$id" ok already-locked "" ;;
        lock:open)
            # A held key would open it again at the next look.
            if [ -s "$KEYS/held.$ns" ]; then answer "$ns" "$id" refused held "aidc holds this key and would open it again: stop holding it first"
            elif out=$(zfs_ unload-key -r "$ds" 2>&1 </dev/null); then answer "$ns" "$id" ok locked ""
            else answer "$ns" "$id" refused in-use "something still uses this storage: ${out}"; fi ;;
    esac
}

# serve_request <namespace> <request JSON>
serve_request() {
    local ns="$1" id verb sealed ds status keys="" key new="" out sealed_used=0 rc=0
    id=$(printf '%s' "$2" | jq -r '.data.id // ""'); verb=$(printf '%s' "$2" | jq -r '.data.verb // ""')
    sealed=$(printf '%s' "$2" | jq -r '.data.sealed // ""')
    ds=$(dataset "$ns"); status=$(key_status "$ds")
    if ! [[ "$id" =~ ^[0-9a-f]{32}$ ]]; then answer "$ns" "" refused bad-request "the request has no usable id"; return; fi
    case "$verb" in
        create|load|hold|rekey)
            sealed_used=1
            if ! keys=$(unseal "$ns" "$id" "$verb" "$sealed"); then
                # Published again, so that asking again works whatever became of the last one.
                publish_pair || : > "$KEYS/unpublished"
                answer "$ns" "$id" refused not-sealed-for-this "the key was sealed for another request or to a public key since replaced: ask again"
                return
            fi ;;
    esac
    key="${keys%% *}"; [ "$key" = "$keys" ] || new="${keys#* }"
    case "$verb:$status" in
        *:unknown) answer "$ns" "$id" refused zfs-failed "zfs does not answer on the node" ;;
        status:*) answer "$ns" "$id" ok status "" ;;
        create:missing)
            if out=$(printf '%s\n%s\n' "$key" "$key" | zfs_ create -o encryption=aes-256-gcm -o keyformat=hex -o keylocation=prompt \
                    -o mountpoint=none -o canmount=off "$ds" 2>&1); then answer "$ns" "$id" ok created ""
            else answer "$ns" "$id" refused zfs-failed "${out//$key/<key>}"; fi ;;
        create:*) answer "$ns" "$id" refused exists "this user has a dataset already" ;;
        *:missing) answer "$ns" "$id" refused no-dataset "this user has no encrypted storage" ;;
        *:unencrypted) answer "$ns" "$id" refused unencrypted "the dataset is there and has no key of its own" ;;
        # A key may be held that this pod has not read yet: neither may pass it by.
        rekey:*|lock:open) if [ ! -e "$KEYS/seen.$ns" ]; then answer "$ns" "$id" refused cluster-failed "cannot tell yet whether aidc holds this key: try again"; else serve_known "$ns" "$id" "$verb:$status" "$ds" "$key" "$new"; fi ;;
        load:open) if try_key "$ds" "$key" -n; then answer "$ns" "$id" ok already-open ""; else answer_key "$ns" "$id" "$?"; fi ;;
        load:locked) if try_key "$ds" "$key"; then answer "$ns" "$id" ok opened ""; else answer_key "$ns" "$id" "$?"; fi ;;
        hold:*)
            try_key "$ds" "$key" -n || rc=$?
            if [ "$rc" != 0 ]; then answer_key "$ns" "$id" "$rc"
            elif hold "$ns" "$key"; then answer "$ns" "$id" ok held ""
            else answer "$ns" "$id" refused cluster-failed "the key could not be kept"; fi ;;
        unhold:*)
            api DELETE "/api/v1/namespaces/$SYSTEM_NS/secrets/storage-key-$ns" >/dev/null || rc=$?
            if [ "$rc" = 0 ] || [ "$rc" = 4 ]; then rm -f "$KEYS/held.$ns"; answer "$ns" "$id" ok not-held ""
            else answer "$ns" "$id" refused cluster-failed "the held key could not be removed"; fi ;;
        *) answer "$ns" "$id" refused bad-request "no such verb" ;;
    esac
    [ "$sealed_used" = 0 ] || new_pair || log "no new key pair: the next sealed request is refused"
}

# open_held <namespace>: after a restart, a dataset whose key aidc holds is opened. The mark in
# the tmpfs says a key is held; it is found again from the Secret when the pod is new.
open_held() {
    local ns="$1" key rc=0 ds
    ds=$(dataset "$ns")
    [ "$(key_status "$ds")" = locked ] || [ ! -e "$KEYS/seen.$ns" ] || return 0
    key=$(held_key "$ns") || rc=$?
    case "$rc" in
        0) echo yes > "$KEYS/held.$ns" ;;
        4) rm -f "$KEYS/held.$ns"; : > "$KEYS/seen.$ns"; return 0 ;;
        *) return 0 ;;   # not known: looked at again
    esac
    : > "$KEYS/seen.$ns"
    [ "$(key_status "$ds")" = locked ] || return 0
    rc=0; try_key "$ds" "$key" || rc=$?
    # Said once each; tried again at every look.
    if [ "$rc" = 0 ]; then rm -f "$KEYS/bad.$ns"; answer "$ns" "" ok opened "with the key aidc holds"
    elif [ "$(cat "$KEYS/bad.$ns" 2>/dev/null)" != "$rc" ]; then echo "$rc" > "$KEYS/bad.$ns"; answer_key "$ns" "" "$rc"; fi
}

# say_change <namespace>: what storage-state says is what aidc's commands go by, so a dataset that
# opened or locked without a request (the node restarted) is said as well. What still holds is said
# to hold each minute (data.at): once that is old, nobody takes it for the state of the storage.
say_change() {
    local status now
    status=$(key_status "$(dataset "$1")")
    [ "$status" != unknown ] || return 0
    if [ "$status" = "$(cat "$KEYS/said.$1" 2>/dev/null)" ]; then
        now=$(date +%s)
        [ $((now - $(cat "$KEYS/beat.$1" 2>/dev/null || echo 0))) -ge "${AIDC_BEAT_SECONDS:-60}" ] || return 0
        if jq -n --arg at "$now" '{data: {at: $at}}' \
            | api PATCH "/api/v1/namespaces/$1/configmaps/storage-state" application/merge-patch+json >/dev/null; then echo "$now" > "$KEYS/beat.$1"; return 0; fi
    fi
    answer "$1" "" ok status ""
}

# remove <user>: an admin's, by exec, once the user's volumes are gone: their empty dataset and the
# key held for it. zfs refuses one that still has a volume.
remove() {
    local ns="${USER_NS_PREFIX}$1" ds rc=0 out
    ds=$(dataset "$ns")
    case "$(key_status "$ds")" in
        missing) ;;
        unknown|unencrypted) echo "cannot tell what ${ds} is: left as it is" >&2; return 1 ;;
        *) out=$(zfs_ destroy "$ds" 2>&1 </dev/null) || { echo "$out" >&2; return 1; } ;;
    esac
    # A temporary folder of its own: the loop uses the other.
    KEYS=$(mktemp -d "$KEYS/remove.XXXXXX") || return 1
    api DELETE "/api/v1/namespaces/$SYSTEM_NS/secrets/storage-key-$ns" >/dev/null || rc=$?
    rmdir "$KEYS" 2>/dev/null
    [ "$rc" = 0 ] || [ "$rc" = 4 ]
}

# round: one look at every encrypted user's namespace.
round() {
    local list ns req path rc
    [ ! -e "$KEYS/unpublished" ] || publish_pair || return 1
    list=$(api GET "/api/v1/namespaces?labelSelector=aidc%2Frole%3Duser%2Caidc%2Fencrypted") || return 1
    for ns in $(printf '%s' "$list" | jq -r '.items[].metadata.name'); do
        case "$ns" in "$USER_NS_PREFIX"?*) ;; *) continue ;; esac
        [[ "$ns" =~ ^[a-z0-9-]+$ ]] || continue
        alive
        open_held "$ns"
        path="/api/v1/namespaces/$ns/configmaps/storage-request"; rc=0
        req=$(api GET "$path") || rc=$?
        if [ "$rc" = 4 ]; then say_change "$ns"; fi
        [ "$rc" = 0 ] || continue
        # Taken before it is served, so a crash cannot serve it twice.
        api DELETE "$path" >/dev/null || continue
        serve_request "$ns" "$req"
    done
}

main() {
    mkdir -p "$KEYS" && chmod 0700 "$KEYS" || exit 1
    rm -f "$KEYS/pair.pem"   # a restarted container keeps the folder: never the pair of the last one
    alive
    until new_pair || [ -s "$KEYS/pair.pem" ]; do log "cannot make a key pair; trying again"; alive; sleep "$POLL"; done
    log "ready: users' datasets are in $PARENT"
    while :; do
        alive
        round || log "the cluster did not answer"
        sleep "$POLL"
    done
}

# shellcheck disable=SC2317
if [ "${BASH_SOURCE[0]}" = "$0" ]; then case "${1:-}" in remove) remove "${2:?a user}" ;; *) main ;; esac; fi
