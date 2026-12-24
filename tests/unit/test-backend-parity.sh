#!/usr/bin/env bash
# Unit tests for the commands that serve both backends alike (beta 3, "Commands and dispatch at
# parity"): `aidc status` with no name lists both backends as `aidc list` does; the dispatcher
# takes --backend for user, k8s, claude-token, config, update and help instead of refusing it;
# `aidc config <session>` finds a cluster session's snapshot; `aidc sync` refuses --backend
# docker with the reason; `aidc k8s teardown` undoes `aidc k8s setup`, refusing while users
# remain. (aidc rebuild on the cluster: test-k8s-images.sh; the update advice: test-update.sh;
# the git keys: test-k8s-git.sh.)
#
# docker and kubectl are PATH stubs that log their calls; HOME is a scratch dir with the config.
# Needs yq and jq; skips without them.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/backend-parity-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/audit-alpha"

for t in yq jq; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done

assert_eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc (want '$want', got '$got')"; FAIL=$((FAIL + 1))
    fi
}
assert_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: $desc (no '$needle' in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
    esac
}
assert_not_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  FAIL: $desc ('$needle' present in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

# docker stub: one Docker session, alpha (aidc-alpha-dev), with its audit dir at $D_AUDIT.
# D_NONE=1: no daemon. Every call is appended to $D_LOG.
cat > "$SCRATCH/bin/docker" <<'EOF_C02_DOCKER'
#!/bin/sh
printf '%s\n' "$*" >> "$D_LOG"
[ "${D_NONE:-}" = 1 ] && { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
case "$1" in
    info) exit 0 ;;
    ps) case "$*" in
            *"label=aidc.role=dev"*"--format"*) printf 'aidc-alpha-dev\tUp 1 day\n' ;;
            *"label=aidc.role=dev"*"-q"*) echo c0ffee ;;
            *"label=aidc.session=alpha"*) echo c0ffee ;;
            # D_BOTH=1: this machine has a session named demo too (as the cluster does).
            *"name=^aidc-demo-dev\$"*) [ "${D_BOTH:-}" = 1 ] && echo beef ;;
            # D_BOTH=1 also: this machine runs a git agent (aidc-git-dev), as the cluster may.
            *"name=^aidc-git-dev\$"*) [ "${D_BOTH:-}" = 1 ] && echo cafe ;;
        esac ;;
    inspect) case "$*" in
            *"aidc-alpha-audit"*"/var/aidc/audit"*) printf '%s' "$D_AUDIT" ;;
            *"aidc.profile"*) echo python ;;
            *"aidc-alpha-"*) echo '2026-12-01T00:00:00Z' ;;
            *) exit 1 ;;
        esac ;;
    exec) exit 1 ;;
esac
exit 0
EOF_C02_DOCKER
# kubectl stub: one cluster session, demo, in aidc-u-alice. Every call is appended to $K_LOG.
#   K_DOWN=1         the cluster does not answer
#   K_FORBID=1       the cluster answers every call with a Forbidden error
#   K_NO_SNAP=1      demo's audit-seed ConfigMap has no snapshot
#   K_USERS="a b"    user namespaces aidc-u-a, aidc-u-b exist
#   K_NO_SYSTEM=1    no aidc-system namespace and no volume claimed there
#   K_DELETE_FAIL=1  the namespace delete times out
#   K_GIT=1          the user's git agent runs (the session named git)
cat > "$SCRATCH/bin/kubectl" <<'EOF_C02_KUBECTL'
#!/bin/sh
printf '%s\n' "$*" >> "$K_LOG"
[ "${K_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
[ "${K_FORBID:-}" = 1 ] && { echo 'Error from server (Forbidden): not allowed' >&2; exit 1; }
case "$*" in
    *"get deployment,statefulset -l aidc/session=demo,"*) echo "statefulset.apps/demo-dev" ;;
    *"get deployment,statefulset -l aidc/session=git,"*) [ "${K_GIT:-}" = 1 ] && echo "deployment.apps/git" ;;
    *"get deployment,statefulset -l"*) : ;;
    *"get statefulset -l app=dev"*"jsonpath"*) printf 'demo\t1\tmulti\t2026-12-01T01:00:00Z\n' ;;
    *"get deployment -l app=git,aidc/session=git"*) [ "${K_GIT:-}" = 1 ] && printf '1\t2026-11-24T03:00:00Z\n' ;;
    *"get statefulset -l app=dev -o name"*) echo "statefulset.apps/demo-dev" ;;
    *"get configmap demo-audit-seed"*) [ "${K_NO_SNAP:-}" = 1 ] || printf 'profile: multi\ntaint_response: freeze\n' ;;
    *"get namespace -o "*) printf 'default\nkube-system\n'
        [ "${K_NO_SYSTEM:-}" = 1 ] || echo aidc-system
        for u in ${K_USERS:-}; do echo "aidc-u-$u"; done ;;
    *"get pv -o json"*)
        if [ "${K_NO_SYSTEM:-}" = 1 ]; then echo '{"items":[]}'; exit 0; fi
        echo '{"items":[{"metadata":{"name":"pvc-reg"},"spec":{"claimRef":{"namespace":"aidc-system","name":"registry"},"persistentVolumeReclaimPolicy":"Retain"},"status":{"phase":"Bound"}},{"metadata":{"name":"pvc-other"},"spec":{"claimRef":{"namespace":"shop","name":"data"},"persistentVolumeReclaimPolicy":"Retain"},"status":{"phase":"Bound"}}]}' ;;
    *"delete namespace"*) [ "${K_DELETE_FAIL:-}" = 1 ] && { echo 'timed out waiting' >&2; exit 1; } ;;
esac
exit 0
EOF_C02_KUBECTL
chmod +x "$SCRATCH/bin/docker" "$SCRATCH/bin/kubectl"

export HOME="$SCRATCH/home" XDG_STATE_HOME="$SCRATCH/home/.local/state" K_LOG="$SCRATCH/kubectl.log" \
    D_LOG="$SCRATCH/docker.log" D_AUDIT="$SCRATCH/audit-alpha"
unset AIDC_BACKEND_FLAG KUBECONFIG
# docker and kubectl first on PATH are the stubs above, or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
CFG="$HOME/.config/aidc/config.yaml"
cluster_config() { printf 'kubernetes:\n  user: alice\n  storage_class: s\n' > "$CFG"; }
run() { : > "$K_LOG"; : > "$D_LOG"; "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null; echo "exit=$?"; }
printf 'profile: python\n' > "$SCRATCH/audit-alpha/config-snapshot.yaml"

echo "=== aidc list and status with no name: one table for both backends, each row saying where ==="
cluster_config
out=$(run list)
assert_eq "one header" 1 "$(printf '%s\n' "$out" | grep -c '^SESSION ')"
assert_has "...naming the column that says where" "WHERE" "$out"
assert_has "Docker's session: running, on this machine" "$(printf '%-20s %-15s' alpha running)" "$out"
assert_eq "...said where" 1 "$(printf '%s\n' "$out" | grep '^alpha ' | grep -c ' this machine$')"
assert_eq "...in words, not Docker's own status" "" "$(printf '%s\n' "$out" | grep '^alpha ' | grep 'Up ' || true)"
assert_eq "the cluster's session, said where" 1 "$(printf '%s\n' "$out" | grep '^demo  ' | grep -c ' cluster$')"
assert_not_has "no line saying there are none" "No " "$out"
echo "--- what aidc list shows with both ---"; printf '%s\n' "$out"
out=$(D_NONE=1 run list)
assert_not_has "a machine without Docker: no word of Docker" "this machine" "$out"
assert_eq "...the cluster's session in the one table" 1 "$(printf '%s\n' "$out" | grep '^demo  ' | grep -c ' cluster$')"
out=$(K_DOWN=1 run list)
assert_has "a cluster that does not answer: Docker's sessions still shown" "alpha" "$out"
assert_has "...and the cluster said not to answer, never shown as no sessions" "the cluster did not answer" "$out"

out=$(run status)
assert_has "status: the same table" "WHERE" "$out"
assert_has "...one count, saying where" "Total sessions: 2 (1 on this machine, 1 in the cluster)" "$out"
out=$(K_GIT=1 run status)
assert_has "...the git agent shown in the table" "git-agent" "$out"
assert_has "...but not counted, as the cluster's own count does not" "Total sessions: 2 (1 on this machine, 1 in the cluster)" "$out"
assert_has "exits 0" "exit=0" "$out"
out=$(D_NONE=1 run status)
assert_has "a machine without Docker: none on it" "Total sessions: 1 (0 on this machine, 1 in the cluster)" "$out"
out=$(K_DOWN=1 run status)
assert_has "a cluster that does not answer is said, never shown as no sessions" "the cluster did not answer" "$out"
assert_not_has "...never a count" "Total sessions" "$out"
out=$(run status --backend kubernetes)
assert_has "--backend kubernetes: the cluster's alone" "Total sessions: 1 (in the cluster)" "$out"
assert_not_has "...not Docker's" "alpha" "$out"
out=$(run status --backend docker)
assert_has "--backend docker: Docker's alone" "Total sessions: 1 (on this machine)" "$out"
assert_not_has "...not the cluster's" "in the cluster" "$out"
assert_eq "...and the cluster is not asked" "" "$(cat "$K_LOG")"
rm -f "$CFG"
out=$(run status)
assert_has "no cluster configured: Docker's, as before" "Total sessions: 1 (on this machine)" "$out"
assert_eq "...and kubectl is never run" "" "$(cat "$K_LOG")"
out=$(run status demo --backend kubernetes)
assert_has "a named session on the cluster still gets its report (no cluster configured: said)" "no kubernetes block" "$out"

echo "=== --backend on user, k8s, claude-token, config, update, help ==="
cluster_config
out=$(run user --backend kubernetes)
assert_has "aidc user --backend kubernetes: its usage, not a refusal" "aidc user <use|add|creds|allow-network|move|remove>" "$out"
assert_not_has "...never 'not available on the kubernetes backend'" "not available" "$out"
out=$(run user nonesuch alice --backend k8s)
assert_has "--backend k8s reaches aidc user too" "unknown user subcommand: nonesuch" "$out"
out=$(run user add alice --backend docker)
assert_has "aidc user --backend docker: refused, saying why" "Docker has no users: drop --backend docker" "$out"
assert_has "...exit 2" "exit=2" "$out"
assert_eq "...and nothing reaches the cluster" "" "$(cat "$K_LOG")"
out=$(run k8s --backend kubernetes)
assert_has "aidc k8s --backend kubernetes: its usage" "aidc k8s <subcommand>" "$out"
out=$(run k8s check --backend docker)
assert_has "aidc k8s --backend docker: refused, saying why" "it has nothing to do on Docker: drop --backend docker" "$out"
out=$(run claude-token show --backend kubernetes)
assert_has "aidc claude-token --backend kubernetes: the one token both backends' sessions get" "no token stored" "$out"
out=$(run claude-token show --backend docker)
assert_has "...--backend docker alike" "no token stored" "$out"
out=$(run config --backend kubernetes)
assert_has "aidc config --backend kubernetes with no session: the merged config" "blocklist_additions:" "$out"
assert_has "...exits 0" "exit=0" "$out"
out=$(run update --help --backend kubernetes)
assert_has "aidc update --backend kubernetes: accepted (the CLI is one for both)" "aidc update [--check]" "$out"
out=$(run help --backend kubernetes)
assert_has "aidc help --backend kubernetes: the help" "Subcommands:" "$out"
out=$(run claude-token show --backend podman)
assert_has "a backend aidc does not know is refused, for any command" "unknown backend: podman; the backends are docker and kubernetes" "$out"
assert_has "...exit 2" "exit=2" "$out"

echo "=== aidc config <session>: wherever the session lives ==="
out=$(run config demo)
assert_has "a cluster session's snapshot, from its audit seed" "taint_response: freeze" "$out"
assert_has "...read from demo's audit-seed ConfigMap in the user's namespace" \
    "-n aidc-u-alice get configmap demo-audit-seed" "$(cat "$K_LOG")"
assert_has "...exits 0" "exit=0" "$out"
out=$(run config demo --backend kubernetes)
assert_has "--backend kubernetes: the same" "taint_response: freeze" "$out"
out=$(K_NO_SNAP=1 run config demo)
assert_has "a seed with no snapshot is said, not printed empty" "could not locate config-snapshot.yaml for session demo" "$out"
assert_has "...exit 1" "exit=1" "$out"
out=$(run config alpha)
assert_has "a Docker session (the cluster has none of that name): its snapshot from its audit dir" "profile: python" "$out"
out=$(run config alpha --backend kubernetes)
assert_has "--backend kubernetes for a session the cluster lacks: no such session there" "no session 'alpha' in aidc-u-alice" "$out"
out=$(run config demo --backend docker)
assert_has "--backend docker: Docker's lookup alone" "no such session: demo" "$out"
assert_eq "...the cluster not asked" "" "$(cat "$K_LOG")"
out=$(K_DOWN=1 run config alpha)
assert_has "a cluster that does not answer: said, then Docker tried" "the configured cluster did not answer; trying Docker for 'alpha'" "$out"
assert_has "...and Docker's snapshot shown" "profile: python" "$out"
out=$(K_FORBID=1 run config alpha)
assert_has "a cluster that answers with an error: said, with the error, then Docker tried" \
    "the configured cluster answered with an error, not whether 'alpha' is there (Error from server (Forbidden): not allowed); trying Docker" "$out"
assert_has "...and Docker's snapshot shown" "profile: python" "$out"
out=$(K_FORBID=1 run status alpha 2>&1)
assert_has "the dispatcher says the same, from the same rule (lib/git-common.sh, aidc_session_backend)" \
    "the configured cluster answered with an error, not whether 'alpha' is there (Error from server (Forbidden): not allowed); trying Docker" "$out"
out=$(D_BOTH=1 run status demo)
assert_has "a name that is a session on this machine and in the cluster is never picked for you" \
    "'demo' is a session both on this machine and in the cluster: say which with --backend docker (this machine) or --backend kubernetes (the cluster)" "$out"
assert_has "...and nothing is run" "exit=2" "$out"
out=$(D_BOTH=1 run config demo)
assert_has "...aidc config says the same" "'demo' is a session both on this machine and in the cluster" "$out"
out=$(D_BOTH=1 run status demo --backend kubernetes)
assert_not_has "...--backend says which" "both on this machine and in the cluster" "$out"
out=$(run status demo)
assert_not_has "a name only in the cluster: no question" "both on this machine" "$out"
out=$(D_BOTH=1 K_GIT=1 run status git)
assert_not_has "the git agent on both backends: no question, the cluster's as before" "both on this machine" "$out"
assert_has "...the cluster's git agent" "your git agent: the git container, kubernetes" "$out"
out=$(run config alpha --backend bogus)
assert_has "an unknown --backend is refused" "unknown backend: bogus" "$out"
out=$(run config git --backend kubernetes)
assert_has "the git agent has no snapshot, and is named" "is your git agent" "$out"

echo "=== aidc sync: the cluster's pod, never Docker ==="
for verb in start stop status logs push-settings; do
    out=$(run sync "$verb" --backend docker)
    assert_has "aidc sync ${verb} --backend docker: refused with the reason" \
        "a Docker session already uses this machine's own Claude history (share_memory bind-mounts it), so Docker needs no sync" "$out"
    assert_has "...exit 2" "exit=2" "$out"
done
assert_eq "...nothing reached the cluster" "" "$(cat "$K_LOG")"

echo "=== aidc k8s teardown: undo aidc k8s setup ==="
out=$(run k8s teardown)
assert_has "without --yes: lists what it would remove" "namespace aidc-system and everything in it" "$out"
assert_has "...and the registry's volume" "pvc-reg (claim registry, Retain, Bound)" "$out"
assert_not_has "...no other namespace's volume" "pvc-other" "$out"
assert_has "...and refuses" "pass --yes to remove them" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_not_has "...removing nothing" "delete" "$(cat "$K_LOG")"
assert_not_has "...changing nothing" "patch" "$(cat "$K_LOG")"
out=$(run k8s teardown --dry-run --yes)
assert_has "--dry-run: says what it would remove" "would remove (dry run: nothing removed)" "$out"
assert_has "...exit 0" "exit=0" "$out"
assert_not_has "...removing nothing, even with --yes" "delete" "$(cat "$K_LOG")"
assert_not_has "...changing nothing" "patch" "$(cat "$K_LOG")"
out=$(K_USERS="bob carol" run k8s teardown --yes)
assert_has "users remain: refused" "users remain in this cluster; nothing removed" "$out"
assert_has "...each named, with the command" "aidc-u-bob: aidc user remove bob" "$out"
assert_has "..." "aidc-u-carol: aidc user remove carol" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_not_has "...removing nothing" "delete" "$(cat "$K_LOG")"
out=$(K_USERS="bob" run k8s teardown --dry-run)
assert_has "--dry-run refuses too while users remain" "users remain in this cluster" "$out"
out=$(run k8s teardown --yes)
log=$(cat "$K_LOG")
assert_has "--yes: the registry's volume is set to Delete first (a retaining class would keep the images)" \
    "patch pv pvc-reg --type=merge -p {\"spec\":{\"persistentVolumeReclaimPolicy\":\"Delete\"}}" "$log"
assert_not_has "...no other volume touched" "pvc-other" "$log"
assert_has "...then the system namespace is deleted" "delete namespace aidc-system --wait=true" "$log"
assert_eq "...after the volume" "yes" \
    "$([ "$(grep -n 'patch pv' "$K_LOG" | cut -d: -f1)" -lt "$(grep -n 'delete namespace' "$K_LOG" | cut -d: -f1)" ] && echo yes || echo no)"
assert_has "...and waits for the volume to go" "wait --for=delete pv/pvc-reg" "$log"
assert_eq "...deleting nothing else (setup makes nothing outside its namespace)" "1" "$(grep -cE '(^| )delete ' "$K_LOG")"
assert_has "...says it is done" "aidc k8s setup is undone" "$out"
assert_has "...exit 0" "exit=0" "$out"
out=$(K_NO_SYSTEM=1 run k8s teardown --yes)
assert_has "nothing of setup in the cluster: says so" "nothing of aidc k8s setup is in the cluster" "$out"
assert_has "...exit 0" "exit=0" "$out"
assert_not_has "...deleting nothing" "delete" "$(cat "$K_LOG")"
out=$(K_DELETE_FAIL=1 run k8s teardown --yes)
assert_has "a namespace that does not go: said, with what to run" "run aidc k8s teardown --yes again" "$out"
assert_has "...exit 1" "exit=1" "$out"
out=$(K_DOWN=1 run k8s teardown --yes)
assert_has "a cluster that does not answer: nothing removed" "the cluster did not answer; nothing removed" "$out"
out=$(run k8s teardown --force)
assert_has "an unknown argument is refused" "unknown argument: --force" "$out"
out=$(run k8s --help)
assert_has "aidc k8s lists teardown" "teardown --yes [--dry-run]" "$out"
out=$(run k8s teardown --backend docker)
assert_has "aidc k8s teardown --backend docker: refused" "drop --backend docker" "$out"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
