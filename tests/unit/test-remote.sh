#!/usr/bin/env bash
# Another machine as a connection (docs/guide/connections.md): `aidc connection add mac remote --ssh`,
# and that a command typed here runs there as it was typed: its arguments, folder, terminal, exit code
# and messages. ssh is a stub that runs the command in a shell with another HOME (lib/other-machine.sh),
# so both sides are the code that ships. docker and kubectl are stubs on both.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for t in yq jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
T=$(mktemp -d "${TMPDIR:-/tmp}/aidc-remote.XXXXXX"); T=$(cd "$T" && pwd -P)
export TMPDIR="$T"
trap 'rm -rf "$T"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/bin" "$T/home/.config/aidc" "$T/home/src/my repo"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -12 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }

export HOME="$T/home" LOG="$T/log" OTHER="$T/other"
unset KUBECONFIG XDG_STATE_HOME AIDC_CONFIG_FILE AIDC_HERE 2>/dev/null || true
# docker: whose it is by HOME; the sessions of each are the words in $HOME/sessions.
cat > "$T/bin/docker" <<STUB_REMOTE_DOCKER
#!/bin/bash
printf 'docker %s: %s\n' "\${HOME##*/}" "\$*" >> '$LOG'
STUB_REMOTE_DOCKER
cat >> "$T/bin/docker" <<'STUB_REMOTE_DOCKER_BODY'
s=$(cat "$HOME/sessions" 2>/dev/null)
case "$*" in
    "exec -it"*) echo "ATTACHED in ${HOME##*/} tty=${STUB_TTY:-}"; printf '%s\n' "${@: -1}"; exit 3 ;;
    "inspect aidc-"*-dev) for n in $s; do [ "$2" != "aidc-$n-dev" ] || exit 0; done; exit 1 ;;
    *inspect*aidc-git-dev*) echo "Error: No such object" >&2; exit 1 ;;
    "logs "*) echo "LOGS of ${HOME##*/}"; exit 0 ;;
    "ps -a --filter name=^aidc-"*) for n in $s; do case "$*" in *"aidc-$n-dev"*) echo id ;; esac; done ;;
    "ps -a --filter label=aidc.role=dev"*) for n in $s; do printf 'aidc-%s-dev\tUp 2 hours\n' "$n"; done ;;
esac
exit 0
STUB_REMOTE_DOCKER_BODY
chmod +x "$T/bin/docker"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
# shellcheck source=lib/other-machine.sh
. "$SCRIPT_DIR/lib/other-machine.sh"
other_machine "$T/bin" "$OTHER"
stub_tools "$T/bin"
for t in ssh ssh-copy-id ssh-keygen ssh-add; do [ "$(command -v "$t")" = "$T/bin/$t" ] || { echo "FAIL: $t is not the stub; refusing to run"; exit 1; }; done
A="$AIDC_ROOT/scripts/aidc" SHARED="$HOME/.config/aidc/synced"
aidc() { : > "$LOG"; out=$(bash "$A" "$@" 2>&1 </dev/null); rc=$?; log=$(cat "$LOG"); }
says() { if [ -n "$1" ]; then echo "$1" > "$T/bin/ssh.says"; else rm -f "$T/bin/ssh.says"; fi; }

echo "=== running something there: every argument arrives as it was given ==="
# The module alone, with any shell a person may have there.
there() {
    PYTHONPATH="$AIDC_ROOT/scripts/lib" python3 -B - <<'PY_REMOTE_QUOTING'
import json, runthere, subprocess
args = ["a b", "it's", '"two"', "$HOME `id` $(id)", "one\ntwo\n", "", "*", "back\\slash\\n", "!1", "--", "-x", "é~#;&|<>"]
show = ["python3", "-c", "import json,sys; print(json.dumps(sys.argv[1:]))", *args]
done = subprocess.run(runthere.Ssh("mac").argv(show), capture_output=True, text=True)
print("same" if done.stdout and json.loads(done.stdout) == args else done.stdout + done.stderr)
PY_REMOTE_QUOTING
}
for sh in bash sh dash zsh fish tcsh; do
    command -v "$sh" >/dev/null 2>&1 || { echo "  (no $sh here)"; continue; }
    echo "$sh" > "$T/bin/ssh.shell"; eq "whose shell is $sh" same "$(there)"
done
rm -f "$T/bin/ssh.shell"
PYTHONPATH="$AIDC_ROOT/scripts/lib" python3 -B - <<'PY_REMOTE_ADDRESS' && ok "only an address is taken for one" || no "only an address is taken for one" ""
import runthere, sys
good = ["mac", "me@mac.example", "10.0.0.4", "fe80::1", "a_b@h-1"]
bad = ["", "-oProxyCommand=x", "a b", "x@-oP=x", "-x@h", "h;id", "h\n", "@h", "h/", "$(id)", None, 4, "ssh://h", "a@b@c", "x" * 300]
sys.exit([runthere.valid_address(g) for g in good] != [True] * 5 or any(runthere.valid_address(b) for b in bad))
PY_REMOTE_ADDRESS
PYTHONPATH="$AIDC_ROOT/scripts/lib" python3 -B - <<'PY_REMOTE_ASK' && ok "many at once: one that is slow is stopped with what it started, and holds up nobody" || no "many at once" ""
import runthere, sys, time
t = time.monotonic()
a = runthere.ask_all({
    "slow": ["bash", "-c", "echo part; sleep 41 & sleep 41"], "quick": ["echo", "hi"],
    "bad": ["bash", "-c", "echo why >&2; exit 7"], "none": ["/no/such/program"],
    "leaves": ["bash", "-c", "sleep 3 & echo left"],
}, 1)
took = time.monotonic() - t
ok = (took < 2.5 and list(a) == ["slow", "quick", "bad", "none", "leaves"] and a["slow"].late and a["slow"].code is None
      and a["slow"].out == "part\n" and "no answer in time" in a["slow"].err and a["quick"].out == "hi\n" and a["quick"].code == 0
      and (a["bad"].code, a["bad"].err) == (7, "why\n") and a["none"].code is None and a["leaves"].out == "left\n")
ok or print(took, a)
sys.exit(not ok)
PY_REMOTE_ASK
eq "...nothing of it is left" "" "$(pgrep -f '^sleep 41$' || true)"

echo "=== add ==="
aidc connection add mac remote; has "it needs an address" "aidc connection add mac remote --ssh HOST" "$out"
aidc connection add mac remote --ssh "-oProxyCommand=touch $T/owned"; has "an ssh option is not one" "is not an address" "$out"; hasnt "...and ssh is not run" "ssh:" "$log"
aidc connection add mac remote --ssh mac --user x; has "a cluster's switch" "--user is not about a connection of type remote" "$out"
says away; aidc connection add mac remote --ssh mac; eq "one that is off is not added" 1 "$rc"; has "...saying why" "cannot reach mac over ssh (mac): ssh: connect to host mac port 22: No route to host; nothing was added" "$out"
says refused; aidc connection add mac remote --ssh mac; has "one that does not let you in" "does not let this machine in over ssh (mac)" "$out"; [ ! -e "$SHARED/connection-mac.yaml" ] && ok "...is not added either" || no "...is not added either" ""
says ""; aidc connection add mac remote --ssh me@mac.example
eq "added" 0 "$rc"; has "it says how to use it" "use it with --on mac" "$out"
id=$(cat "$OTHER/.config/aidc/machine-id"); eq "the shared entry: which machine, and its address" "mac remote $id me@mac.example" "$(yq '[.name, .type, .machine, .ssh] | join(" ")' "$SHARED/connection-mac.yaml")"
aidc connection add two remote --ssh 10.0.0.9; has "one machine, one name" "that machine is a connection already: mac" "$out"
aidc connection add mac remote --ssh 10.0.0.9; has "another address for it from here" "from this machine it is reached at 10.0.0.9" "$out"
aidc connection list; has "...is used" "ssh: " "$log"; has "...here" "-- 10.0.0.9" "$log"; has "the list: it answers" "$(printf 'mac                  remote             answers')" "$out"
rm "$HOME/.config/aidc/connections/mac/settings.yaml"
says away; aidc connection list; has "...or why it does not" "cannot be asked: cannot reach mac over ssh" "$out"; has "...and the others are there" "local                local" "$out"; says ""
has "a question never asks for a password" "BatchMode=yes" "$log"; has "...and gives up soon" "ConnectTimeout=5" "$log"

echo "=== a command there ==="
echo "demo" > "$HOME/sessions"; echo "work" > "$OTHER/sessions"
aidc list --on mac; eq "list" 0 "$rc"; has "...is that machine's" work "$out"; hasnt "...alone" demo "$out"
aidc logs work --on mac; has "logs" "LOGS of other" "$out"; has "...with no terminal" "ssh: -T" "$log"
aidc logs work; has "a session is found there" "LOGS of other" "$out"
aidc logs demo; has "...and here" "LOGS of home" "$out"
says away; aidc logs demo; has "one that is away is said" "cannot reach mac over ssh" "$out"; has "...and the session is found here" "LOGS of home" "$out"
aidc logs demo --on mac; eq "ssh could not connect: exit 255" 255 "$rc"; says ""
echo "demo work" > "$OTHER/sessions"; aidc logs demo; has "a name on both is refused" "one of --on local --on mac" "$out"; echo work > "$OTHER/sessions"
aidc kill nope --on mac; eq "an exit code comes back" 1 "$rc"; has "...with its message" "nope" "$out"
aidc kill 'a b; touch owned $(touch owned)' --on mac; has "a name with anything in it is only a name" 'invalid session name '"'"'a b; touch owned $(touch owned)'"'" "$out"; [ ! -e "$OTHER/owned" ] && ok "...and nothing in it runs" || no "...and nothing in it runs" ""
aidc upgrade git --on mac; has "what it says to run names it as you do" "aidc git start --on mac turns it on" "$out"; hasnt "...having asked that machine alone" "docker home" "$log"
aidc upgrade --all --on mac --yes; has "upgrade --all is that machine's own" "everything that runs is on aidc" "$out"; hasnt "...too" "docker home" "$log"
aidc status --on mac; hasnt "nothing of this machine is asked" "docker home" "$log"
for c in "user list" "k8s check" "sync status" "connection list"; do aidc $c --on mac; eq "aidc $c is not about a machine" "2 0" "$rc $(grep -c ssh: <<<"$log")"; done
aidc list --on mac --user bob; has "nor is --user" "--user names an aidc user of a cluster" "$out"
aidc connection use mac; eq "it can be the default" 0 "$rc"; aidc mcp status; has "...and commands go there" "docker other" "$log"; aidc connection use local

echo "=== its terminal ==="
out=$(term "" bash "$A" attach work --share); rc=$?
has "attach has one" "ATTACHED in other tty=TERM=" "$out"; has "...and says itself again as you typed it" "aidc attach work" "$out"; eq "...and its exit code" 3 "$rc"
has "attach may ask for a password" "BatchMode=no" "$(tail -n1 <(grep ssh: "$LOG"))"
aidc attach work; has "with none here, none there" "ssh: -T" "$(grep ssh: <<<"$log" | tail -n1)"

echo "=== create: the same folder there ==="
mkdir -p "$OTHER/src/my repo"
cd "$HOME/src/my repo" || exit 1
aidc create new --on mac; has "it says where" "on mac, in ~/src/my repo there" "$out"; has "...and docker there is asked to make it" "docker other: network inspect aidc-new-net" "$log"; hasnt "...and not here" "docker home" "$log"
rmdir "$OTHER/src/my repo"; aidc create new --on mac; eq "a folder that is not there" 1 "$rc"; has "...is refused, naming it" "repo path does not exist: $OTHER/src/my repo" "$out"
aidc create new --on mac --repo /opt/x; has "one outside your home is the same path" "on mac, in /opt/x there" "$out"
aidc create new --repo=../.. --on mac; has "one you name is this machine's, said as that one's" "on mac, in ~ there" "$out"
cd "$T" || exit 1

echo "=== no aidc there, an old one, one only Homebrew's PATH has ==="
mv "$OTHER/.local/bin/aidc" "$T/kept"; aidc list --on mac; eq "none" 127 "$rc"; has "...is said" "aidc is not installed on mac (me@mac.example)" "$out"
printf '#!/bin/bash\necho "Unknown subcommand: $1" >&2; exit 2\n' > "$OTHER/.local/bin/aidc"; chmod +x "$OTHER/.local/bin/aidc"
aidc list --on mac; eq "one from before this" 126 "$rc"; has "...is too old" "too old to be used from here. On that machine, run: aidc update" "$out"; hasnt "...and runs nothing" Unknown "$out"
mv "$T/kept" "$OTHER/.local/bin/aidc"; aidc list --on mac; eq "a login shell's PATH and the usual folders are looked in" 0 "$rc"
says unknown; aidc list --on mac; has "a machine never met" "so it cannot tell it is the right one: aidc login mac" "$out"
says changed; aidc list --on mac; has "one with another key" "ssh-keygen -R mac.example" "$out"; has "...is a warning" "something else may be answering for it" "$out"; says ""

echo "=== on that machine itself ==="
mkdir -p "$OTHER/.config/aidc/synced"; cp "$SHARED/connection-mac.yaml" "$OTHER/.config/aidc/synced/"
at_other() { : > "$LOG"; out=$(HOME="$OTHER" bash "$A" "$@" 2>&1 </dev/null); rc=$?; log=$(cat "$LOG"); }
at_other list --on mac; eq "it is itself" 0 "$rc"; has "...its own Docker" work "$out"; hasnt "...with no ssh" "ssh:" "$log"
at_other connection list; has "the list says so" "this machine: answers" "$out"
at_other logs work; has "a session on it is found" "LOGS of other" "$out"
HOME="$OTHER" bash "$A" connection add lonely remote --ssh -x 2>/dev/null; [ ! -e "$OTHER/.config/aidc/synced/connection-lonely.yaml" ] && ok "a bad address is refused there too" || no "a bad address" ""

echo "=== what another machine shared is not trusted ==="
entry() { printf 'name: evil\ntype: remote\nmachine: %s\nssh: "%s"\n' "${2:-$id}" "$1" > "$SHARED/connection-evil.yaml"; }
entry "-oProxyCommand=touch $T/owned"; aidc list --on evil; has "an address that is an option" "ssh is not an address" "$out"; hasnt "...never reaches ssh" "ssh:" "$log"
entry "h; touch $T/owned"; aidc list --on evil; has "one with a command in it" "ssh is not an address" "$out"
entry mac "../../x"; aidc list --on evil; has "a machine that is none" "does not say which machine it is" "$out"
[ ! -e "$T/owned" ] && ok "nothing of it was run" || no "nothing of it was run" ""; rm "$SHARED/connection-evil.yaml"
: > "$LOG"; AIDC_HERE='x; id' bash "$A" list --on local >/dev/null 2>&1; eq "what the environment says of this is not believed" 0 "$?"

echo "=== aidc login ==="
aidc login mac; eq "nothing is missing" 0 "$rc"; has "it says so" "mac                  the machine, over ssh    logged in" "$out"
says refused; aidc login mac --check; eq "not let in" 1 "$rc"; has "...is a login that is missing" "the machine, over ssh    NOT LOGGED IN" "$out"
aidc login mac; has "it needs you" "needs you, in a terminal: aidc login mac" "$out"; hasnt "...and no key is put anywhere" "ssh-copy-id" "$log"
: > "$LOG"; out=$(term "" bash "$A" login mac); rc=$?
eq "in a terminal it is done" 0 "$rc"; has "...this machine's key is put there" "ssh-copy-id: me@mac.example" "$(cat "$LOG")"; has "...one is made when there is none" "ssh-keygen: -t ed25519" "$(cat "$LOG")"; has "...and it works" "this machine gets in to mac now" "$out"
says changed; aidc login mac; has "a changed key is not waved through" "unknown, mac (me@mac.example) has another ssh key" "$out"; says ""

echo "=== remove ==="
aidc connection remove mac; eq "forgotten" 0 "$rc"; has "...its sessions stay" "Its sessions are left alone" "$out"; aidc list --on mac; has "...and it is no connection" "no connection named 'mac'" "$out"

echo ""; echo "remote: passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
