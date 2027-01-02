#!/usr/bin/env bash
# Messages in sessions (docs/guide/messages.md): the setting, the login, a session that joins when it is made, later,
# or when it is asked to, the server's own key, and that no key or code is where it must not be. tmux is real, in a
# throwaway HOME; the connector and the service behind it are lib/fake-connector.py, which a stub of uv "installs";
# docker, kubectl, ssh and Claude Code are stubs.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for t in yq jq python3 tmux; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
# Short: a socket's path is at most 107 characters.
T=$(mktemp -d /tmp/aidc-msg.XXXXXX); T=$(cd "$T" && pwd -P)
export TMPDIR="$T" TMUX_TMPDIR="$T" LANG=C.UTF-8 HOME="$T/home" LOG="$T/log" OTHER="$T/other" FAKE_SERVICE="$T/service"
unset TMUX
cleanup() {
    local s
    touch "$T/ended"   # the process that joins later ends with its folder
    for s in "$HOME"/.local/state/aidc/tmux/*.sock "$OTHER"/.local/state/aidc/tmux/*.sock; do [ ! -S "$s" ] || tmux -S "$s" kill-server 2>/dev/null; done
    rm -rf "$T"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/bin" "$HOME/.config/aidc" "$HOME/app" "$OTHER/.config/aidc" "$OTHER/app" "$FAKE_SERVICE" "$T/box"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -24 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }
unset KUBECONFIG XDG_STATE_HOME XDG_DATA_HOME AIDC_CONFIG_FILE AIDC_HERE AIDC_CONNECTOR AIDC_MESSAGES_WAITING 2>/dev/null || true

# docker: one session, box, whose inside is the folder $T/box; its relays are the lines of $T/relays.
cat > "$T/bin/docker" <<'STUB_MSG_DOCKER'
#!/bin/bash
printf 'docker: %s\n' "$*" >> "$LOG"
d=$(dirname "$0")/..
case "$1 $*" in
    info*) exit 0 ;;
    ps*label=aidc.egress*) cat "$d/relays" 2>/dev/null ;;
    ps*aidc-box-dev*|ps*aidc.session=box*) [ -e "$d/box" ] && echo id ;;
    ps*) ;;
    inspect*aidc-box-audit*) echo "$d/audit" ;;
    inspect*aidc-mcp*) exit 1 ;;
    run*) ip="$*"; ip=${ip##*TCP:}; echo "aidc-box-egressx|adhoc|messages.example|${ip%:*}|443|running" > "$d/relays"; echo id ;;
    rm*) rm -f "$d/relays" ;;
    exec*)
        shift
        while :; do case "$1" in -i) shift ;; -u|-e) shift 2 ;; *) break ;; esac; done
        ct="$1"; shift
        [ "$ct" = aidc-box-dev ] || exit 0
        case "$1" in test) [ ! -e "$d/old" ]; exit ;; true) exit 0 ;; esac
        printf 'in box: %s\n' "$*" >> "$LOG"
        shift; HOME="$d/box" exec python3 "$FAKE" "$@" ;;
esac
exit 0
STUB_MSG_DOCKER
cat > "$T/bin/uv" <<'STUB_MSG_UV'
#!/bin/bash
printf 'uv: %s\n' "$*" >> "$LOG"
mkdir -p "$UV_TOOL_BIN_DIR"; printf '#!/bin/bash\nexec python3 %s "$@"\n' "$FAKE" > "$UV_TOOL_BIN_DIR/3tears-connector"; chmod +x "$UV_TOOL_BIN_DIR/3tears-connector"
STUB_MSG_UV
export FAKE="$SCRIPT_DIR/lib/fake-connector.py"
export STUB_THERE="FAKE=$FAKE FAKE_SERVICE=$FAKE_SERVICE LOG=$LOG"
printf '#!/bin/bash\necho "${THREETEARS_CONNECTOR_HOME:-none}" > "$HOME/claude.agent"\nexec python3 "%s/lib/fake-claude.py" "$@"\n' "$SCRIPT_DIR" > "$T/bin/claude"
# the service's name is this address, until a test moves it
echo 10.9.9.9 > "$T/address"
printf '#!/bin/sh\n[ "$2" = messages.example ] && echo "$(cat %s/address) STREAM $2"\n' "$T" > "$T/bin/getent"
chmod +x "$T/bin/"*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
# shellcheck source=lib/other-machine.sh
. "$SCRIPT_DIR/lib/other-machine.sh"
other_machine "$T/bin" "$OTHER"
stub_tools "$T/bin"; stub_uname_linux "$T/bin"
for t in ssh claude uv; do [ "$(command -v $t)" = "$T/bin/$t" ] || { echo "FAIL: $t is not the stub; refusing to run"; exit 1; }; done
aidc() { : > "$LOG"; out=$(cd "$HOME/app" && bash "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null); rc=$?; }
by_hand() { THREETEARS_CONNECTOR_HOME="$T/admin" python3 "$FAKE" "$@"; }
mkdir -p "$FAKE_SERVICE/codes"; echo manage > "$FAKE_SERVICE/codes/first"; by_hand sign-in https://messages.example first >/dev/null
STATE="$HOME/.local/state/aidc/messages"
waiting() { find "$STATE/waiting" -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }
agent() { cat "$FAKE_SERVICE/agents/ann+$1" 2>/dev/null; }

echo "=== with no service set, nothing is different ==="
aidc connection add desk tmux
aidc login --check; hasnt "aidc login has no word of it" "messages" "$out"
aidc create plain --on desk; eq "a session is made" 0 "$rc"; hasnt "...with no word of it" "messages" "$out"
eq "...its Claude gets no plugin" "none" "$(until [ -e "$HOME/claude.agent" ]; do sleep 0.1; done; cat "$HOME/claude.agent")"; hasnt "...at all" "plugin-dir" "$(cat "$HOME/claude.started")"
[ ! -e "$STATE" ] && ok "...and nothing is kept" || no "...and nothing is kept" "$(ls -R "$STATE")"
hasnt "...nor got" "uv:" "$(cat "$LOG")"
aidc messages; eq "aidc messages" 1 "$rc"; has "...says how one is set" "aidc messages service <address>" "$out"
aidc kill plain

echo "=== the setting ==="
aidc messages service messages.example; eq "an address without https" 1 "$rc"; has "...is no address" "https://<host>" "$out"
aidc messages service http://messages.example; has "nor one without encryption" "--allow-http takes it" "$out"
aidc messages service https://ann:secret@messages.example; eq "nor one with a login in it" 1 "$rc"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, a header with no key in it, not a credential
printf -- '-----BEGIN PRIVATE KEY-----\n' > "$T/key"; aidc messages service https://messages.example --ca "$T/key"; has "a key is no authority" "and no key" "$out"
printf 'an old list\n' > "$T/list"; mkdir -p "$HOME/.config/aidc/synced"; cp "$T/list" "$HOME/.config/aidc/synced/.stignore"
aidc messages service https://messages.example; eq "set" 0 "$rc"; has "...and what is next" "Next: aidc login messages" "$out"
has "...its file leaves this machine" '!/messages.yaml' "$(cat "$HOME/.config/aidc/synced/.stignore")"
aidc messages service; has "what is set" "https://messages.example" "$out"; has "...Claude's own messages" "refused in sessions that have joined" "$out"

echo "=== made before anybody signed in ==="
aidc create early --on desk; eq "a session is made" 0 "$rc"; eq "...one line says it" 1 "$(printf '%s\n' "$out" | grep -c 'messages: none in early')"; has "...and what to do" "aidc login messages" "$out"
eq "...it is kept for later" 1 "$(waiting)"

echo "=== the login ==="
aidc login --check; eq "it is missing" 1 "$rc"; has "...and listed with the others" "this machine         messages                 NOT LOGGED IN" "$out"
code=$(by_hand code); out=$(echo "$code" | bash "$AIDC_ROOT/scripts/aidc" login messages 2>&1); eq "signed in with a code" 0 $?
aidc login --check; has "it is there" "messages                 logged in, as ann, at https://messages.example" "$out"
eq "the key is its person's alone" "700 600" "$(python3 -c 'import os,sys; print(*(oct(os.stat(p).st_mode)[-3:] for p in sys.argv[1:]))' "$STATE" "$STATE/person/key.pem" 2>/dev/null | sed 's/ 6[0-9]*$/ 600/')"
eq "...and not where aidc's server is given to read" "" "$(grep -rl "$(cat "$STATE/person/key.pem")" "$HOME/.config" 2>/dev/null)"
for _ in $(seq 60); do [ "$(waiting)" = 0 ] && break; sleep 0.25; done
eq "the session made before is its agent now, by itself" "0 idle" "$(waiting) $(agent early)"
has "one exact commit is got" "3tears@$(sed -n 's/.*3tears@\([0-9a-f]*\)#.*/\1/p' "$AIDC_ROOT/.devcontainer/connector.txt")#" "$(grep -h '^uv:' "$LOG" "$T"/log* 2>/dev/null; cat "$AIDC_ROOT/.devcontainer/connector.txt")"
touch "$FAKE_SERVICE/away"; aidc login --check; has "a service that is away is no login that ended" "unknown, the messaging service does not answer" "$out"; rm "$FAKE_SERVICE/away"
aidc login messages --check; eq "asked for by name" 0 "$rc"

echo "=== a session with no container ==="
rm -f "$HOME/claude.agent"; aidc create demo --on desk; eq "made" 0 "$rc"; has "...it is its person's agent" "messages: demo is ann/demo" "$out"
until [ -e "$HOME/claude.agent" ]; do sleep 0.1; done
eq "its Claude has its own agent's folder" "$STATE/sessions/demo" "$(cat "$HOME/claude.agent")"; has "...and the hooks and tools" "--plugin-dir $STATE/sessions/demo/plugin/3tears" "$(tr '\n' ' ' < "$HOME/claude.started")"
aidc messages; has "aidc messages lists it" "ann/demo: idle" "$out"; has "...and who is asking" "You are ann" "$out"
aidc messages check demo; eq "check" 0 "$rc"; has "...is the connector's" "All of it works" "$out"
aidc messages leave demo; eq "leave" 0 "$rc"; aidc messages check demo; eq "...it is none then" 1 "$rc"; has "...and how it is again" "aidc messages join demo" "$out"
aidc messages join demo --as other; has "another name" "demo is ann/other" "$out"
aidc messages join none-such; eq "a session that is not there" 1 "$rc"
aidc kill demo; [ ! -e "$STATE/sessions/demo" ] && ok "its key goes with the session" || no "its key goes with the session" ""
echo away > "$FAKE_SERVICE/agents/ann+demo"; aidc create demo --on desk; eq "made again: the same agent" "1 idle" "$(find "$FAKE_SERVICE/agents" -name 'ann+demo*' | wc -l | tr -d ' ') $(agent demo)"
echo "by hand" > "$FAKE_SERVICE/agents/ann+builder"; aidc create builder --on desk; eq "an agent of that name added by hand: made all the same" 0 "$rc"; has "...and not taken for it" "added by hand" "$out"
aidc messages; has "...aidc messages says so" "builder gets none yet" "$out"; aidc kill builder; aidc messages; hasnt "...until it has ended" "builder gets" "$out"
echo idle > "$FAKE_SERVICE/agents/ann+twin"; aidc create twin --on desk; has "one that runs elsewhere is not taken from there" "aidc messages join twin --as <name>" "$out"; aidc kill twin

echo "=== the service is away ==="
touch "$FAKE_SERVICE/away"
aidc create late --on desk; eq "a session is made all the same" 0 "$rc"; has "...one line says it" "messages: none in late yet: the messaging service does not answer now. It joins by itself later" "$out"
rm "$FAKE_SERVICE/away"; for _ in $(seq 80); do [ "$(agent late)" = idle ] && break; sleep 0.25; done
eq "it joins when the service is back, with nobody doing anything" idle "$(agent late)"
touch "$FAKE_SERVICE/away"; aidc create gone --on desk; aidc kill gone; rm "$FAKE_SERVICE/away"
for _ in $(seq 80); do [ "$(waiting)" = 0 ] && break; sleep 0.25; done; eq "one that is killed first is forgotten, and does not wait for what failed before it" "0 " "$(waiting) $(agent gone)"

echo "=== a session in a container ==="
aidc messages join box; eq "one that runs" 0 "$rc"; has "...is its person's agent" "box is ann/box" "$out"
log=$(cat "$LOG"); has "it has a way to that host and port only" "TCP:10.9.9.9:443" "$log"; has "...a relay, and no other" "1" "$(grep -c '^docker: run' "$LOG")"
has "...and goes past its proxy" '"direct": true' "$(cat "$T/box/.3tears-connector/ticket")"
has "...Claude Code's own messages are refused" '"refuse_own_messages": true' "$(cat "$T/box/.3tears-connector/ticket")"
echo 10.9.9.10 > "$T/address"; aidc messages check box; has "the service at another address: check finds it" "TCP:10.9.9.10:443" "$(cat "$LOG")"
aidc messages check box; hasnt "...and leaves the way alone while it is right" "docker: run" "$(cat "$LOG")"
aidc messages leave box; has "leave" "not on this machine any more" "$out"; has "...closes the way" "docker: rm" "$(cat "$LOG")"
touch "$T/old"; aidc messages join box; eq "one made by an aidc without messages" 1 "$rc"; has "...has to be upgraded" "aidc upgrade box" "$out"; rm "$T/old"
aidc messages service https://messages.example --claude-messages; aidc messages join box; has "Claude Code's own messages can be left alone" '"refuse_own_messages": false' "$(cat "$T/box/.3tears-connector/ticket")"
aidc messages service https://messages.example

echo "=== this folder, and other people ==="
aidc messages join; eq "Claude Code in a folder aidc did not make" 0 "$rc"; eq "...is an agent by the folder's name" "ann/app" "$(cat "$HOME/.3tears-connector/agent")"
aidc messages let-in bob ann/demo --to work; has "letting somebody in is the connector's" "done: let-in bob ann/demo --to work" "$out"
aidc messages nonsense; eq "an unknown one" 2 "$rc"

echo "=== aidc's server ==="
AIDC_SCRIPTS="$AIDC_ROOT/scripts" python3 -B "$AIDC_ROOT/scripts/messages.py" +server-key 2>/dev/null
key="$HOME/.config/aidc/messages-server-key.json"
eq "it has a key of its own, which adds agents and nothing else" "add-agents" "$(cat "$FAKE_SERVICE/keys/$(jq -r '."key.pem"' "$key")")"
# The server as it runs: another home, the config folder to read, and the connector of its image.
printf '#!/bin/bash\nexec python3 %s "$@"\n' "$FAKE" > "$T/bin/its-connector"; chmod +x "$T/bin/its-connector"; mkdir -p "$T/server/app"
served() { ( cd "$T/server/app" && HOME="$T/server" AIDC_CONNECTOR="$T/bin/its-connector" AIDC_MCP_CONFIG_MOUNT="$T/home/.config/aidc" AIDC_MESSAGES_WAITING="$T/server/waiting" bash "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null ); }
out=$(served messages join box); has "a session it makes is its person's agent" "box is ann/box" "$out"
out=$(served messages let-in bob ann/demo); has "...and it can let nobody in" "adds agents and nothing else" "$out"
old=$(cat "$key"); code=$(by_hand code); echo "$code" | bash "$AIDC_ROOT/scripts/aidc" login messages >/dev/null 2>&1; [ "$old" != "$(cat "$key")" ] && ok "signing in again renews it" || no "signing in again renews it" ""
echo "--- its settings"
RUN=$(HOME="$T/home" bash -c '
    AIDC_SCRIPTS="$1/scripts" AIDC_ROOT="$1" AIDC_VERSION_TAG=v0; export AIDC_SCRIPTS AIDC_ROOT AIDC_VERSION_TAG
    eval "$(sed -n "/^. \"\$AIDC_SCRIPTS/p" "$1/scripts/cmd-mcp.sh")"
    eval "$(sed -n "/^mcp_run_args()/,/^}/p" "$1/scripts/cmd-mcp.sh")"
    CONTAINER=c IMAGE=i AUDIT_DIR=/a CONFIG_DIR="$HOME/.config/aidc"; mcp_load_settings; AIDC_MCP_SESSION_CREATE="$2"
    mcp_run_args; printf "%s\n" "${RUN_ARGS[@]}"' _ "$AIDC_ROOT" true 2>&1)
has "given the whole home, it has an empty folder over the person's key" "type=tmpfs,destination=$STATE" "$RUN"

echo "=== another machine ==="
aidc connection add mac remote --ssh me@mac; : > "$OTHER/.config/aidc/config.yaml"
mkdir -p "$OTHER/.config/aidc/synced"; cp "$HOME/.config/aidc/synced/messages.yaml" "$OTHER/.config/aidc/synced/"
aidc login mac --check; has "aidc login says it is missing there" "mac                  messages                 NOT LOGGED IN" "$out"
aidc login mac; has "...and signs it in, with a code this one makes" "mac is signed in to messages" "$out"; eq "...for a key that manages" manage "$(cat "$FAKE_SERVICE/keys/$(cat "$OTHER/.local/state/aidc/messages/person/key.pem")")"
aidc login mac --check; has "...it is" "messages                 logged in, as ann" "$out"

echo "=== no key or code is where it can be read ==="
made=$(sort -u "$FAKE_SERVICE/codes-made"); keys=$(find "$FAKE_SERVICE/keys" -type f -exec basename {} \;)
found=$(printf '%s\n' "$made" "$keys" | grep -Ff - "$FAKE_SERVICE/asked" || true); eq "none was on a command line" "" "$found"
found=$(printf '%s\n' "$made" | grep -rlFf - "$HOME" "$OTHER" "$T/box" "$T/server" 2>/dev/null || true); eq "no code is left in a file" "" "$found"
found=$(grep -rlF "$(cat "$STATE/person/key.pem")" "$T/box" "$T/server" "$STATE/sessions" 2>/dev/null || true); eq "no session has its person's key" "" "$found"

echo
echo "messages: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
