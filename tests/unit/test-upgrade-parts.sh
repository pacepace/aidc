#!/usr/bin/env bash
# Unit tests for `aidc upgrade git|mcp|broker|sync` (scripts/part-upgrade.sh, */parts.sh) and
# `aidc git start|stop`: the part that runs is rolled by its own start code, one that is off is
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
trap 'rm -rf "$SCRATCH"' EXIT INT TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/root"
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$2', got '$3')"; fi; }
assert_has() { case "$3" in *"$2"*) pass "$1" ;; *) fail "$1 (no '$2' in: $3)" ;; esac; }

# docker: D_UP="names" run, D_OFF="names" exist stopped, D_DOWN=1 the daemon does not answer.
cat > "$SCRATCH/bin/docker" <<'STUB_PARTS_DOCKER'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$LOG"
[ "${D_DOWN:-}" != 1 ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
n="${*: -1}"
case "$*" in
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
    *"get deployment "*) for d in ${K_UP:-}; do case "$*" in *"get deployment $d "*) printf '%s|1' "$d" ;; esac; done ;;
esac
exit 0
STUB_PARTS_KUBECTL
chmod +x "$SCRATCH/bin/"*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"

cp -R "$REAL_ROOT/scripts" "$REAL_ROOT/VERSION" "$REAL_ROOT/.devcontainer" "$SCRATCH/root/"
R="$SCRATCH/root"
for f in docker/git-setup.sh k8s/git-setup.sh cmd-mcp.sh cmd-claude.sh cmd-sync.sh; do
    cat > "$R/scripts/$f" <<STUB_PARTS_START
#!/usr/bin/env bash
echo "RAN $f \$* flag=\${AIDC_BACKEND_FLAG:-} recreate=\${AIDC_MCP_RECREATE:-}" >> "\$LOG"
exit "\${START_RC:-0}"
STUB_PARTS_START
done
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
K_UP=aidc-mcp aidc upgrade mcp --yes; assert_eq "cluster: mcp" "0 RAN cmd-mcp.sh start flag=kubernetes recreate=" "$rc $ran"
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
D_UP=aidc-mcp D_SESSIONS=mcp aidc upgrade mcp --yes; assert_eq "on Docker: the session is meant, the part left" "" "$ran"
assert_has "...said" "is a session of yours" "$out"
D_UP=aidc-git-dev D_SESSIONS=git aidc upgrade git --yes; assert_has "git is always the git container" "RAN docker/git-setup.sh" "$ran"
config kubernetes
K_UP=syncthing K_SESSIONS=sync aidc upgrade sync --yes; assert_eq "in the cluster: the same" "" "$ran"
aidc upgrade mcp --help; assert_eq "--help asks nobody and does nothing" "0 " "$rc $(cat "$LOG")"
assert_has "...and is the parts' own" "aidc upgrade git|mcp|broker|sync" "$out"
for b in docker kubernetes; do for n in git mcp broker sync; do
    aidc create "$n" --backend "$b"; [ "$rc" != 0 ] && case "$out" in *reserved*|*"your git agent"*) pass "$b: no new session is named $n"; continue ;; esac; fail "$b: a session named $n was not refused ($out)"
done; done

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

echo
echo "upgrade-parts: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
