#!/usr/bin/env bash
# aidc user move (scripts/k8s/user-move.sh; SEC-12) on a stand-in cluster (lib/fake-cluster.py) whose
# volumes are folders, with the real copy (storage/copy-claims.sh): the whole of it, then stopped
# dead before each change it makes, and with each change refused, and run again. Whatever happens in
# between, no file is lost and everything ends on the user's encrypted storage.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-user-move-$$"
PASS=0 FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
for t in jq yq python3 setsid; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"
printf '#!/bin/sh\nexec python3 %s "$@"\n' "$SCRIPT_DIR/lib/fake-cluster.py" > "$SCRATCH/bin/kubectl"; chmod +x "$SCRATCH/bin/kubectl"
printf 'kubernetes:\n  user: root-admin\n  storage_class: shared\n' > "$SCRATCH/home/.config/aidc/config.yaml"
export HOME="$SCRATCH/home" PATH="$SCRATCH/bin:$PATH" COPY="$AIDC_ROOT/storage/copy-claims.sh" AIDC_K8S_MOVE_POLL=0
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
ok() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }
has() { case "$3" in *"$2"*) echo "  PASS: $1"; PASS=$((PASS + 1)) ;; *) echo "  FAIL: $1 (no '$2' in: $(printf '%s' "$3" | tail -5))"; FAIL=$((FAIL + 1)) ;; esac; }

# cluster <folder>: a user with a disk (kept), a session's home (goes with it) and a claim never
# used, a session and a git container running, and an idle service.
cluster() {
    mkdir -p "$1/vol/v-disk/proj/.git" "$1/vol/v-home/sub"
    printf 'work\n' > "$1/vol/v-disk/proj/a file"; ln -s 'a file' "$1/vol/v-disk/proj/link"; ln "$1/vol/v-disk/proj/a file" "$1/vol/v-disk/proj/hard"
    printf 'x' > "$1/vol/v-disk/proj/new"$'\n'"line"; chmod 600 "$1/vol/v-disk/proj/hard"; touch -d '2024-01-02 03:04:05.123456789' "$1/vol/v-disk/proj"
    head -c 300000 /dev/urandom > "$1/vol/v-home/sub/data"; : > "$1/vol/v-home/empty"
    jq -n --arg now "$(date +%s)" '
        def claim($n; $c; $v; $l): {($n): {metadata: {name: $n, labels: $l, annotations: {"pv.kubernetes.io/bind-completed": "yes", keep: "me"}},
            spec: ({storageClassName: $c, accessModes: ["ReadWriteOnce"], resources: {requests: {storage: "1Gi"}}} + (if $v then {volumeName: $v} else {} end)),
            status: {phase: (if $v then "Bound" else "Pending" end)}}};
        def vol($n; $c; $p; $f): {($n): {metadata: {name: $n}, spec: {persistentVolumeReclaimPolicy: $p, storageClassName: $c, capacity: {storage: "1Gi"},
            claimRef: {namespace: "aidc-u-alice", name: $f, uid: "u0"}}, status: {phase: "Bound"}}};
        def class($n; $p): {($n): {metadata: {name: $n}, reclaimPolicy: $p}};
        def work($n; $r; $app; $c): {($n): {metadata: {name: $n, labels: {app: $app}}, spec: {replicas: $r, template: {spec: {containers: [{name: $c, image: "reg/x:1"}],
            volumes: [{name: "tmp", emptyDir: {}}]}}}}};
        {pvc: (claim("disk"; "shared"; "v-disk"; {who: "alice"}) + claim("proj-home"; "scratchy"; "v-home"; {}) + claim("never"; "shared"; null; {})),
         pv: (vol("v-disk"; "shared"; "Retain"; "disk") + vol("v-home"; "scratchy"; "Delete"; "proj-home")),
         storageclass: (class("shared"; "Retain") + class("scratchy"; "Delete") + class("aidc-u-alice"; "Retain") + class("aidc-u-alice-session"; "Delete")),
         namespace: {"aidc-u-alice": {metadata: {name: "aidc-u-alice", labels: {"aidc/encrypted": "moving"}}}},
         configmap: {"storage-state": {metadata: {name: "storage-state"}, data: {key: "open", at: $now}}},
         runtimeclass: {"sysbox-runc": {metadata: {name: "sysbox-runc"}, scheduling: {nodeSelector: {"kubernetes.io/hostname": "n1"}}}},
         statefulset: work("proj-dev"; 1; "dev"; "dev"), deployment: (work("git"; 1; "git"; "git") + work("idle"; 0; "sync"; "sync")),
         pod: {"proj-dev-0": {of: "proj-dev", metadata: {name: "proj-dev-0"}, status: {phase: "Running"}}}}' > "$1/cluster.json"
}
move() { T="$1" setsid -w "$AIDC_ROOT/scripts/aidc" user move alice "${@:2}" </dev/null 2>&1; }
at() { jq -r "$2" "$1/cluster.json"; }
files() { (cd "$1" && find . -printf '%p %y %m %T@ %l\n' | sort; find . -type f -print0 | sort -z | xargs -0 sha256sum) | sha256sum; }
# good <folder>: "good", or what is wrong once the move is done.
good() {
    local d="$1" c v
    for c in disk proj-home; do
        v=$(at "$d" ".pvc[\"$c\"].spec.volumeName")
        [ "$(at "$d" ".pvc[\"$c\"].status.phase")" = Bound ] || { echo "$c is not bound"; return; }
        case "$v" in pvc-new-*) ;; *) echo "$c is on $v"; return ;; esac
        [ "$(files "$d/vol/$v")" = "$(files "$d/vol/$([ "$c" = disk ] && echo v-disk || echo v-home)")" ] || { echo "$c differs from the old one"; return; }
    done
    at "$d" '[
        (if [.pvc[].metadata.name] == ["disk", "proj-home", "never"] or ([.pvc[].metadata.name] | sort) == ["disk", "never", "proj-home"] then empty else "claims: \([.pvc[].metadata.name])" end),
        (if .pvc.disk.spec.storageClassName == "aidc-u-alice" and .pvc["proj-home"].spec.storageClassName == "aidc-u-alice-session" and .pvc.never.spec.storageClassName == "aidc-u-alice" then empty else "classes" end),
        (if .pvc.disk.metadata.labels.who == "alice" and .pvc.disk.metadata.annotations == {keep: "me"} then empty else "the claim lost its labels" end),
        (if (.pv as $p | .pvc.disk.spec.volumeName as $v | $p[$v].spec.persistentVolumeReclaimPolicy) == "Retain" then empty else "disk is not kept" end),
        (if (.pv as $p | .pvc["proj-home"].spec.volumeName as $v | $p[$v].spec.persistentVolumeReclaimPolicy) == "Delete" then empty else "home does not go with its session" end),
        (if [.pv[] | .metadata.labels["aidc/moving-to"]? // empty] == [] then empty else "a mark is left" end),
        (if ([.pv[] | select(.metadata.labels["aidc/moved-from"]? == "aidc-u-alice") | .metadata.name] | sort) == ["v-disk", "v-home"] then empty else "old volumes" end),
        (if (.pv | length) == 4 then empty else "volumes: \(.pv | keys)" end),
        (if [.statefulset["proj-dev"].spec.replicas, .deployment.git.spec.replicas, .deployment.idle.spec.replicas] == [1, 1, 0] then empty else "not as many run" end),
        (if ([.statefulset["proj-dev"], .deployment.git | [.patches[]?.spec.template.spec.volumes[]? | select(.name == "scratch")] | length] | min) >= 1 then empty else "temporary files" end),
        (if .namespace["aidc-u-alice"].metadata.labels["aidc/encrypted"] == "true" then empty else "not marked encrypted" end)
      ] | if . == [] then "good" else join(", ") end'
}
export AIDC_ROOT SCRIPT_DIR SCRATCH; export -f cluster move at files good

echo "=== a move ==="
D="$SCRATCH/one"; cluster "$D"
out=$(move "$D")
has "nothing without a yes" "--yes says yes" "$out"
ok "...and nothing touched" "null" "$(at "$D" .changes)"
has "before that, it says a session's own Docker is deleted" "own Docker are DELETED" "$out"
out=$(move "$D" --yes); ok "done" 0 "$?"
has "...with --yes too, before anything stops" "own Docker are DELETED" "$(printf '%s\n' "$out" | sed '/stopping what uses/,$d')"
ok "everything is on encrypted storage, the same, and running" good "$(good "$D")"
has "the old volumes are named" "move alice --delete-old" "$out"
N=$(at "$D" .changes)
out=$(move "$D" --yes); has "again: nothing to do" "already on their encrypted storage" "$out"
ok "...and nothing stopped" "$N" "$(at "$D" .changes)"
move "$D" --delete-old --yes >/dev/null
ok "--delete-old deletes the old ones, only those" "2 disk proj-home" "$(at "$D" '"\(.pv | length) \([.pv[].spec.claimRef.name] | sort | join(" "))"')"
ok "...with their data, and the new ones keep theirs" "2 work" "$(find "$D/vol" -mindepth 1 -maxdepth 1 | grep -c .) $(cat "$D/vol/$(at "$D" .pvc.disk.spec.volumeName)/proj/a file")"

echo "=== a volume too full for its copy, then given more room ==="
D="$SCRATCH/full"; cluster "$D"
# Only the home's new volume is small: what df answers for it, through the real copy.
mkdir -p "$SCRATCH/dfbin"
printf '#!/bin/sh\ncase "$*" in *new/proj-home*) printf "F 1K U A P M\\nx 200 0 200 0%%%% /\\n" ;; *) exec %s "$@" ;; esac\n' "$(command -v df)" > "$SCRATCH/dfbin/df"; chmod +x "$SCRATCH/dfbin/df"
out=$(PATH="$SCRATCH/dfbin:$PATH" move "$D" --yes); ok "it stops" 1 "$?"
has "...naming the volume and what to do" "proj-home is too full to copy" "$out"
ok "...before any is copied" "" "$(printf '%s\n' "$out" | grep '^copied')"
ok "...and what ran is started again" "1 1" "$(at "$D" '"\(.statefulset["proj-dev"].spec.replicas) \(.deployment.git.spec.replicas)"')"
jq '.pvc["proj-home"].spec.resources.requests.storage = "10Gi"' "$D/cluster.json" > "$D/x" && mv "$D/x" "$D/cluster.json"
out=$(move "$D" --yes); rc=$?; ok "with more room it is moved" "0 good" "$rc $(good "$D")"
ok "...onto a new volume asked for in that size" "10Gi" "$(at "$D" '.pvc["proj-home"].spec.resources.requests.storage')"
ok "...which has that room" "10Gi" "$(at "$D" '.pv[.pvc["proj-home"].spec.volumeName].spec.capacity.storage')"

D="$SCRATCH/unbound"; cluster "$D"
jq '.pvc["proj-home"].spec.resources.requests.storage = "10Gi" | .pvc["proj-home-enc"] = {metadata: {name: "proj-home-enc"}, status: {phase: "Pending"},
    spec: {storageClassName: "aidc-u-alice-session", accessModes: ["ReadWriteOnce"], resources: {requests: {storage: "1Gi"}}}}' "$D/cluster.json" > "$D/x" && mv "$D/x" "$D/cluster.json"
out=$(move "$D" --yes); rc=$?
ok "one left that never got a volume is made again, as it cannot grow" "0 good 10Gi" "$rc $(good "$D") $(at "$D" '.pv[.pvc["proj-home"].spec.volumeName].spec.capacity.storage')"

echo "=== refused before anything changes ==="
for w in "locked|.configmap[\"storage-state\"].data.key = \"locked\"|aidc storage unlock" "no key|del(.configmap[\"storage-state\"])|aidc storage setup --cluster" \
        "not an encrypted user|del(.namespace[\"aidc-u-alice\"].metadata.labels)|aidc user add alice --encrypted"; do
    IFS='|' read -r what jqf want <<<"$w"
    D="$SCRATCH/r-${what// /-}"; cluster "$D"; jq "$jqf" "$D/cluster.json" > "$D/x" && mv "$D/x" "$D/cluster.json"
    has "$what" "$want" "$(move "$D" --yes)"; ok "...nothing done" null "$(at "$D" .changes)"
done
D="$SCRATCH/r-admin"; cluster "$D"; : > "$D/no-admin"
has "not an admin" "cluster admin" "$(move "$D" --yes)"
D="$SCRATCH/half"; cluster "$D"; jq '.pv["v-disk"].metadata.labels = {"aidc/moved-from": "aidc-u-alice"}' "$D/cluster.json" > "$D/x" && mv "$D/x" "$D/cluster.json"
has "--delete-old while a claim is still on one" "the move is not finished" "$(move "$D" --delete-old --yes)"
ok "...deletes nothing" null "$(at "$D" .changes)"
D="$SCRATCH/badcopy"; cluster "$D"; : > "$D/copy-fails"; move "$D" --yes >/dev/null
ok "a copy that is not the same: all as it was, and running" "v-disk v-home 1 1" "$(at "$D" '"\(.pvc.disk.spec.volumeName) \(.pvc["proj-home"].spec.volumeName) \(.statefulset["proj-dev"].spec.replicas) \(.deployment.git.spec.replicas)"')"

D="$SCRATCH/ctrl-c"; cluster "$D"; out=$(export TERM_AT_STOP=1; move "$D" --yes)
has "interrupted while things stop: it says so" "everything is as it was and started again" "$out"
ok "...and everything runs" "1 1 v-disk" "$(at "$D" '"\(.statefulset["proj-dev"].spec.replicas) \(.deployment.git.spec.replicas) \(.pvc.disk.spec.volumeName)"')"

echo "=== stopped, or refused, at each of its ${N} changes, and run again ==="
# One case: as a user would, work goes on in between where it can (the disk is still the old one).
one_case() {
    local how="$1" n="$2" d="$SCRATCH/$1-$2" got v
    cluster "$d"
    env "STEP_$how=$n" bash -c 'move "$1" --yes' _ "$d" >/dev/null 2>&1
    v=$(at "$d" '.pvc.disk.spec.volumeName // "gone"')
    if [ "$v" = v-disk ]; then echo later > "$d/vol/v-disk/proj/later"; fi
    got=$(move "$d" --yes) || { echo "$how $n: run again, it fails: $(printf '%s' "$got" | tail -2)"; return; }
    got=$(good "$d"); [ "$got" = good ] || { echo "$how $n: $got"; return; }
    [ "$v" != v-disk ] || [ -e "$d/vol/$(at "$d" .pvc.disk.spec.volumeName)/proj/later" ] || { echo "$how $n: work done in between is lost"; return; }
    echo good; rm -rf "${d:?}"
}
export -f one_case
for how in KILL FAIL; do for n in $(seq "$N"); do echo "$how $n"; done; done | xargs -P "$(( $(nproc) > 16 ? 16 : $(nproc) ))" -L1 bash -c 'one_case "$@"' _ > "$SCRATCH/cases"
ok "every one ends good" "$((N * 2)) good" "$(sort "$SCRATCH/cases" | uniq -c | awk '{$1 = $1} 1' | head -12)"

echo "k8s user move: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" = 0 ]
