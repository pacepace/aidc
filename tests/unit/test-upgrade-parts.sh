#!/usr/bin/env bash
# Unit tests for `aidc upgrade git|mcp|broker|sync` (scripts/part-upgrade.sh, */parts.sh), `aidc
# upgrade --all`, the versions in `aidc status`, and `aidc git start|stop`: the part that runs is rolled by its own start code, one that is off is
# never turned on, one that cannot be asked is not called off, and a session that has the name is
# not mistaken for the part.
#
# docker and kubectl are PATH stubs. The parts' start scripts are replaced in a copy of scripts/
# by ones that log how they were called: what they do is tested where they are.
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$REAL_ROOT/tests/scratch/upgrade-parts-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/root"
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$2', got '$3')"; fi; }
assert_has() { case "$3" in *"$2"*) pass "$1" ;; *) fail "$1 (no '$2' in: $3)" ;; esac; }

# docker: D_RUN="name=image=id ..." is what runs, for the versions (an image's own id is "id");
# D_TAINT="names" sessions are tainted; D_UP="names" run, D_OFF="names" exist stopped, D_DOWN=1 the daemon does not answer.
cat > "$SCRATCH/bin/docker" <<'STUB_PARTS_DOCKER'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$LOG"
[ "${D_DOWN:-}" != 1 ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
n="${*: -1}"
case "$*" in
    "ps --filter name=^/?aidc- "*) for c in ${D_RUN:-}; do echo "${c%%=*}"; done; exit 0 ;;
    "inspect -f {{.Name}}|"*) for c in ${D_RUN:-}; do i="${c#*=}"; echo "/${c%%=*}|${i%=*}|${i##*=}"; done; exit 0 ;;
    "image inspect "*) for m in ${D_MISSING:-}; do case "$n" in "aidc/$m:"*) exit 1 ;; esac; done; echo id; exit 0 ;;
    "exec aidc-"*"-policy test -f /var/state/tainted")
        for t in ${D_TAINT:-}; do case "$*" in *"aidc-$t-policy"*) exit 0 ;; esac; done
        for t in ${D_TAINT_UNKNOWN:-}; do case "$*" in *"aidc-$t-policy"*) echo "No such container" >&2 ;; esac; done; exit 1 ;;
    "inspect -f {{.State.Running}} "*)
        case " ${D_UP:-} " in *" $n "*) echo true; exit 0 ;; esac
        case " ${D_OFF:-} " in *" $n "*) echo false; exit 0 ;; esac
        echo "Error: No such object: $n" >&2; exit 1 ;;
    "ps -a --filter name=^aidc-"*"-dev$ -q") for s in ${D_SESSIONS:-}; do case "$*" in *"name=^aidc-$s-dev"*) echo id ;; esac; done; exit 0 ;;
    "stop "*) case " ${D_UP:-} " in *" $n "*) exit 0 ;; esac; echo "Error: No such container: $n" >&2; exit 1 ;;
esac
exit 0
STUB_PARTS_DOCKER
# kubectl: K_UP="deployments" run, K_DOWN=1 the cluster does not answer, K_SESSIONS="names".
cat > "$SCRATCH/bin/kubectl" <<'STUB_PARTS_KUBECTL'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$LOG"
[ "${K_DOWN:-}" != 1 ] || { echo "Unable to connect to the server: timeout" >&2; exit 1; }
case "$*" in
    *"aidc/session="*) for s in ${K_SESSIONS:-}; do case "$*" in *"aidc/session=$s,"*) echo "statefulset.apps/$s-dev" ;; esac; done ;;
    *"get pvc disk "*) [ -z "${K_USER:-}" ] || echo persistentvolumeclaim/disk ;;   # K_USER=1: another user is there
    *"get deployment,statefulset,pod -o json"*) cat "$K_JSON" 2>/dev/null ;;
    *"get deployment "*) for d in ${K_UP:-}; do case "$*" in *"get deployment $d "*) printf '%s|1|1' "$d" ;; esac; done
        for d in ${K_ZERO:-}; do case "$*" in *"get deployment $d "*) printf '%s|0|' "$d" ;; esac; done ;;
esac
exit 0
STUB_PARTS_KUBECTL
chmod +x "$SCRATCH/bin/"*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"

cp -R "$REAL_ROOT/scripts" "$REAL_ROOT/VERSION" "$REAL_ROOT/.devcontainer" "$SCRATCH/root/"
R="$SCRATCH/root"
for f in docker/git-setup.sh k8s/git-setup.sh cmd-mcp.sh cmd-claude.sh cmd-sync.sh cmd-upgrade.sh k8s/session-upgrade.sh; do
    cat > "$R/scripts/$f" <<STUB_PARTS_START
#!/usr/bin/env bash
echo "RAN $f \$* flag=\${AIDC_BACKEND_FLAG:-} recreate=\${AIDC_MCP_RECREATE:-}" >> "\$LOG"
[ -z "\${FAIL_FOR:-}" ] || [ "\$FAIL_FOR" != "\${1:-}" ] || exit 1
exit "\${START_RC:-0}"
STUB_PARTS_START
done
cat >> "$R/scripts/k8s/lib.sh" <<'STUB_PARTS_LIB'
k8s_image_digest() { case "$1" in "aidc/gitctl:"*|"aidc/dev-base:"*) echo "${K_BUILT:-}" ;; esac; }
k8s_images_check() { echo "CHECK $4" >> "$LOG"; return "${IMG_RC:-0}"; }
k8s_session_taint() { case " ${K_TAINT:-} " in *" $2 "*) echo "yes {}" ;; *) echo no ;; esac; }
STUB_PARTS_LIB
export HOME="$SCRATCH/home" LOG="$SCRATCH/log"
unset AIDC_BACKEND_FLAG AIDC_HOST_HOME XDG_STATE_HOME AIDC_ROOT AIDC_SCRIPTS
CFG="$HOME/.config/aidc/config.yaml"
config() { printf 'backend: %s\nkubernetes: {context: lab, user: alice, storage_class: user-disk, session_storage_class: session-disk}\n' "$1" > "$CFG"; }
aidc() { : > "$LOG"; out=$(bash "$R/scripts/aidc" "$@" 2>&1); rc=$?; ran=$(grep '^RAN' "$LOG" || true); }

echo "=== each part that runs is rolled by its own start code ==="
config docker
D_UP=aidc-git-dev aidc upgrade git --yes; assert_eq "Docker: git" "0 RAN docker/git-setup.sh  flag=docker recreate=" "$rc ${ran/flag= /flag=docker }"
D_UP=aidc-mcp aidc upgrade mcp --yes; assert_eq "Docker: mcp, a running one replaced" "0 RAN cmd-mcp.sh start flag=docker recreate=1" "$rc $ran"
D_UP=aidc-claude-broker aidc upgrade broker --yes; assert_eq "Docker: broker" "0 RAN cmd-claude.sh broker start flag=docker recreate=" "$rc $ran"
config kubernetes
K_UP=git aidc upgrade git --yes; assert_eq "cluster: git" 0 "$rc"; assert_has "...by its setup" "RAN k8s/git-setup.sh" "$ran"
K_UP=aidc-mcp aidc upgrade mcp --yes; assert_eq "cluster: mcp" "0 RAN cmd-mcp.sh start flag=kubernetes recreate=1" "$rc $ran"
K_UP=claude-broker aidc upgrade broker --yes; assert_eq "cluster: broker" "0 RAN cmd-claude.sh broker start flag=kubernetes recreate=" "$rc $ran"
K_UP=syncthing aidc upgrade sync --yes; assert_eq "cluster: sync" "0 RAN cmd-sync.sh start flag=kubernetes recreate=" "$rc $ran"
D_UP=aidc-mcp aidc upgrade mcp --yes --backend docker; assert_eq "--backend names the other one" "0 RAN cmd-mcp.sh start flag=docker recreate=1" "$rc $ran"

echo "=== nothing is turned on, and no answer is not 'off' ==="
for b in docker kubernetes; do
    config "$b"
    for p in git mcp broker; do
        aidc upgrade "$p" --yes; assert_eq "$b: $p does not run: refused, not started" "1 " "$rc $ran"
        assert_has "...naming what turns it on" "start --backend $b turns it on" "$out"
    done
done
config docker
D_OFF=aidc-mcp aidc upgrade mcp --yes; assert_eq "one that is stopped stays stopped" "1 " "$rc $ran"
D_DOWN=1 aidc upgrade mcp --yes; assert_eq "docker not answering: not rolled" "1 " "$rc $ran"
aidc upgrade sync --yes; assert_eq "sync on this machine is the user's own" "1 " "$rc $ran"
assert_has "...said" "your own program" "$out"
config kubernetes
K_DOWN=1 aidc upgrade mcp --yes; assert_eq "the cluster not answering: not rolled" "1 " "$rc $ran"
assert_has "...and not called off" "cannot tell whether your MCP server runs" "$out"

echo "=== asked first, and a failure is one ==="
config docker
: > "$LOG"; out=$(echo n | D_UP=aidc-mcp bash "$R/scripts/aidc" upgrade mcp 2>&1); rc=$?
assert_eq "no: nothing done" "0 " "$rc $(grep '^RAN' "$LOG")"
assert_has "...having said what it interrupts" "your orchestrator is disconnected" "$out"
: > "$LOG"; echo y | D_UP=aidc-mcp bash "$R/scripts/aidc" upgrade mcp >/dev/null 2>&1; assert_eq "yes: done" 1 "$(grep -c '^RAN' "$LOG")"
: > "$LOG"; D_UP=aidc-mcp bash "$R/scripts/aidc" upgrade mcp </dev/null >/dev/null 2>&1; assert_eq "nobody to ask: nothing done" 0 "$(grep -c '^RAN' "$LOG")"
D_UP=aidc-mcp START_RC=1 aidc upgrade mcp --yes; assert_eq "its start failing fails the upgrade" 1 "$rc"
assert_has "...said" "was not upgraded" "$out"

echo "=== a session that has a part's name ==="
D_UP=aidc-mcp D_SESSIONS=mcp aidc upgrade mcp --yes; assert_eq "on Docker: the session is meant, the part left" "RAN cmd-upgrade.sh mcp --yes flag= recreate=" "$ran"
assert_has "...said" "is a session of yours" "$out"
D_UP=aidc-git-dev D_SESSIONS=git aidc upgrade git --yes; assert_has "git is always the git container" "RAN docker/git-setup.sh" "$ran"
config kubernetes
K_UP=syncthing K_SESSIONS=sync aidc upgrade sync --yes; assert_eq "in the cluster: the same" "RAN k8s/session-upgrade.sh sync --yes flag= recreate=" "$ran"
aidc upgrade mcp --help; assert_eq "--help asks nobody and does nothing" "0 " "$rc $(cat "$LOG")"
assert_has "...and is the parts' own" "aidc upgrade git|mcp|broker|sync" "$out"
for b in docker kubernetes; do for n in git mcp broker sync; do
    aidc create "$n" --backend "$b"; [ "$rc" != 0 ] && case "$out" in *reserved*|*"your git agent"*) pass "$b: no new session is named $n"; continue ;; esac; fail "$b: a session named $n was not refused ($out)"
done; done

# aidc update keeps the version folder the MCP server runs from; its upgrade removes it.
I="$HOME/.local/share/aidc/aidc-9"; mkdir -p "$I"; printf 'echo "PRUNE $*" >> "$LOG"\n' > "$I/install.sh"
roll() { : > "$LOG"; AIDC_ROOT="$1" AIDC_SCRIPTS="$R/scripts" AIDC_VERSION_TAG=v9 bash -c '. "$AIDC_SCRIPTS/docker/parts.sh"; part_roll mcp' >/dev/null 2>&1; grep -c '^PRUNE --prune$' "$LOG"; }
assert_eq "installed aidc: the MCP server moved, the older folders go" 1 "$(roll "$I")"
assert_eq "...not when it did not move" 0 "$(START_RC=1 roll "$I")"
assert_eq "...a checkout has none to remove" 0 "$(roll "$R")"

echo "=== what runs, and on which version (aidc status) ==="
V=$(cat "$REAL_ROOT/VERSION"); export K_JSON="$SCRATCH/k.json"
versions() { out=$(AIDC_BACKEND_FLAG="$1" AIDC_ROOT="$R" AIDC_SCRIPTS="$R/scripts" AIDC_VERSION_TAG="$V" bash "$R/scripts/versions.sh" 2>&1); }
row() { printf '%s\n' "$out" | awk -v n="$1" '$1 == n { $1 = ""; sub(/^ /, ""); print }'; }
S1="aidc-s1-dev=aidc/dev-base:$V=id aidc-s1-squid=aidc/squid:$V=id aidc-s1-policy=aidc/policy:v1=old"
export D_RUN="aidc-mcp=aidc/mcp:v1=old aidc-git-dev=aidc/gitctl:$V=id aidc-git-squid=aidc/squid:$V=id aidc-claude-broker=aidc/broker:$V=older $S1 aidc-s2-dev=aidc/dev-base:$V=id"
versions docker
assert_eq "an older version is behind" "this machine v1 behind" "$(row mcp)"
assert_eq "this version is not" "this machine $V" "$(row git)"
assert_eq "this version, built again since: behind" "this machine $V, built again since behind" "$(row broker)"
assert_eq "one old sidecar puts a session behind" "this machine v1 behind" "$(row s1)"
assert_eq "a session on this version" "this machine $V" "$(row s2)"
D_RUN="aidc-s3-dev=aidc/dev-base:$V=id aidc-s3-audit=aidc/audit:v1=id" versions docker
assert_eq "an old tag on this version's very image is current, as the session's upgrade has it" "this machine $V" "$(row s3)"
D_RUN="aidc-git-squid=aidc/squid:v1=old" versions docker
assert_eq "the git container's proxy alone is not a git container" "" "$(row git)"
D_RUN="aidc-mcp=other/mcp:v1=x" versions docker; assert_has "what aidc cannot read is unknown" "unknown it runs other/mcp:v1" "$(row mcp)"
versions docker
assert_has "...and what mends it" "3 behind: aidc upgrade <name>, or aidc upgrade --all" "$out"
wl() { # <kind> <name> <app> <session> <image>
    printf '{"kind":"%s","metadata":{"name":"%s","labels":{"app":"%s"%s}},"spec":{"template":{"spec":{"initContainers":[{"image":"docker.io/alpine:3"}],"containers":[{"image":"%s"}]}}}}' \
        "$1" "$2" "$3" "${4:+,\"aidc/session\":\"$4\"}" "$5"; }
printf '{"items":[%s,%s,%s,%s,%s,%s]}' "$(wl Deployment git git git "r:5000/aidc/gitctl:$V")" "$(wl Deployment aidc-mcp aidc-mcp '' r:5000/aidc/mcp:v1)" \
    "$(wl Deployment syncthing syncthing '' docker.io/syncthing/syncthing:1.0)" "$(wl StatefulSet k1-dev dev k1 "r:5000/aidc/dev-base:$V")" \
    "$(wl Deployment k1-proxy proxy k1 r:5000/aidc/squid:v1)" "$(wl StatefulSet k2-dev dev k2 r:5000/aidc/dev-base:v1)" > "$K_JSON"
config kubernetes; versions kubernetes
assert_eq "cluster: behind" "cluster v1 behind" "$(row mcp)"
assert_eq "...current" "cluster $V" "$(row git)"
assert_eq "...Syncthing against aidc's own pin" "cluster 1.0 behind" "$(row sync)"
assert_eq "...a session whose proxy is old" "cluster v1 behind" "$(row k1)"
cp "$K_JSON" "$K_JSON.keep"
pod() { printf '{"kind":"Pod","metadata":{"name":"p","labels":{"app":"%s"%s}},"status":{"containerStatuses":[{"image":"r:5000/aidc/%s:%s","imageID":"r:5000/aidc/x@%s"}]}}' "$1" "${2:+,\"aidc/session\":\"$2\"}" "$3" "$V" "$4"; }
printf '{"items":[%s,%s,%s,%s]}' "$(wl Deployment git git git "r:5000/aidc/gitctl:$V")" "$(pod git git gitctl sha256:a)" \
    "$(wl StatefulSet k3-dev dev k3 "r:5000/aidc/dev-base:$V")" "$(pod dev k3 dev-base sha256:a)" > "$K_JSON"
K_BUILT=sha256:b versions kubernetes
assert_eq "...this version built again since: behind" "cluster $V, built again since behind" "$(row git)"
assert_eq "...a session too" "cluster $V, built again since behind" "$(row k3)"
K_BUILT=sha256:a versions kubernetes; assert_eq "...the build it runs: current" "cluster $V" "$(row k3)"
assert_eq "...(and nothing said of what it cannot see)" "" "$(printf '%s' "$out" | grep 'no record of building')"
K_BUILT="" versions kubernetes; assert_eq "...no record of builds here: by its tag" "cluster $V" "$(row git)"
assert_has "...and says what it cannot see" "no record of building" "$out"
printf '{"items":[%s]}' "$(wl Deployment git git git r:5000/aidc/gitctl:v1 | sed 's/"spec":{/"spec":{"replicas":0,/')" > "$K_JSON"
versions kubernetes; assert_eq "...a part scaled to nothing is off, so not listed" "" "$(row git)"
printf 'no json' > "$K_JSON"; versions kubernetes; assert_has "...an answer it cannot read is unknown" "unknown (its answer could not be read" "$out"
mv "$K_JSON.keep" "$K_JSON"
K_DOWN=1 versions kubernetes; assert_has "a cluster that does not answer is unknown, never current" "unknown (the cluster did not answer" "$out"
D_DOWN=1 versions docker; assert_has "...docker too" "unknown (docker did not answer" "$out"

echo "=== upgrade --all ==="
config kubernetes
aidc upgrade --all --yes
assert_eq "only what is behind, on both, parts first" "cmd-claude.sh broker start|cmd-mcp.sh start|cmd-mcp.sh start|cmd-sync.sh start|cmd-upgrade.sh s1 --yes|k8s/session-upgrade.sh k1 --yes|k8s/session-upgrade.sh k2 --yes|" \
    "$(printf '%s\n' "$ran" | sed 's/^RAN //; s/ flag=.*//' | sort | tr '\n' '|')"
assert_eq "...the sessions after every part" "" "$(printf '%s\n' "$ran" | sed '1,/upgrade.sh/d' | grep -v 'upgrade.sh')"
assert_eq "...exit 0" 0 "$rc"
assert_eq "the cluster's images are asked for once, before anything restarts" "CHECK mcp forwarder squid refresher policy audit dev-base" "$(grep -E '^(CHECK|RAN)' "$LOG" | head -1)"
aidc upgrade --all --yes --backend docker; assert_eq "--backend docker: that one only" "" "$(printf '%s\n' "$ran" | grep k8s)"
D_MISSING=policy aidc upgrade --all --yes --backend docker
assert_eq "Docker: an image a session needs is missing: nothing restarted" "1 " "$rc $ran"
assert_has "...which, and what builds it" "aidc/policy:$V" "$out"; assert_has "...(the command)" "aidc rebuild --backend docker" "$out"
config kubernetes; K_ZERO=git aidc upgrade git --yes; assert_eq "a git container scaled to nothing is off: not turned on" "1 " "$rc $ran"
IMG_RC=1 aidc upgrade --all --yes; assert_eq "images missing: nothing restarted" "1 " "$rc $ran"
: > "$LOG"; out=$(echo n | bash "$R/scripts/aidc" upgrade --all 2>&1); assert_eq "no: nothing restarted" "" "$(grep '^RAN' "$LOG")"
assert_has "...having listed them" "k2                   cluster       v1" "$out"
K_TAINT=k1 D_TAINT_UNKNOWN=s1 aidc upgrade --all --yes
assert_eq "a tainted session, and one that cannot be asked, are left" "k8s/session-upgrade.sh k2 --yes" "$(printf '%s\n' "$ran" | grep 'upgrade.sh' | sed 's/^RAN //; s/ flag=.*//')"
assert_has "...said" "k1 (cluster): tainted" "$out"; assert_eq "...and not knowing is not success" 1 "$rc"
FAIL_FOR=k1 aidc upgrade --all --yes
assert_has "one that fails does not stop the next" "session-upgrade.sh k2" "$ran"
assert_has "...is named" "not upgraded: k1 (cluster)" "$out"; assert_eq "...and fails it" 1 "$rc"
K_DOWN=1 aidc upgrade --all --yes; assert_has "the cluster down: this machine's are done" "cmd-upgrade.sh s1" "$ran"
assert_eq "...and it is not success" 1 "$rc"
D_RUN="" aidc upgrade --all --yes --backend docker; assert_eq "nothing behind: nothing done" "0 " "$rc $ran"
aidc upgrade --all --help; assert_eq "--help does nothing" "0 " "$rc $(cat "$LOG")"
aidc upgrade --all s1; assert_eq "names and --all do not mix" "1 " "$rc $ran"
unset D_RUN

echo "=== another user with no settings on the cluster: refused before it asks ==="
K_USER=1 K_UP=aidc-mcp aidc upgrade mcp --user bob --yes; assert_eq "one part: not rolled" "1 " "$rc $ran"
assert_has "...saying what to make first" "aidc config global edit --user bob" "$out"
: > "$LOG"; out=$(echo y | K_USER=1 bash "$R/scripts/aidc" upgrade --all --backend kubernetes --user bob 2>&1); rc=$?
assert_eq "--all: nothing rolled" "1 " "$rc $(grep '^RAN' "$LOG")"
assert_has "...the same" "aidc config global edit --user bob" "$out"
case "$out" in *"Proceed?"*|*"Onto aidc"*) fail "...before it lists or asks" ;; *) pass "...before it lists or asks" ;; esac

echo "=== aidc git start and stop ==="
for b in docker kubernetes; do
    config "$b"; dir=docker; [ "$b" = docker ] || dir=k8s
    aidc git start; assert_has "$b: start is setup" "RAN $dir/git-setup.sh" "$ran"
    aidc git setup; assert_has "$b: setup still works" "RAN $dir/git-setup.sh" "$ran"
done
config docker
D_UP="aidc-git-dev aidc-git-squid" aidc git stop; assert_eq "Docker: both containers stopped, none removed" "0 aidc-git-dev aidc-git-squid " "$rc $(sed -n 's/^docker stop //p' "$LOG" | tr '\n' ' ')$(grep -E 'docker (rm|volume rm)' "$LOG")"
aidc git stop; assert_eq "...none there: still off" 0 "$rc"
D_DOWN=1 aidc git stop; [ "$rc" != 0 ] && pass "...docker not answering: not called stopped" || fail "docker down, called stopped"
config kubernetes
aidc git stop; assert_eq "cluster: its Deployment goes" 0 "$rc"
assert_has "...with its policies" "delete deployment,networkpolicy -l app=git" "$(cat "$LOG")"
assert_eq "...and no claim or secret" "" "$(grep 'delete' "$LOG" | grep -E 'pvc|persistentvolume|secret')"

echo "=== one name for it in every message ==="
old=$(cd "$REAL_ROOT" && grep -rnE 'aidc git setup' scripts gitctl .devcontainer proxy mcp/src)
assert_eq "no message sends anyone to the older name" "" "$old"

echo
echo "upgrade-parts: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
