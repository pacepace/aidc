#!/usr/bin/env bash
# Unit tests for the storage node's pod (storage/zfs-keys.sh; SEC-12): whose dataset a request
# opens, what a sealed key is good for, and that no key is left where it can be read.
#
# zfs and curl are PATH stubs (a folder of datasets, a folder of objects); the sealing is real.
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/zfs-keys-$$"
PASS=0 FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
for t in jq openssl; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
mkdir -p "$SCRATCH/bin" "$SCRATCH/pool" "$SCRATCH/api" "$SCRATCH/sa" "$SCRATCH/keys"
echo token-of-the-pod > "$SCRATCH/sa/token"; : > "$SCRATCH/sa/ca.crt"

ok() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }

# A dataset is a folder with its key, whether it is loaded, and whether something uses it.
cat > "$SCRATCH/bin/zfs" <<'STUB'
#!/usr/bin/env bash
echo "zfs $*" >> "$T/argv"
[ ! -e "$T/zfs-broken" ] || { echo "internal error" >&2; exit 1; }
verb="$1"; ds="${*: -1}"; d="$T/pool/${ds//\//_}"
gone() { echo "cannot open '$ds': dataset does not exist" >&2; exit 1; }
case "$verb" in
    get) [ -d "$d" ] || gone
        if [ ! -e "$d/key" ]; then printf -- '-\n-\n'; elif [ -e "$d/loaded" ]; then printf '%s\navailable\n' "$ds"; else printf '%s\nunavailable\n' "$ds"; fi ;;
    create) read -r a; read -r b; [ "$a" = "$b" ] && [ ${#a} = 64 ] || exit 1; mkdir "$d" && echo "$a" > "$d/key" && : > "$d/loaded" ;;
    load-key) read -r a; [ "$a" = "$(cat "$d/key")" ] || { echo "Key load error: Incorrect key provided" >&2; exit 1; }
        case " $* " in *" -n "*) ;; *) : > "$d/loaded" ;; esac ;;
    unload-key) [ ! -e "$d/busy" ] || { echo "'$ds' is busy" >&2; exit 1; }; rm "$d/loaded" ;;
    change-key) read -r a; read -r b; [ -e "$d/loaded" ] && [ "$a" = "$b" ] || exit 1; echo "$a" > "$d/key" ;;
    *) exit 1 ;;
esac
STUB
# The API: an object is a file named by its path.
cat > "$SCRATCH/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$T/argv"
grep -qx 'Authorization: Bearer token-of-the-pod' || { printf 'who\n401'; exit 0; }
m="" body="" url="${*: -1}"
while [ $# -gt 0 ]; do case "$1" in -X) m="$2"; shift ;; --data-binary) body="${2#@}"; shift ;; esac; shift; done
p="${url#https://kubernetes.default.svc}"; q="${p#*\?}"; p="${p%%\?*}"; f="$T/api/${p//\//_}"
[ ! -e "$T/api-refuses" ] || ! grep -q "$(cat "$T/api-refuses")" <<<"$m $p" || { printf 'no\n403'; exit 0; }
case "$m $p" in
    "GET /api/v1/namespaces") [ "$q" = "labelSelector=aidc%2Frole%3Duser%2Caidc%2Fencrypted%3Dtrue" ] || { printf 'x\n400'; exit 0; }
        jq -Rn '{items: [inputs | {metadata: {name: .}}]}' < "$T/namespaces"; printf '\n200' ;;
    GET*) if [ -e "$f" ]; then cat "$f"; printf '\n200'; else printf 'none\n404'; fi ;;
    DELETE*) if [ -e "$f" ]; then rm "$f"; printf '{}\n200'; else printf 'none\n404'; fi ;;
    PATCH*) jq 'if .stringData then .data = (.stringData | map_values(@base64)) | del(.stringData) else . end' "$body" > "$f.new" && mv "$f.new" "$f"; printf '{}\n200' ;;
esac
STUB
chmod +x "$SCRATCH/bin/"*
export T="$SCRATCH" PATH="$SCRATCH/bin:$PATH"
[ "$(command -v zfs)" = "$SCRATCH/bin/zfs" ] && [ "$(command -v curl)" = "$SCRATCH/bin/curl" ] || { echo "FAIL: the stubs are not first on PATH"; exit 1; }
export AIDC_SYSTEM_NAMESPACE=aidc-system AIDC_USER_NAMESPACE_PREFIX=aidc-u- AIDC_ZFS_PARENT=tank/aidc \
    AIDC_KEYS_DIR="$SCRATCH/keys" AIDC_SA_DIR="$SCRATCH/sa" AIDC_POLL_SECONDS=0
unset AIDC_HOST_ROOT
printf 'aidc-u-alice\naidc-u-bob\n' > "$SCRATCH/namespaces"

# shellcheck source=../../storage/zfs-keys.sh
. "$AIDC_ROOT/storage/zfs-keys.sh"
LOG="$SCRATCH/log"
turn() { round >> "$LOG" 2>&1; }
A=$(openssl rand -hex 32) B=$(openssl rand -hex 32) A2=$(openssl rand -hex 32)

pub() { jq -r .data.key "$SCRATCH/api/_api_v1_namespaces_aidc-system_configmaps_storage-public-key"; }
# seal <text>: as a user's machine does it
seal() { pub > "$SCRATCH/pub"; printf '%s' "$1" | openssl pkeyutl -encrypt -pubin -inkey "$SCRATCH/pub" -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 | base64 | tr -d '\n'; }
REQ() { printf '%s/api/_api_v1_namespaces_aidc-u-%s_configmaps_storage-request' "$SCRATCH" "$1"; }
put() { jq -n --arg id "$2" --arg v "$3" --arg s "$4" '{data: {id: $id, verb: $v, sealed: $s}}' > "$(REQ "$1")"; }
state() { jq -r ".data.$2" "$SCRATCH/api/_api_v1_namespaces_aidc-u-$1_configmaps_storage-state"; }
# ask <user> <verb> [key [new key]]: one request, served; prints "<result> <code> <key status>"
ask() {
    local id sealed="" u="$1" v="$2"; id=$(openssl rand -hex 16); shift 2
    [ $# = 0 ] || sealed=$(seal "aidc1 aidc-u-$u $id $v $*")
    put "$u" "$id" "$v" "$sealed"; turn
    [ "$(state "$u" id)" = "$id" ] || { echo "no answer"; return; }
    echo "$(state "$u" result) $(state "$u" code) $(state "$u" key)"
}

new_pair >> "$LOG" 2>&1
echo "== a user's storage"
ok "no storage yet" "ok status missing" "$(ask alice status)"
ok "loading what is not there" "refused no-dataset missing" "$(ask alice load "$A")"
ok "made, and open" "ok created open" "$(ask alice create "$A")"
ok "it is the namespace's own dataset" "tank/aidc/u-alice" "$(state alice dataset)"
ok "made once" "refused exists open" "$(ask alice create "$B")"
ok "bob's is his own" "ok created open" "$(ask bob create "$B")"
: > "$SCRATCH/pool/tank_aidc_u-alice/busy"
ok "in use, it is not locked" "refused in-use open" "$(ask alice lock)"
rm "$SCRATCH/pool/tank_aidc_u-alice/busy"
ok "locked" "ok locked locked" "$(ask alice lock)"
ok "bob's is still open" "ok status open" "$(ask bob status)"
ok "another key" "refused wrong-key locked" "$(ask alice load "$B")"
ok "its key" "ok opened open" "$(ask alice load "$A")"
ok "a wrong key when it is open is said" "refused wrong-key open" "$(ask alice load "$B")"
ok "a new key" "ok rekeyed open" "$(ask alice rekey "$A" "$A2")"
ask alice lock >/dev/null
ok "the old key no longer opens it" "refused wrong-key locked" "$(ask alice load "$A")"
ok "the new one does" "ok opened open" "$(ask alice load "$A2")"
ok "no such verb" "refused bad-request open" "$(ask alice destroy)"

echo "== what a sealed key is good for"
ask alice lock >/dev/null
id=$(openssl rand -hex 16); s=$(seal "aidc1 aidc-u-alice $id load $A2")
put bob "$id" load "$s"; turn
ok "alice's request in bob's namespace" "not-sealed-for-this" "$(state bob code)"
ok "and alice's stays locked" "ok status locked" "$(ask alice status)"
id=$(openssl rand -hex 16); s=$(seal "aidc1 aidc-u-alice $id load $A2")
put alice "$(openssl rand -hex 16)" load "$s"; turn
ok "under another id" "not-sealed-for-this" "$(state alice code)"
id=$(openssl rand -hex 16); s=$(seal "aidc1 aidc-u-alice $id load $A2")
put alice "$id" hold "$s"; turn
ok "under another verb" "not-sealed-for-this" "$(state alice code)"
id=$(openssl rand -hex 16); s=$(seal "aidc1 aidc-u-alice $id load $A2")
put alice "$id" load "$s"; turn; ok "as it was meant" opened "$(state alice code)"
ask alice lock >/dev/null
put alice "$id" load "$s"; turn
ok "the same request again, after a lock" "not-sealed-for-this locked" "$(state alice code) $(state alice key)"
id=$(openssl rand -hex 16); s=$(seal "aidc1 aidc-u-alice $id load $A2")
put alice "$id" load "${s:0:200}"; turn; ok "cut short" not-sealed-for-this "$(state alice code)"
put alice "$id" load ""; turn; ok "nothing sealed" not-sealed-for-this "$(state alice code)"
ok "a key that is not 64 hex digits" "refused not-sealed-for-this locked" "$(ask alice load "short")"
put alice "../x" status ""; turn; ok "an id of another form" bad-request "$(state alice code)"
printf 'aidc-u-alice\naidc-u-bob\nkube-system\n' > "$SCRATCH/namespaces"
jq -n '{data: {id: "0123456789abcdef0123456789abcdef", verb: "status"}}' > "$SCRATCH/api/_api_v1_namespaces_kube-system_configmaps_storage-request"
turn; ok "a namespace that is no aidc user's is not served" yes "$([ -e "$SCRATCH/api/_api_v1_namespaces_kube-system_configmaps_storage-request" ] && echo yes)"

echo "PATCH.*storage-public-key" > "$SCRATCH/api-refuses"
ok "the new pair cannot be published" "refused wrong-key locked" "$(ask alice load "$B")"
rm "$SCRATCH/api-refuses"; turn
ok "it is, at the next look" "ok opened open" "$(ask alice load "$A2")"
ask alice lock >/dev/null
jq '.data.key = "gone"' "$SCRATCH/api/_api_v1_namespaces_aidc-system_configmaps_storage-public-key" > "$SCRATCH/x"; mv "$SCRATCH/x" "$SCRATCH/api/_api_v1_namespaces_aidc-system_configmaps_storage-public-key"
put alice "$(openssl rand -hex 16)" load ""; turn
ok "a public key someone overwrote is put back" "ok opened open" "$(ask alice load "$A2")"
ask alice lock >/dev/null

echo "== a key aidc holds"
ok "a wrong one is not kept" "refused wrong-key locked" "$(ask alice hold "$B")"
ok "the right one is" "ok held locked" "$(ask alice hold "$A2")"
turn; ok "and opens it by itself" "ok status open" "$(ask alice status)"
ok "it says it holds one" yes "$(state alice held)"
ok "held, it is not locked" "refused held open" "$(ask alice lock)"
rm "$SCRATCH/pool/tank_aidc_u-alice/loaded" "$SCRATCH/pool/tank_aidc_u-bob/loaded" "$SCRATCH"/keys/*   # the server restarted
new_pair >> "$LOG" 2>&1; turn
ok "after a restart, open" "ok status open" "$(ask alice status)"
ok "bob's waits for him" "ok status locked" "$(ask bob status)"
A3=$(openssl rand -hex 32)
rm "$SCRATCH"/keys/seen.* "$SCRATCH"/keys/held.*; echo "GET.*storage-key" > "$SCRATCH/api-refuses"   # a new pod, and the cluster does not answer
ok "not known whether one is held: no new key" "refused cluster-failed open" "$(ask alice rekey "$A2" "$A3")"
ok "...and no lock" "refused cluster-failed open" "$(ask alice lock)"
rm "$SCRATCH/api-refuses"
ok "a new key replaces the held one" "ok rekeyed open" "$(ask alice rekey "$A2" "$A3")"
rm "$SCRATCH/pool/tank_aidc_u-alice/loaded" "$SCRATCH"/keys/*; new_pair >> "$LOG" 2>&1; turn
ok "which opens it after the next restart" "ok status open" "$(ask alice status)"
echo "DELETE.*storage-key" > "$SCRATCH/api-refuses"
ok "one that cannot be removed is still held" "refused cluster-failed open yes" "$(ask alice unhold) $(state alice held)"
rm "$SCRATCH/api-refuses"
ok "no longer held" "ok not-held open" "$(ask alice unhold)"
ok "it can be locked" "ok locked locked" "$(ask alice lock)"
turn; ok "and stays so" "ok status locked" "$(ask alice status)"
echo "DELETE.*storage-request" > "$SCRATCH/api-refuses"
id=$(openssl rand -hex 16); put alice "$id" status ""; turn; rm "$SCRATCH/api-refuses"
ok "a request that cannot be taken is not served" no "$([ "$(state alice id)" = "$id" ] && echo yes || echo no)"
turn
: > "$SCRATCH/zfs-broken"; ok "zfs that fails is not a missing dataset" "refused zfs-failed unknown" "$(ask alice create "$A")"; rm "$SCRATCH/zfs-broken"

echo "== no key left to read"
all="$A $B $A2 $A3"; found=0
for k in $all; do grep -qF "$k" "$SCRATCH/argv" "$LOG" && found=1; grep -rqF "$k" "$SCRATCH/api" "$SCRATCH/keys" && found=1; done
ok "in no argument, log, object or file" 0 "$found"
ok "nor the pod's own token" 0 "$(grep -c token-of-the-pod "$SCRATCH/argv")"
ok "the private key is the pod's alone" 600 "$(stat -c %a "$SCRATCH/keys/pair.pem" 2>/dev/null || stat -f %Lp "$SCRATCH/keys/pair.pem")"

echo "zfs keys: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" = 0 ]
