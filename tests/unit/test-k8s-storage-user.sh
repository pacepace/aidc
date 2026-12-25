#!/usr/bin/env bash
# aidc storage setup --cluster, unlock, lock and keys (scripts/k8s/storage.sh; SEC-12) against the
# storage pod's real script (storage/zfs-keys.sh): kubectl is a stub whose objects are the ones the
# pod's curl stub serves, and applying a request has the pod look once. The sealing and the
# passphrase are real.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-storage-user-$$"
PASS=0 FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
for t in jq yq openssl; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
mkdir -p "$SCRATCH/home/.config/aidc" "$SCRATCH/w"
# shellcheck source=lib/zfs-stubs.sh
. "$SCRIPT_DIR/lib/zfs-stubs.sh"
zfs_stubs "$SCRATCH"

# kubectl: configmaps are the pod's objects; workloads are files in w/ (replicas, then the
# annotation a lock leaves).
cat > "$SCRATCH/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$T/argv"
ns=""; case " $* " in *" -n "*) ns=$(sed 's/.* -n \([^ ]*\) .*/\1/' <<<" $* ") ;; esac
[ ! -e "$T/kubectl-refuses" ] || ! grep -q "$(cat "$T/kubectl-refuses")" <<<"$*" || { echo "the cluster says no" >&2; exit 1; }
case "$*" in
    *"config view"*token*) cat "$T/token" 2>/dev/null ;;
    *"get runtimeclass"*) echo '{"scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    *"get storageclass"*) [ -e "$T/no-class" ] && exit 1; echo storageclass/x ;;
    *"get pvc disk"*storageClassName*) cat "$T/diskclass" ;;
    *"get pvc disk"*) cat "$T/diskphase" ;;
    *"get configmap "*) n=$(sed 's/.*get configmap \([^ ]*\).*/\1/' <<<"$*"); f="$T/api/_api_v1_namespaces_${ns}_configmaps_$n"
        case "$*" in *"get configmap storage-state storage-key "*)
            for x in state key; do f="$T/api/_api_v1_namespaces_${ns}_configmaps_storage-$x"; [ ! -e "$f" ] || cat "$f"; done | jq -s '{items: .}'; exit 0 ;; esac
        [ -e "$f" ] || exit 0
        case "$*" in *".data.at"*) jq -j '"\(.data.key) \(.data.at // "")"' "$f" ;; *".data.key"*) jq -j .data.key "$f" ;; *) cat "$f" ;; esac ;;
    *"apply "*) doc=$(cat); echo "$doc" >> "$T/applied"
        n=$(printf '%s' "$doc" | jq -r 'select(.kind == "ConfigMap") | .metadata.name' 2>/dev/null) || n=""
        [ -n "$n" ] || exit 0
        # As the cluster: what an apply does not name of the annotations stays.
        f="$T/api/_api_v1_namespaces_${ns}_configmaps_$n"; ann=null; [ ! -e "$f" ] || ann=$(jq -c .metadata.annotations "$f")
        printf '%s' "$doc" | jq --argjson a "$ann" 'if $a then .metadata.annotations = $a else . end' > "$f.new"; mv "$f.new" "$f"
        [ "$n" != storage-request ] || [ -e "$T/pod-gone" ] || bash -c '. "$1"; round' _ "$T/zfs-keys.sh" >> "$T/podlog" 2>&1 ;;
    *" annotate configmap storage-key "*) a=$(sed 's/.* annotate configmap storage-key \([^ ]*\) .*/\1/' <<<"$*"); f="$T/api/_api_v1_namespaces_${ns}_configmaps_storage-key"
        case "$a" in *=*) jq --arg k "${a%%=*}" --arg v "${a#*=}" '.metadata.annotations[$k] = $v' "$f" ;; *) jq --arg k "${a%-}" 'del(.metadata.annotations[$k])' "$f" ;; esac > "$f.new" && mv "$f.new" "$f" ;;
    *"get deployments,statefulsets"*) for f in "$T"/w/*; do jq -n --arg n "$(basename "$f")" --argjson r "$(sed -n 1p "$f")" --arg s "$(sed -n 2p "$f")" \
            '{kind: "Deployment", metadata: {name: $n, annotations: (if $s == "" then {} else {"aidc/stopped-for-lock": $s} end)}, spec: {replicas: $r}}'; done | jq -s '{items: .}' ;;
    *" patch deployment "*) n=$(sed 's/.* patch deployment \([^ ]*\) .*/\1/' <<<"$*"); p=$(sed 's/.* -p //' <<<"$*")
        jq -r '.spec.replicas, (.metadata.annotations["aidc/stopped-for-lock"] // "")' <<<"$p" > "$T/w/$n" ;;
    *"get statefulset -l app=dev "*) printf 'proj||default|2026-12-24T00:00:00Z\n' ;;
    *"get deployment,statefulset -l aidc/session=proj,"*) echo statefulset.apps/proj-dev ;;
    *"get pod proj-dev-0"*phase*) printf Pending ;;
    *"wait --for=jsonpath"*disk-init*) echo Bound > "$T/diskphase" ;;
esac
exit 0
STUB
# crontab: the user's, a file.
cat > "$SCRATCH/bin/crontab" <<'STUB'
#!/usr/bin/env bash
case "$1" in -l) [ ! -e "$T/crontab-refuses" ] || { echo "you are not allowed to use this program" >&2; exit 1; }; [ -e "$T/crontab" ] || { echo "no crontab for you" >&2; exit 1; }; cat "$T/crontab" ;; -) cat > "$T/crontab.new" && mv "$T/crontab.new" "$T/crontab" ;; esac
STUB
printf '#!/bin/sh\nexit 0\n' > "$SCRATCH/bin/pgrep"
chmod +x "$SCRATCH/bin/kubectl" "$SCRATCH/bin/crontab" "$SCRATCH/bin/pgrep"; cp "$AIDC_ROOT/storage/zfs-keys.sh" "$SCRATCH/zfs-keys.sh"
export T="$SCRATCH" HOME="$SCRATCH/home" PATH="$SCRATCH/bin:$PATH" TMPDIR="$SCRATCH"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
export AIDC_SYSTEM_NAMESPACE=aidc-system AIDC_USER_NAMESPACE_PREFIX=aidc-u- AIDC_ZFS_PARENT=tank/aidc \
    AIDC_KEYS_DIR="$SCRATCH/keys" AIDC_SA_DIR="$SCRATCH/sa" AIDC_STORAGE_POLL=0 AIDC_STORAGE_WAIT=2
unset AIDC_HOST_ROOT XDG_STATE_HOME AIDC_HOST_HOME
echo aidc-u-alice > "$SCRATCH/namespaces"
printf 'kubernetes:\n  user: alice\n  storage_class: shared\n' > "$HOME/.config/aidc/config.yaml"
printf aidc-u-alice > "$SCRATCH/diskclass"; printf Pending > "$SCRATCH/diskphase"
printf '1\n\n' > "$SCRATCH/w/proj-dev"; printf '2\n\n' > "$SCRATCH/w/git"; printf '0\n\n' > "$SCRATCH/w/idle"
bash -c '. "$1"; new_pair' _ "$SCRATCH/zfs-keys.sh" >/dev/null 2>&1

ok() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }
has() { case "$3" in *"$2"*) echo "  PASS: $1"; PASS=$((PASS + 1)) ;; *) echo "  FAIL: $1 (no '$2' in: $(printf '%s' "$3" | tail -4))"; FAIL=$((FAIL + 1)) ;; esac; }
# st <lines typed> <args>: sets OUT and RC
st() { local in="$1"; shift; OUT=$(printf '%b' "$in" | "$AIDC_ROOT/scripts/aidc" storage "$@" 2>&1); RC=$?; }
DS="$SCRATCH/pool/tank_aidc_u-alice"
is() { if [ ! -d "$DS" ]; then echo none; elif [ -e "$DS/loaded" ]; then echo open; else echo locked; fi; }
work() { head -qn1 "$SCRATCH"/w/git "$SCRATCH"/w/idle "$SCRATCH"/w/proj-dev | paste -sd' ' -; }
P='correct horse battery' P2='another good passphrase'

echo "=== setup ==="
st "short\nshort\n" setup --cluster
ok "a short passphrase is refused" "1 none" "$RC $(is)"
st "$P\n$P2\n" setup --cluster
ok "two that differ too" "1 none" "$RC $(is)"
echo "apply --validate=false" > "$SCRATCH/kubectl-refuses"; st "$P\n$P\n" setup --cluster; rm "$SCRATCH/kubectl-refuses"
ok "nothing is made when it cannot be asked for" none "$(is)"
st "$P\n$P\n" setup --cluster
ok "made and open" "0 open" "$RC $(is)"
REC=$(printf '%s\n' "$OUT" | grep -E '^ +([0-9a-f]{8} ){8}$' | tr -d ' ')
ok "the recovery key shown is the storage's" "$(cat "$DS/key")" "$REC"
has "and the disk is made" "your disk is ready" "$OUT"
st "" setup --cluster
ok "run again, it makes nothing" "0 $REC" "$RC $(cat "$DS/key")"

echo "=== lock and unlock ==="
st "" lock
ok "not without a yes" "1 open 2 0 1" "$RC $(is) $(work)"
has "it says a session's own Docker is deleted" "own Docker are DELETED" "$OUT"
st "" lock --yes
has "...with --yes too, before anything stops" "own Docker are DELETED" "$(printf '%s\n' "$OUT" | sed '/stopping what uses/,$d')"
ok "locked, everything stopped" "0 locked 0 0 0" "$RC $(is) $(work)"
st "" lock --yes
has "once is enough" "already locked" "$OUT"
st "wrong passphrase\n" unlock
ok "another passphrase" "1 locked 0 0 0" "$RC $(is) $(work)"
st "$P\n" unlock
ok "opened, and what ran runs again as it did" "0 open 2 0 1" "$RC $(is) $(work)"
: > "$DS/busy"; st "" lock --yes; rm "$DS/busy"
ok "a lock that fails starts everything again" "1 open 2 0 1" "$RC $(is) $(work)"
rm "$DS/loaded"
st "$(printf '%064d' 7)\n" unlock --recovery
ok "another recovery key" "1 locked" "$RC $(is)"
st "$(printf '%s' "$REC" | sed 's/.\{8\}/& /g' | tr a-f A-F)\n" unlock --recovery
ok "the recovery key, as it is written down" "0 open" "$RC $(is)"

echo "=== keys ==="
st "$P\n$P2\n$P2\n" keys passphrase
ok "a new passphrase" 0 "$RC"
rm "$DS/loaded"; st "$P\n" unlock
ok "the old one opens nothing" "1 locked" "$RC $(is)"
st "$P2\n" unlock
ok "the new one does" "0 open" "$RC $(is)"
st "$REC\n$P\n$P\n" keys passphrase --recovery
ok "a forgotten one is replaced with the recovery key" 0 "$RC"
st "$(printf '%064d' 7)\n$P2\n$P2\n" keys passphrase --recovery
ok "not with another key" 1 "$RC"
st "$P\n" keys hold
ok "held" 0 "$RC"
st "" lock --yes
ok "held, it is not locked and nothing stops" "1 open 2 0 1" "$RC $(is) $(work)"
st "" keys; has "it says so" "opens by itself" "$OUT"
st "" keys release; st "" keys; has "released" "it waits for you" "$OUT"
st "$P\n" keys replace
ok "a new key" "0 yes" "$RC $([ "$(cat "$DS/key")" != "$REC" ] && echo yes)"
REC2=$(printf '%s\n' "$OUT" | grep -E '^ +([0-9a-f]{8} ){8}$' | tr -d ' ')
ok "...is the one shown" "$(cat "$DS/key")" "$REC2"
rm "$DS/loaded"; st "$P\n" unlock
ok "...and the passphrase opens it" "0 open" "$RC $(is)"
# Stopped after both copies were kept: the storage has the old key.
k="$SCRATCH/api/_api_v1_namespaces_aidc-u-alice_configmaps_storage-key"; 
NEW=$(openssl rand -hex 32)
next=$(printf '%s' "$NEW" | openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -salt -a -A -pass "pass:$P")
jq --arg n "$next" '.data.next = $n' "$k" > "$SCRATCH/x" && mv "$SCRATCH/x" "$k"
rm "$DS/loaded"; st "$P\n" unlock
ok "a replacement stopped before the storage had it" "0 open" "$RC $(is)"
echo "$NEW" > "$DS/key"; rm "$DS/loaded"; st "$P\n" unlock
ok "...and after" "0 open" "$RC $(is)"
st "$P\n" keys replace
ok "...from there another replacement" "0 yes" "$RC $([ "$(cat "$DS/key")" != "$NEW" ] && echo yes)"
rm "$DS/loaded"; st "$P\n" unlock; ok "...opens" "0 open" "$RC $(is)"

echo "=== a machine that keeps the key ==="
FILE="$HOME/.local/state/aidc/storage-keys/aidc-u-alice"
ST="$SCRATCH/api/_api_v1_namespaces_aidc-u-alice_configmaps_storage-state"
printf '5 4 * * * mine\n' > "$SCRATCH/crontab"
# As cron runs it: sh, with nothing of this shell's.
cron() { tail -n1 "$SCRATCH/crontab" | sed 's/^\* \* \* \* \* //; s|>/dev/null 2>&1.*||' > "$SCRATCH/line"
    env -i HOME="$HOME" T="$T" TMPDIR="$TMPDIR" AIDC_SYSTEM_NAMESPACE="$AIDC_SYSTEM_NAMESPACE" AIDC_USER_NAMESPACE_PREFIX="$AIDC_USER_NAMESPACE_PREFIX" \
        AIDC_ZFS_PARENT="$AIDC_ZFS_PARENT" AIDC_KEYS_DIR="$AIDC_KEYS_DIR" AIDC_SA_DIR="$AIDC_SA_DIR" AIDC_STORAGE_POLL=0 AIDC_STORAGE_WAIT=2 /bin/sh "$SCRATCH/line" >/dev/null 2>&1; }
restart() { rm -f "$DS/loaded"; bash -c '. "$1"; round' _ "$SCRATCH/zfs-keys.sh" >/dev/null 2>&1; }
st "wrong passphrase\n" keys keep
ok "not without the passphrase" "1 no" "$RC $([ -e "$FILE" ] && echo yes || echo no)"
: > "$SCRATCH/crontab-refuses"; st "$P\n" keys keep; rm "$SCRATCH/crontab-refuses"
ok "a crontab that cannot be read is not written over, and no key is kept" "1 no 5 4 * * * mine" "$RC $([ -e "$FILE" ] && echo yes || echo no) $(cat "$SCRATCH/crontab")"
st "$P\n" keys keep; st "$P\n" keys keep
ok "kept, for this user only" "0 $(cat "$DS/key") 600" "$RC $(cat "$FILE") $(stat -c %a "$FILE")"
ok "one line of cron, beside what was there" "2 mine" "$(grep -c . "$SCRATCH/crontab") $(sed -n '1s/.* //p' "$SCRATCH/crontab")"
st "" keys; has "it is seen" "machines that keep it: $(hostname | cut -d. -f1 | tr A-Z a-z)" "$OUT"
restart; ok "after a restart of the server it is locked" locked "$(is)"
cron; ok "...and the machine opens it" open "$(is)"
: > "$SCRATCH/argv"; cron
ok "open, it asks the cluster once and no more" "1" "$(grep -c '^kubectl' "$SCRATCH/argv")"
st "" lock --yes; cron
ok "locked by its user, it stays locked" locked "$(is)"
st "" unlock
ok "unlocked by hand there, nothing is asked" "0 open" "$RC $(is)"
restart; cron; ok "...and it sends again" open "$(is)"
has "a look that went well is not talked about" "opens the storage after a restart
machines" "$(st "" keys; echo "$OUT")"
restart; : > "$SCRATCH/load-fails"; cron; rm "$SCRATCH/load-fails"
ok "zfs that fails is no other key: kept, and the line stays" "locked yes 2" "$(is) $([ -e "$FILE" ] && echo yes || echo no) $(grep -c . "$SCRATCH/crontab")"
st "" keys; has "...and why is said, as cron tells nobody" "its last look failed: " "$OUT"; has "...in zfs's words" "pool I/O is currently suspended" "$OUT"
cron; ok "...and the next look opens it" open "$(is)"
printf 'team\n' > "$HOME/.config/aidc/user"; restart; cron; rm "$HOME/.config/aidc/user"
ok "whoever aidc user use has made the usual one, it is this user's that is opened" open "$(is)"
rm -f "$DS/loaded"; jq '.data.key = "open" | .data.at = "1"' "$ST" > "$SCRATCH/x"; mv "$SCRATCH/x" "$ST"; cron
ok "an open that was said long ago is not believed" open "$(is)"
printf '1\tok\n' > "${FILE}.last"; st "" keys; has "cron that stopped is said" "is cron running here?" "$OUT"
printf 'h.%s.s' "$(printf '{"exp":1798761600}' | base64 | tr -d '=\n' | tr '+/' '-_')" > "$SCRATCH/token"
st "" keys; has "and when this machine's login ends" "its login to the cluster ends 2027-01-01T00:00:00Z" "$OUT"; cron
restart; st "" lock; cron
ok "a lock of what a restart locked is kept too" "0 locked" "$RC $(is)"
st "" unlock
st "$P\n" keys replace; restart; cron
ok "a new key made on this machine is the one it keeps" "0 open" "$RC $(is)"
printf '%064d\n' 7 > "$FILE"; restart; cron
ok "one replaced elsewhere is not sent again" "locked no 1" "$(is) $([ -e "$FILE" ] && echo yes || echo no) $(grep -c . "$SCRATCH/crontab")"
st "" keys; has "...and it says so" "has since been replaced" "$OUT"
st "$P\n" unlock; st "$P\n" keys keep; st "" keys forget
ok "forgotten: no key, no line, the other line stays" "0 no 5 4 * * * mine" "$RC $([ -e "$FILE" ] && echo yes || echo no) $(cat "$SCRATCH/crontab")"
st "" keys; has "...and it is not named" "machines that keep it: none" "$OUT"

echo "=== who has none, and a pod that is gone ==="
: > "$SCRATCH/pod-gone"; st "" unlock; rm "$SCRATCH/pod-gone"
ok "no answer is an error" 1 "$RC"
has "...that says whose it is to mend" "an admin looks at it" "$OUT"
: > "$SCRATCH/no-class"; st "" setup --cluster; rm "$SCRATCH/no-class"
has "a user without it is told who gives it" "aidc user add alice --encrypted" "$OUT"

echo "=== where a user's claims go (k8s_settle_storage) ==="
settle() { AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; k8s_load_settings; k8s_settle_storage aidc-u-alice "$1" || echo refused; echo "$AIDC_K8S_STORAGE_CLASS $AIDC_K8S_SESSION_STORAGE_CLASS"' _ "${1:-}" 2>&1; }
ok "an encrypted user's: their own classes" "aidc-u-alice aidc-u-alice-session" "$(settle)"
rm "$DS/loaded"; bash -c '. "$1"; round' _ "$SCRATCH/zfs-keys.sh" >/dev/null 2>&1
has "locked: refused, with the way out" "aidc storage unlock" "$(settle)"
ok "...but not to one who only looks" "aidc-u-alice aidc-u-alice-session" "$(settle look)"
# What require_encryption goes by: every place on their classes, the node's own disk a note.
places() { AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; . "$AIDC_SCRIPTS/k8s/encryption.sh"; k8s_load_settings
    _k8s_enc_read() { case "$1" in storageclass) echo "{\"metadata\":{\"name\":\"$2\",\"creationTimestamp\":\"2026-01-01T00:00:00Z\",\"annotations\":{\"aidc/encrypted\":\"$(case "$2" in aidc-u-*) echo true ;; *) echo false ;; esac)\"}}}" ;; *) echo "{\"items\":[{\"metadata\":{\"name\":\"n1\"}}]}" ;; esac; }
    "$@"' _ "$@" 2>/dev/null; }
ok "a repo that requires encryption is accepted, locked or not" "" "$(places k8s_enc_refusals aidc-u-alice)"
has "a session's temporary files are one of the places" "a session's temporary files and inner Docker|yes" "$(places k8s_enc_places aidc-u-alice)"
has "what remains on the node is named" "the nodes' own disk|note" "$(places k8s_enc_places aidc-u-alice)"
printf shared > "$SCRATCH/diskclass"
has "with their disk on another class it is not" "your disk (repos, conversations)" "$(places k8s_enc_refusals aidc-u-alice)"
printf aidc-u-alice > "$SCRATCH/diskclass"
aidc() { "$AIDC_ROOT/scripts/aidc" "$@" --backend kubernetes </dev/null 2>&1; echo "rc=$?"; }
has "aidc list says it, beside sessions that do not start" "storage on the cluster is locked" "$(aidc list)"
out=$(aidc restart proj); has "aidc restart does not wait for what cannot start" "nothing changed" "$out"
has "...and says why" "aidc storage unlock" "$out"
has "aidc attach says it" "storage on the cluster is locked" "$(aidc attach proj)"
rm -f "$DS/loaded"; jq '.data.key = "open" | .data.at = "1"' "$ST" > "$SCRATCH/x"; mv "$SCRATCH/x" "$ST"
out=$(aidc restart proj); has "an open that was said long ago is not believed" "cannot tell whether alice's storage is open" "$out"
has "...and nothing is started on it" "nothing changed" "$out"
printf shared > "$SCRATCH/diskclass"
ok "anyone else's: the config's" "shared shared" "$(settle)"

echo "=== nothing left to read ==="
found=0; for k in "$REC" "$REC2" "$NEW" "$(cat "$DS/key")" "$P" "$P2"; do grep -rqF "$k" "$SCRATCH/argv" "$SCRATCH/api" "$SCRATCH/applied" "$SCRATCH/podlog" "$HOME" && found=1; done
ok "no key or passphrase in an argument, an object or a log" 0 "$found"

echo "k8s storage user: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" = 0 ]
