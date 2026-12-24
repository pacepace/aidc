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

ok() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }

# shellcheck source=lib/zfs-stubs.sh
. "$SCRIPT_DIR/lib/zfs-stubs.sh"
zfs_stubs "$SCRATCH"
export T="$SCRATCH" PATH="$SCRATCH/bin:$PATH"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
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

echo "== zfs that fails is not a wrong key"
: > "$SCRATCH/load-fails"
ok "said as what it is" "refused zfs-failed locked" "$(ask alice load "$A2")"
ok "...in zfs's words" "cannot open 'tank/aidc/u-alice': pool I/O is currently suspended" "$(state alice text)"
rm "$SCRATCH/load-fails"
if command -v timeout >/dev/null 2>&1; then
    : > "$SCRATCH/load-hangs"
    ok "one that hangs is ended" "refused zfs-failed locked" "$(AIDC_ZFS_TIMEOUT=1 ask alice load "$A2")"
    rm "$SCRATCH/load-hangs"
fi
ok "the key still opens it" "ok opened open" "$(ask alice load "$A2")"
ask alice lock >/dev/null

echo "== what was said is said to hold, and when"
S_A="$SCRATCH/api/_api_v1_namespaces_aidc-u-alice_configmaps_storage-state"
old_at() { jq '.data.at = "1"' "$S_A" > "$SCRATCH/x"; mv "$SCRATCH/x" "$S_A"; }
id=$(state alice id); old_at; turn
ok "not at every look" 1 "$(state alice at)"
echo 1 > "$SCRATCH/keys/beat.aidc-u-alice"; turn
ok "each minute, and the answer to the last request stays" "yes $id locked" "$([ $(($(date +%s) - $(state alice at))) -lt 30 ] && echo yes) $(state alice id) $(state alice key)"
echo 1 > "$SCRATCH/keys/beat.aidc-u-alice"; old_at; : > "$SCRATCH/zfs-broken"; turn; rm "$SCRATCH/zfs-broken"
ok "not while zfs does not answer" 1 "$(state alice at)"
turn; ok "the loop leaves the mark its liveness probe reads" yes "$([ $(($(date +%s) - $(cat "$SCRATCH/keys/alive"))) -lt 30 ] && echo yes)"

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

echo "== what changes without a request is said, and a user who left"
rm -f "$SCRATCH/pool/tank_aidc_u-bob/loaded"; turn
ok "locked by a restart" "locked" "$(state bob key)"
mkdir "$SCRATCH/pool/tank_aidc_u-bob_pvc-1"
ok "a dataset with a volume is not removed" "1 yes" "$(remove bob 2>/dev/null; echo "$? $([ -d "$SCRATCH/pool/tank_aidc_u-bob" ] && echo yes)")"
rmdir "$SCRATCH/pool/tank_aidc_u-bob_pvc-1"
ok "an empty one is" "0 gone" "$(remove bob 2>/dev/null; echo "$? $([ -d "$SCRATCH/pool/tank_aidc_u-bob" ] || echo gone)")"
ok "one that never was is no error" 0 "$(remove carol 2>/dev/null; echo $?)"

echo "== no key left to read"
all="$A $B $A2 $A3"; found=0
for k in $all; do grep -qF "$k" "$SCRATCH/argv" "$LOG" && found=1; grep -rqF "$k" "$SCRATCH/api" "$SCRATCH/keys" && found=1; done
ok "in no argument, log, object or file" 0 "$found"
ok "nor the pod's own token" 0 "$(grep -c token-of-the-pod "$SCRATCH/argv")"
ok "the private key is the pod's alone" 600 "$(stat -c %a "$SCRATCH/keys/pair.pem" 2>/dev/null || stat -f %Lp "$SCRATCH/keys/pair.pem")"

echo "zfs keys: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" = 0 ]
