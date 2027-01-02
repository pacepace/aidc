#!/usr/bin/env bash
# aidc login: what it says of each connection's logins, how each missing one is made, a cluster login
# taken from another of the user's machines over ssh, and that a command which needs one offers it.
# kubectl, docker and ssh are stubs. The ssh stub runs the real `aidc login --give` in the other
# machine's HOME, so both sides are the code that ships.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for t in yq jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
T=$(mktemp -d "${TMPDIR:-/tmp}/aidc-login.XXXXXX")
export TMPDIR="$T"   # what aidc keeps in a temporary folder goes with it
trap 'rm -rf "$T"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/bin" "$T/home/.config/aidc" "$T/other/.config/aidc"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -14 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }

# token <whose> <days ago> <days left> <signature>
cat > "$T/bin/token" <<'STUB_LOGIN_TOKEN'
#!/bin/bash
n=$(date +%s)
printf 'h.%s.%s\n' "$(printf '{"iat":%s,"exp":%s,"sub":"system:serviceaccount:%s"}' $((n - 86400 * $2)) $((n + 86400 * $3)) "$1" | base64 | tr -d '=\n' | tr '/+' '_-')" "$4"
STUB_LOGIN_TOKEN
# kubectl answers by the login in the kubeconfig it is given: one that ended, or with REVOKED in it, is refused.
cat > "$T/bin/kubectl" <<'STUB_LOGIN_KUBECTL'
#!/bin/bash
kc="${KUBECONFIG:-none}" prev=""
for a in "$@"; do [ "$prev" != --kubeconfig ] || kc="$a"; prev="$a"; done
printf '%s: %s\n' "$kc" "$*" >> "$LOG"
[ "${K_DOWN:-}" != 1 ] || { echo "Unable to connect to the server: timeout" >&2; exit 1; }
tok=$(yq -r '.users[0].user.token // ""' "$kc" 2>/dev/null); p=$(printf '%s' "$tok" | cut -s -d. -f2 | tr '_-' '/+'); while [ $((${#p} % 4)) != 0 ]; do p="$p="; done
p=$(printf '%s' "$p" | base64 -d 2>/dev/null)
case "$tok" in ""|*REVOKED*) no=1 ;; *) [ "$(printf '%s' "$p" | jq -r .exp)" -gt "$(date +%s)" ] || no=1 ;; esac
[ -z "${no:-}" ] || { echo "error: You must be logged in to the server (Unauthorized)" >&2; exit 1; }
case "$*" in
    *"auth whoami"*) printf '%s' "$p" | jq -r .sub ;;
    *api-resources*) echo validatingadmissionpolicies.admissionregistration.k8s.io ;;
    *"config current-context"*) yq -r '."current-context"' "$kc" ;;
    *"config view"*) yq -o=json . "$kc" ;;
    *"create token"*) a="$*"; ns=${a##*-n }; sa=${a##*create token }; token "${ns%% *}:${sa%% *}" 0 30 "MADE${K_SIGN:-}" ;;
    *"aidc/session="*) [ -z "${K_SESSION:-}" ] || echo "statefulset.apps/${K_SESSION}-dev" ;;
    *"get pods"*"app=git"*|*"get pod"*"app=git"*) [ -z "${K_GIT:-}" ] || echo git-pod ;;
    *"gitctl status"*) echo "${K_GIT:-}" ;;
esac
exit 0
STUB_LOGIN_KUBECTL
# docker: D_GIT=yes|no, the git container runs and is logged in or not; D_ACCOUNTS, the broker's list.
cat > "$T/bin/docker" <<'STUB_LOGIN_DOCKER'
#!/bin/bash
printf 'docker: %s\n' "$*" >> "$LOG"
case "$*" in
    info*) exit "${D_INFO:-0}" ;;
    *"gitctl status"*) echo "${D_GIT:-}" ;;
    *"claude-broker list --json"*) printf '%s\n' "${D_ACCOUNTS:-}" ;;
    *inspect*aidc-git-dev*) [ -n "${D_GIT:-}" ] && echo true || { echo "Error: No such object" >&2; exit 1; } ;;
    *inspect*aidc-claude-broker*) [ -n "${D_ACCOUNTS:-}" ] && echo true || { echo "Error: No such object" >&2; exit 1; } ;;
esac
exit 0
STUB_LOGIN_DOCKER
# ssh: SSH_SAYS=refused|junk|other, else the real command in the other machine's home.
cat > "$T/bin/ssh" <<'STUB_LOGIN_SSH'
#!/bin/bash
printf 'ssh: %s\n' "$*" >> "$LOG"
case "${SSH_SAYS:-}" in
    refused) echo "mac.example: Permission denied (publickey)." >&2; exit 255 ;;
    junk) printf '%s' "$SSH_TEXT"; exit 0 ;;
esac
cmd="${!#}"
HOME="$OTHER" SHELL=/bin/bash PATH="$OTHER/bin:$PATH" bash -c "${cmd/ -lc / -c }"
STUB_LOGIN_SSH
chmod +x "$T/bin/"*
mkdir -p "$T/other/bin"; printf '#!/bin/bash\nexec bash "%s/scripts/aidc" "$@"\n' "$AIDC_ROOT" > "$T/other/bin/aidc"; chmod +x "$T/other/bin/aidc"
export HOME="$T/home" LOG="$T/log" OTHER="$T/other"
unset KUBECONFIG XDG_STATE_HOME AIDC_CONFIG_FILE 2>/dev/null || true
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$T/bin"
[ "$(command -v ssh)" = "$STUB_TOOLS_DIR/ssh" ] || { echo "FAIL: ssh is not the stub; refusing to run"; exit 1; }

# login <file> <days left> <signature> [<whose>] [<server>]
login() {
    cat > "$1" <<LOGIN_FILE_YAML
apiVersion: v1
kind: Config
current-context: aidc-u-alice
clusters: [{name: k, cluster: {server: "${5:-https://lab.example:6443}", certificate-authority-data: ${CA:-Q0E=}}}]
contexts: [{name: aidc-u-alice, context: {cluster: k, user: u, namespace: aidc-u-alice}}]
users: [{name: u, user: {token: $(token "${4:-aidc-u-alice:aidc-user}" 10 "$2" "$3")}}]
LOGIN_FILE_YAML
}
aidc() { : > "$LOG"; out=$(bash "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null); rc=$?; log=$(cat "$LOG"); }
KC="$HOME/lab.kc" THEIRS="$OTHER/lab.kc"
for h in "$HOME" "$OTHER"; do
    cat > "$h/.config/aidc/config.yaml" <<CONFIG_LOGIN_YAML
sync:
  peers:
    - {name: mac, device_id: X, address: mac.example}
    - {name: bad, device_id: X, address: "-oProxyCommand=touch $T/owned"}
CONFIG_LOGIN_YAML
done
login "$KC" 20 MINE; login "$THEIRS" 20 THEIRS
aidc connection add lab cluster --kubeconfig "$KC" --storage-class s
HOME="$OTHER" aidc connection add lab cluster --kubeconfig "$THEIRS" --storage-class s

echo "=== what is logged in ==="
aidc login --check
eq "all is well" 0 "$rc"; has "the cluster, with its end" "lab                  the cluster              logged in, until " "$out"; has "Docker with nothing to log in to" "needs no login" "$out"
hasnt "a token is never shown" MINE "$out"
D_GIT=no D_ACCOUNTS='{"accounts":[{"name":"work","login_ended":true},{"name":"home"}]}' aidc login --check local
eq "something is missing: exit 1" 1 "$rc"; has "GitHub" "GitHub                   NOT LOGGED IN" "$out"
has "an account that ended" "Claude account work      LOGIN ENDED" "$out"; has "...and one that did not" "Claude account home      logged in" "$out"
hasnt "only the connection named" "lab" "$out"
hasnt "--check does nothing" "login" "$(printf '%s' "$log" | grep -v 'gitctl status\|list --json')"
D_GIT=no aidc login local; eq "a login in a browser needs a person" 1 "$rc"; has "...said" "needs you, in a terminal: aidc login local" "$out"
D_INFO=1 aidc login --check local; has "Docker that does not answer is not 'logged in'" "unknown, does not answer" "$out"
K_DOWN=1 aidc login lab; has "nor is a cluster" "unknown, it does not answer" "$out"; hasnt "...and no login is looked for" "ssh:" "$log"
aidc login nope; has "no such connection" "no connection named nope" "$out"

echo "=== a cluster login from another machine ==="
login "$KC" -1 MINE
aidc list --on lab; has "a command says it ended, and the one thing to run" "Log in again: aidc login lab" "$out"
aidc login lab
eq "logged in" 0 "$rc"; has "it says from where" "with a new login made on mac" "$out"
has "the file has the new one" MADE "$(cat "$KC")"; hasnt "...and not the other machine's own" THEIRS "$(cat "$KC")"
eq "...for its owner alone" "-rw-------" "$(ls -l "$KC" | cut -c1-10)"
has "ssh never asks for a password" "BatchMode=yes" "$log"; hasnt "an address that is a switch is never given to it" "ProxyCommand" "$log"
hasnt "the token is never printed" "MADE" "$out"
aidc list --on lab; eq "...and it works" 0 "$rc"
rm "$KC"; aidc list --on lab; has "a login that is not there is said" "you are not logged in to lab: there is no $KC" "$out"; has "...with the same line" "Log in again: aidc login lab" "$out"
aidc login lab; eq "...and made" 0 "$rc"; has "...where it goes" MADE "$(cat "$KC")"
login "$KC" 20 REVOKED; aidc list --on lab; has "one that was revoked" "lab refused your login" "$out"; aidc login lab; eq "...too" 0 "$rc"

mv "$HOME/.config/aidc/connections" "$T/kept"; DEF="$HOME/.config/aidc/connections/lab/kubeconfig"
aidc connection list; has "a connection another machine shared, with no login here: the list says what to run" "you are not logged in to lab: there is no $DEF: aidc login lab" "$out"
aidc login lab; eq "...and that is all it takes" 0 "$rc"; has "...in the connection's own folder" MADE "$(cat "$DEF")"
aidc list --on lab; eq "...and it works" 0 "$rc"
rm -rf "$HOME/.config/aidc/connections"; mv "$T/kept" "$HOME/.config/aidc/connections"

echo "=== a file with other clusters in it ==="
login "$KC" -1 MINE
yq -i '.contexts += [{"name": "work", "context": {"cluster": "w", "user": "w"}}] | .users += [{"name": "w", "user": {"token": "WORKTOKEN"}}] | .clusters[0].cluster.server = "https://10.0.0.1:6443"' "$KC"
aidc login lab; has "the others stay" WORKTOKEN "$(cat "$KC")"; has "...and the address this machine reaches it by" "10.0.0.1" "$(cat "$KC")"

echo "=== what another machine gives is checked ==="
refused() { login "$KC" -1 MINE; was=$(cat "$KC"); SSH_SAYS=junk SSH_TEXT="$2" aidc login lab; eq "$1: refused" "1 same" "$rc $([ "$(cat "$KC")" = "$was" ] && echo same || echo changed)"; }
login "$T/x" 20 GOOD
refused "a login that runs a program" "$(yq '.users[0].user = {"exec": {"command": "touch", "args": ["'"$T"'/owned"]}}' "$T/x")"
login "$T/x" 20 GOOD aidc-u-bob:aidc-user; refused "someone else's login" "$(cat "$T/x")"
CA=T1RIRVI= login "$T/x" 20 GOOD; refused "another cluster's, by its certificate" "$(cat "$T/x")"
login "$T/x" 20 GOOD; refused "one that trusts any certificate" "$(yq '.clusters[0].cluster."insecure-skip-tls-verify" = true' "$T/x")"
refused "no kubeconfig at all" "hello"
[ ! -e "$T/owned" ] && ok "nothing it names was run" || no "nothing it names was run" ""

echo "=== no machine has one ==="
login "$KC" -1 MINE; login "$THEIRS" -1 THEIRS
aidc login lab; eq "not logged in" 1 "$rc"; has "what the other machine said" "mac: it has no login to lab that works either" "$out"
has "what an admin runs" "ask the admin of the cluster to run: aidc user creds alice" "$out"; has "...and where the file goes" "save the file they give you as $KC" "$out"
SSH_SAYS=refused aidc login lab; has "a machine that does not let you in" "mac: ssh: mac.example: Permission denied" "$out"
login "$T/boss.kc" 20 BOSS kube-system:boss; printf 'admin_kubeconfig: %s\n' "$T/boss.kc" >> "$HOME/.config/aidc/connections/lab/settings.yaml"
aidc login lab; eq "with the admin's login here it is made here" 0 "$rc"; hasnt "...and no machine is asked" "ssh:" "$log"; has "...in your file" MADE "$(cat "$KC")"
aidc user creds alice --on lab >/dev/null; login "$T/boss.kc" -1 BOSS kube-system:boss; aidc user creds alice --on lab
has "the admin's own login that ended is not one aidc login makes" "It is the cluster admin's" "$out"; hasnt "...so it does not say so" "aidc login" "$out"

sed -i.b '/admin_kubeconfig/d' "$HOME/.config/aidc/connections/lab/settings.yaml"
login "$KC" -1 MINE other:thing; aidc login lab; has "a login aidc did not make comes from whoever did" "from whoever gave you that one" "$out"; hasnt "...and no machine is asked" "ssh:" "$log"
login "$KC" -1 MINE aidc-u-alice:aidc-user-ann; login "$THEIRS" 20 THEIRS; aidc login lab
has "a person's own is not replaced by another's" "another person's" "$out"; has "...and its admin makes that one again" "aidc user creds alice --for ann" "$out"

echo "=== a context with a name of its own ==="
login "$KC" -1 MINE; yq -i '.contexts[0].name = "home" | ."current-context" = "home"' "$KC"; yq -i '.context = "home"' "$HOME/.config/aidc/connections/lab/settings.yaml"
aidc login lab; eq "the new login goes under it" "0 home" "$rc $(yq '[.contexts[].name] | join(" ")' "$KC")"
yq -i 'del(.context)' "$HOME/.config/aidc/connections/lab/settings.yaml"; login "$KC" -1 MINE

echo "=== --give ==="
login "$THEIRS" 20 THEIRS
give=$(HOME="$OTHER" bash "$AIDC_ROOT/scripts/aidc" login lab --give 2>/dev/null </dev/null)
eq "it is a kubeconfig with a token and no more" '["token"]' "$(printf '%s' "$give" | jq -c '.users[0].user | keys')"
# A command run with a terminal: what it says, with <answer> typed.
term() { python3 - "$@" <<'PTY_LOGIN_PY'
import os, pty, sys
answer, cmd = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
os.write(fd, answer.encode() + b"\n")
said = b""
while True:
    try:
        part = os.read(fd, 4096)
    except OSError:
        break
    if not part:
        break
    said += part
sys.stdout.write(said.decode(errors="replace").replace("\r", ""))
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) if hasattr(os, "waitstatus_to_exitcode") else 0)
PTY_LOGIN_PY
}
out=$(term "" bash "$AIDC_ROOT/scripts/aidc" login lab --give); has "never to a terminal" "a login is never shown" "$out"; hasnt "...so none is" MADE "$out"

echo "=== a command that needs a login offers it ==="
login "$KC" -1 MINE
out=$(term y bash "$AIDC_ROOT/scripts/aidc" list --on lab); rc=$?
has "it asks" "log in now? [Y/n]" "$out"; has "...logs in" "with a new login made on mac" "$out"; has "...and goes on" "No aidc sessions" "$out"
login "$KC" -1 MINE
out=$(term n bash "$AIDC_ROOT/scripts/aidc" list --on lab); hasnt "no is no" "made on mac" "$out"; hasnt "...and the command stops" "No aidc sessions" "$out"
out=$(K_SESSION=demo term y bash "$AIDC_ROOT/scripts/aidc" status demo); has "looking for a session offers it too" "made on mac" "$out"
eq "...once" 1 "$(printf '%s\n' "$out" | grep -c 'log in now')"
login "$KC" -1 MINE; aidc list --on lab; hasnt "nobody at a terminal is asked nothing" "log in now" "$out"; eq "...and the command fails" 1 "$rc"

echo ""; echo "login: passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
