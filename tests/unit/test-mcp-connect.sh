#!/usr/bin/env bash
# `aidc mcp connect|disconnect` (docs/guide/orchestrators.md): aidc's server, on Docker or in a cluster, let
# into another of the user's machines or to sessions with no container; and `aidc --served`, which is all its key
# runs there. ssh runs the code that ships with another HOME (lib/other-machine.sh); docker, kubectl and the
# server's own part are stubs. The server's part, over such a key: mcp/tests/test_places.py.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for t in yq jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
T=$(mktemp -d "${TMPDIR:-/tmp}/aidc-mcpc.XXXXXX"); T=$(cd "$T" && pwd -P)
export TMPDIR="$T"
trap 'rm -rf "${T:?}"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
export HOME="$T/home" LOG="$T/log" OTHER="$T/other" SRV="$T/server" APPLIED="$T/applied"
mkdir -p "$T/bin" "$T/hostkeys" "$HOME/.config/aidc" "$HOME/code/app" "$OTHER/code/app" "$OTHER/.ssh" "$SRV"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -12 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }
unset KUBECONFIG XDG_STATE_HOME AIDC_CONFIG_FILE AIDC_HERE SSH_ORIGINAL_COMMAND 2>/dev/null || true

# The server's own part (aidc_mcp.places), one server each for docker and the cluster: what it has is files.
cat > "$T/bin/places-stub" <<'STUB_PLACES'
#!/bin/bash
s="${SRV:?}/${1:?}"; mkdir -p "$s"; shift
id=0123456789abcdef; [ "${s##*/}" = docker ] || id=fedcba9876543210
case "$1" in
    key) echo "$id ssh-ed25519 $(printf 'A%.0s' $(seq 68)) aidc" ;;
    put) cat > "$s/$2.json" ;;
    drop) [ ! -e "$s/$2.json" ] || { rm -- "${s:?}/${2:?}.json"; echo "$id"; } ;;
    try) [ ! -e "$SRV/away" ] || { echo "$2 cannot be reached: No route to host" >&2; exit 1; } ;;
    list) for f in "$s"/*.json; do [ ! -e "$f" ] || printf '%s\t%s\n' "$(basename "$f" .json)" "$(jq -r 'if .kind == "tmux" then "tmux" else "remote" end' "$f")"; done ;;
esac
STUB_PLACES
cat > "$T/bin/docker" <<'STUB_MCPC_DOCKER'
#!/bin/bash
printf 'docker: %s\n' "$*" >> "$LOG"
case "$*" in
    "inspect -f {{.State.Running}} aidc-mcp") [ -e "$SRV/stopped" ] && echo false || echo true ;;
    "exec -i aidc-mcp python -m aidc_mcp.places "*) [ ! -e "$SRV/old" ] || { echo "No module named aidc_mcp.places" >&2; exit 1; }
        shift 6; exec places-stub docker "$@" ;;
    "ps --filter name=aidc-mcp$ --format {{.Names}}") echo aidc-mcp ;;
    "ps --filter name=aidc-mcp$"*) echo "aidc-mcp Up 1 second" ;;
esac
exit 0
STUB_MCPC_DOCKER
cat > "$T/bin/kubectl" <<'STUB_MCPC_KUBECTL'
#!/bin/bash
printf 'kubectl: %s\n' "$*" >> "$LOG"
case "$*" in
    *"config view"*) printf https://192.0.2.10:6443 ;;
    *"get deployment aidc-mcp"*) [ -e "$SRV/stopped" ] && printf 'aidc-mcp|0|' || printf 'aidc-mcp|1|1' ;;
    *"apply -f -"*) cat >> "$APPLIED" ;;
    *"-- python -m aidc_mcp.places "*) while [ "$1" != aidc_mcp.places ]; do shift; done; shift; exec places-stub cluster "$@" ;;
esac
exit 0
STUB_MCPC_KUBECTL
# This machine: 10.0.0.5 on the way to the cluster.
printf '#!/bin/bash\ncase "$*" in *"route get"*) echo "$4 via 10.0.0.1 dev eth9 src 10.0.0.5 uid 1000" ;; *) echo "2: eth9 inet 10.0.0.5/24 scope global eth9" ;; esac\n' > "$T/bin/ip"
chmod +x "$T/bin/"*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
# shellcheck source=lib/other-machine.sh
. "$SCRIPT_DIR/lib/other-machine.sh"
other_machine "$T/bin" "$OTHER"
stub_uname_linux "$T/bin"
stub_tools "$T/bin"
for t in ssh places-stub ip; do [ "$(command -v "$t")" = "$T/bin/$t" ] || { echo "FAIL: $t is not the stub; refusing to run"; exit 1; }; done
A="$AIDC_ROOT/scripts/aidc" KEYS="$OTHER/.ssh/authorized_keys"
HK="ssh-ed25519 $(printf 'B%.0s' $(seq 68))"; echo "$HK root@other" > "$T/hostkeys/ssh_host_ed25519_key.pub"
export AIDC_HOST_KEYS="$T/hostkeys" STUB_THERE="AIDC_HOST_KEYS=$T/hostkeys"
printf 'hostname 192.0.2.7\nport 2222\nproxycommand none\n' > "$T/bin/ssh.config"
aidc() { : > "$LOG"; out=$(cd "$HOME/code/app" && bash "$A" "$@" 2>&1 </dev/null); rc=$?; log=$(cat "$LOG"); }
says() { if [ -n "$1" ]; then echo "$1" > "$T/bin/ssh.says"; else rm -f "$T/bin/ssh.says"; fi; }

echo "=== what the server's key may run (aidc --served) ==="
packed() { PYTHONPATH="$AIDC_ROOT/scripts/lib" python3 -B -c 'import runthere,sys; print(runthere.packed(sys.argv[1:]))' "$@"; }
served() { local kind="$1"; shift; out=$(HOME="$OTHER" SSH_ORIGINAL_COMMAND="$(packed "$@")" bash "$A" --served "$kind=x" 2>&1 </dev/null); rc=$?; }
for c in login "connection list" "git approve" "git" "config" exec attach shell "mcp start" update upgrade cp unlock "+usable" "+storage" "--here" "--served" "-h" "k8s build" logs "sync pair" "image build" "repo add"; do
    # shellcheck disable=SC2086
    served local $c; eq "refused: $c" 2 "$rc"; has "...saying what it may" "and nothing else" "$out"
done
out=$(HOME="$OTHER" SSH_ORIGINAL_COMMAND='status demo; id' bash "$A" --served tmux=x 2>&1 </dev/null); eq "words of a shell are no command" 2 "$?"; hasnt "...nothing of them ran" "uid=" "$out"
out=$(HOME="$OTHER" bash "$A" --served tmux=x 2>&1 </dev/null); eq "nor is no command (a login)" 2 "$?"
for c in "kill" "kill demo --force" "kill -f" "kill ../x" "status demo demo2" "kill git" "+sessions x" "create demo" "create demo --repo" \
    "create demo --repo=/etc" "create demo --repo=~" "create demo --repo=../home/code" "create demo --repo=~/.ssh" "create demo --repo=Library/LaunchAgents" \
    "create demo --repo=code/app --egress=direct" "create demo --repo=code/app --repo=code" "create -x --repo=code/app" \
    "create demo --repo=code/app --git-name=--global" "create git --repo=code/app"; do
    # shellcheck disable=SC2086
    served local $c; eq "refused: $c" 2 "$rc"; hasnt "...as its arguments, not as a command" "and nothing else" "$out"
done
ln -s /etc "$OTHER/code/out"; served local create demo --repo=code/out; has "a link out of the home folder is followed first" "has to be a folder inside" "$out"
ln -s "$OTHER/.ssh" "$OTHER/code/in"; served local create demo --repo=code/in; has "...and one to the logins" "not given to a session" "$out"
served tmux create demo --repo=code/app --profile=go; has "a container's switch for a session without one" "--profile is not a switch" "$out"

echo "=== what it asked is written down on that machine ==="
LOGGED="$OTHER/.local/state/aidc/served.log"; rm -f "$LOGGED"
served tmux +send demo; served tmux +follow demo; served tmux +follow demo; served tmux create demo --repo=/etc; served tmux login x
out=$(HOME="$OTHER" bash "$A" connection log 2>&1)
eq "a line each: the connection, the command, the session and what became of it" "x send demo allowed
x follow demo allowed
x create demo refused
x something else - refused" "$(tail -n +2 <<<"$out" | tr -s ' ' | cut -d' ' -f2-)"
eq "only the user can read it" "-rw-------" "$(ls -l "$LOGGED" | cut -c1-10)"
out=$(printf 'my secret plan' | HOME="$OTHER" SSH_ORIGINAL_COMMAND="$(packed +send demo)" bash "$A" --served tmux=x 2>&1); hasnt "never a prompt's words" "secret" "$(cat "$LOGGED")"
out=$(HOME="$OTHER" bash "$A" connection log y 2>&1); has "another connection's: nothing" "nothing on this machine on y" "$out"
for i in $(seq 7000); do printf '2026-01-01T00:00:00Z\tx\tsend\tdemo%s\tallowed\n' "$i"; done > "$LOGGED"; grown=$(wc -c < "$LOGGED")
served tmux kill demo
[ "$grown" -gt 262144 ] && [ "$(wc -c < "$LOGGED")" -lt 200000 ] && ok "it stays small: the older half goes" || no "it stays small: the older half goes" "$grown $(wc -c < "$LOGGED")"
has "...the newest stays" "demo7000" "$(cat "$LOGGED")"; has "...and the new line is in it" "kill	demo	allowed" "$(tail -n1 "$LOGGED")"; eq "...every line whole" "" "$(grep -v '^2.*allowed$' "$LOGGED")"
rm "$LOGGED"; mkdir "$LOGGED"; served tmux +sessions; eq "one that cannot be written stops nothing" 0 "$rc"; rmdir "$LOGGED"

echo "=== connect: Docker, and another machine ==="
aidc connection add mac remote --ssh me@mac; eq "(the connection)" 0 "$rc"
printf 'ssh-ed25519 OWN their own key\nno newline at the end' > "$KEYS"; chmod 600 "$KEYS"
aidc mcp connect mac; eq "it is on" 0 "$rc"
for w in "may from now on use mac" "create sessions in folders of your home" "may not log in, change settings" "with an ssh key of its own" "the server reaches it" "<session>@mac" "to take it away again: aidc mcp disconnect mac --on local"; do has "it says: $w" "$w" "$out"; done
hasnt "...nothing of a missing container" "no container" "$out"
line=$(grep aidc-mcp "$KEYS")
has "its key is let in for one program, with no terminal and no forwarding" 'restrict,command="' "$line"; eq "...which is aidc --served" "aidc --served local=mac" "$(sed -n 's/.* sh \([A-Za-z0-9+/=]*\)" ssh-ed25519.*/\1/p' <<<"$line" | base64 --decode)"; has "...named" " aidc-mcp:0123456789abcdef" "$line"
has "the owner's own keys are kept" "ssh-ed25519 OWN their own key" "$(cat "$KEYS")"; has "...a last line without an end too" "no newline at the end
restrict" "$(cat "$KEYS")"
eq "...and who may read them" "-rw-------" "$(ls -l "$KEYS" | cut -c1-10)"
place=$(cat "$SRV/docker/mac.json")
eq "the server is told where it is, as this machine's ssh goes there" '["local","192.0.2.7",2222]' "$(jq -c '[.kind,.address,.port]' <<<"$place")"
eq "...and by which key it knows that machine" "[\"$HK\"]" "$(jq -c .known <<<"$place")"
hasnt "no key of the user's is given to it" "id_ed25519" "$place$log"
aidc mcp connect mac; eq "turned on again: once in the file" 1 "$(grep -c aidc-mcp "$KEYS")"
aidc mcp status; has "status names it" "connected:   mac (remote)" "$out"
printf '2026-01-01T00:00:00Z\tmac\tsend\tdemo\tallowed\n' > "$LOGGED"
aidc connection log --on mac; eq "what the server did there is shown from here" "0 1" "$rc $(grep -c 'mac.*send.*demo.*allowed' <<<"$out")"
aidc connection list --on mac; eq "...the rest of connection is about this machine only" 2 "$rc"; has "...said" "drop --on mac" "$out"
aidc connection remove mac; eq "the connection is not removed while the server uses it" 1 "$rc"; has "...and what to type first" "aidc mcp disconnect mac --on local" "$out"

echo "=== ...away, refused, or not fit for it ==="
says away; aidc mcp disconnect mac; eq "off, though that machine is away" 0 "$rc"; has "the server cannot get in any more" "no longer has a key to mac" "$out"; has "...one line is left there" "It ends in aidc-mcp:0123456789abcdef" "$out"
[ ! -e "$SRV/docker/mac.json" ] && ok "...its key is gone" || no "...its key is gone" ""
aidc mcp connect mac; eq "turning it on needs that machine" 1 "$rc"; has "...says so" "Nothing was turned on" "$out"; [ ! -e "$SRV/docker/mac.json" ] && ok "...and nothing was" || no "...and nothing was" ""
says ""; touch "$SRV/away"; aidc mcp connect mac; eq "reached from here, not by the server: on, and said" 0 "$rc"; has "...why" "does not reach it now: mac cannot be reached" "$out"; has "...what may help" "--ssh HOST --on local" "$out"; rm "${SRV:?}/away"
aidc mcp disconnect mac; eq "off" 0 "$rc"; has "...said" "mac no longer lets aidc's server (local) in" "$out"; has "the sessions stay" "left alone" "$out"
eq "its line is gone, the owner's are not" "ssh-ed25519 OWN their own key
no newline at the end" "$(cat "$KEYS")"
aidc mcp disconnect mac; has "off already" "mac was not on for aidc's server" "$out"
touch "$SRV/stopped"; aidc mcp connect mac; eq "no server running" 1 "$rc"; has "...what to type" "aidc mcp start --on local, then this again" "$out"; rm "${SRV:?}/stopped"
touch "$SRV/old"; aidc mcp connect mac; has "a server from before this" "aidc upgrade mcp --on local, then this again" "$out"; rm "${SRV:?}/old"
cp "$T/bin/ssh.config" "$T/sc"; echo "proxyjump gate" >> "$T/bin/ssh.config"; aidc mcp connect mac; has "a way through a third machine" "give an address it reaches by itself, with --ssh" "$out"; cp "$T/sc" "$T/bin/ssh.config"
mv "$T/hostkeys" "$T/hk"; aidc mcp connect mac; has "no ssh server there" "turn on Remote Login" "$out"; hasnt "...nothing let in" aidc-mcp "$(cat "$KEYS")"; mv "$T/hk" "$T/hostkeys"
aidc mcp connect; eq "no name" 2 "$rc"; aidc mcp connect mac --ssh -oProxyCommand=x; eq "not an address" 2 "$rc"; aidc mcp connect local; has "its own place" "has its sessions already" "$out"
aidc mcp connect nosuch; eq "no such connection" 1 "$rc"
aidc connection remove mac; eq "now it can be removed" 0 "$rc"

echo "=== sessions with no container, on this machine ==="
aidc connection add desk tmux; aidc mcp connect desk; eq "it is on" 0 "$rc"
has "said plainly: no container" "these sessions have no container. Claude runs there as you" "$out"; has "...what that leaves out" "no network filter, no git approvals and no record" "$out"
has "its key is let in on this machine" "aidc-mcp:" "$(cat "$HOME/.ssh/authorized_keys")"; eq "...a file made for it is the user's alone" "-rw-------" "$(ls -l "$HOME/.ssh/authorized_keys" | cut -c1-10)"
eq "a container's way to this machine" '["tmux","host.docker.internal"]' "$(jq -c '[.kind,.address]' "$SRV/docker/desk.json")"
aidc mcp status; has "status says it has none" "desk (tmux, no container)" "$out"
aidc mcp disconnect desk; eq "off: nothing is left in the file" "" "$(cat "$HOME/.ssh/authorized_keys")"

echo "=== a server in a cluster ==="
echo "apiVersion: v1" > "$T/kc"; printf 'kubernetes: {kubeconfig: %s, storage_class: b, user: alice}\n' "$T/kc" > "$HOME/.config/aidc/config.yaml"
aidc connection add mac remote --ssh me@mac; : > "$APPLIED"
aidc mcp connect mac --on cluster; eq "it is on" 0 "$rc"; has "...for that server" "aidc's server (cluster)" "$out"
pol=$(yq -o json -I 0 '[.metadata.name, .metadata.namespace, .metadata.labels["aidc/place"], .spec.podSelector.matchLabels.app, .spec.policyTypes, .spec.egress]' "$APPLIED")
eq "the cluster lets it out to that machine's ssh, and nowhere else" '["aidc-mcp-place-mac","aidc-u-alice","mac","aidc-mcp",["Egress"],[{"to":[{"ipBlock":{"cidr":"192.0.2.7/32"}}],"ports":[{"protocol":"TCP","port":2222}]}]]' "$pol"
aidc mcp status --on cluster; has "status names it there" "connected:   mac (remote)" "$out"
aidc mcp connect desk --on cluster; eq "this machine, from the cluster" '["tmux","10.0.0.5"]' "$(jq -c '[.kind,.address]' "$SRV/cluster/desk.json")"
aidc mcp connect local --on cluster; has "this machine's Docker has its own" "aidc mcp start --on local" "$out"
aidc mcp connect mac --on local; eq "two servers, one machine: a key each" 2 "$(grep -c aidc-mcp "$KEYS")"
aidc mcp disconnect mac --on cluster; eq "off for one" 0 "$rc"; has "...its way out is closed" "delete networkpolicy aidc-mcp-place-mac" "$log"; has "...the other's key stays" "aidc-mcp:0123456789abcdef" "$(cat "$KEYS")"; hasnt "...its own is gone" fedcba "$(cat "$KEYS")"
# Its entry is a file the user's machines share: another one can remove it while the server still has a key.
rm "$HOME/.config/aidc/synced/connection-mac.yaml"
aidc mcp disconnect mac; eq "off, though there is no such connection any more" 0 "$rc"; [ ! -e "$SRV/docker/mac.json" ] && ok "...the server has no key to it" || no "...the server has no key to it" "$out"
has "...why that machine was not told" "no connection named mac" "$out"; has "...which line is left there" "It ends in aidc-mcp:0123456789abcdef" "$out"; [ ! -e "$HOME/.local/state/aidc/connections/mac/mcp-servers" ] && ok "...nothing says it is on" || no "...nothing says it is on" ""
aidc mcp disconnect mac; eq "again: there is none" 1 "$rc"; has "...said" "there is no connection named mac" "$out"
grep -c aidc-mcp "$HOME/.ssh/authorized_keys" >/dev/null && rm "$HOME/.config/aidc/synced/connection-desk.yaml"
aidc mcp disconnect desk --on cluster; eq "one on this machine, its entry gone" 0 "$rc"; eq "...its line is taken out" "" "$(cat "$HOME/.ssh/authorized_keys")"; has "...and its way out closed" "delete networkpolicy aidc-mcp-place-desk" "$log"
aidc mcp disconnect '../x'; eq "no connection's name" 2 "$rc"
aidc mcp stop --on cluster; has "stopping it keeps the ways out of what is on" "app=aidc-mcp,!aidc/place" "$log"
aidc mcp connect cluster --on local; has "a cluster has its own server" "aidc mcp start --on cluster" "$out"

echo; echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
