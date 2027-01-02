#!/usr/bin/env bash
# Sessions in tmux with no container (docs/guide/connections.md): create, attach, list, status, logs,
# send and kill, on this machine and on another over ssh. tmux is real, each server on a socket in a
# throwaway HOME; Claude Code is lib/fake-claude.py; ssh, docker and kubectl are stubs.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for t in yq jq python3 tmux; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
# Short: a socket's path is at most 107 characters.
T=$(mktemp -d /tmp/aidc-tmux.XXXXXX); T=$(cd "$T" && pwd -P)
export TMPDIR="$T" TMUX_TMPDIR="$T" LANG=C.UTF-8
export HOME="$T/home" LOG="$T/log" OTHER="$T/other"
unset TMUX
cleanup() {
    local s
    for s in "$HOME"/.local/state/aidc/tmux/*.sock "$OTHER"/.local/state/aidc/tmux/*.sock; do [ ! -S "$s" ] || tmux -S "$s" kill-server 2>/dev/null; done
    tmux -L mine kill-server 2>/dev/null; tmux -L people kill-server 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/bin" "$HOME/.config/aidc" "$HOME/.claude" "$HOME/code/app" "$OTHER/code/app"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -24 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }

unset KUBECONFIG XDG_STATE_HOME AIDC_CONFIG_FILE AIDC_HERE 2>/dev/null || true
printf '#!/bin/bash\nprintf "docker: %%s\\n" "$*" >> "%s"\ncase "$1" in inspect) exit 1 ;; esac\nexit 0\n' "$LOG" > "$T/bin/docker"
# The same stand-in, called claude: what runs in the pane is then not a shell.
printf '#!/bin/bash\nexec python3 "%s/lib/fake-claude.py" "$@"\n' "$SCRIPT_DIR" > "$T/bin/claude"
chmod +x "$T/bin/"*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
# shellcheck source=lib/other-machine.sh
. "$SCRIPT_DIR/lib/other-machine.sh"
other_machine "$T/bin" "$OTHER"
stub_tools "$T/bin"
[ "$(command -v ssh)" = "$T/bin/ssh" ] && [ "$(command -v claude)" = "$T/bin/claude" ] || { echo "FAIL: ssh or claude is not the stub; refusing to run"; exit 1; }
A="$AIDC_ROOT/scripts/aidc"
aidc() { : > "$LOG"; out=$(cd "$HOME/code/app" && bash "$A" "$@" 2>&1 </dev/null); rc=$?; log=$(cat "$LOG"); }
until_says() { for _ in $(seq 1 40); do aidc "${@:2}"; case "$out" in *"$1"*) return 0 ;; esac; sleep 0.25; done; return 1; }
SOCKET="$HOME/.local/state/aidc/tmux/demo.sock"

# The user's own tmux: a server of theirs, and settings that would show if aidc's servers read them.
echo "run-shell 'touch $T/their-settings-ran'" > "$HOME/.tmux.conf"
echo '{"permissions":{"defaultMode":"bypassPermissions"}}' > "$HOME/.claude/settings.json"; before=$(cat "$HOME/.claude/settings.json")
tmux -f /dev/null -L mine new-session -d -s main 'sleep 600'

echo "=== the connection ==="
aidc connection add desk tmux; eq "added" 0 "$rc"; has "it says there is no container" "with no container" "$out"; has "...what is missing" "no network filter, git approvals or record" "$out"; has "...and how it is used" "each time: it is never the default" "$out"
aidc connection list; has "it is listed" "desk                 tmux               this machine: answers: tmux, no container" "$out"
aidc connection use desk; eq "it cannot be the default" 1 "$rc"; has "...and why" "has no container, so it is never the default" "$out"
echo "connection: desk" > "$HOME/.config/aidc/config.yaml"; aidc create demo; eq "nor written in the config by hand" 2 "$rc"; has "...and what to do" "say --on desk each time" "$out"; [ ! -e "$SOCKET" ] && ok "...nothing was made" || no "...nothing was made" ""
aidc git status --on desk; has "...another command goes on" "does not apply on desk" "$out"; rm "$HOME/.config/aidc/config.yaml"
aidc connection add two tmux; has "twice is refused" "that machine is a connection already: desk" "$out"

echo "=== create ==="
aidc create demo --on desk --egress direct; eq "a container's switch is refused" 2 "$rc"; has "...by name" "--egress is about a container, and desk has none" "$out"
aidc create demo --on desk --repo "$HOME/none"; has "a folder that is not there" "there is no folder $HOME/none" "$out"
aidc create 'a b' --on desk; has "a name none can have" "cannot be a session's name" "$out"
export AIDC_SECRET_WORD=x CLAUDECODE=1
aidc create demo --on desk --repo "$HOME/code/app"; eq "made" 0 "$rc"
for w in "no filter" "never marked tainted" "no approvals" "none is kept" "does not encrypt"; do has "it says: $w" "$w" "$out"; done
unset AIDC_SECRET_WORD CLAUDECODE
until_says "waiting for a prompt" status demo --on desk && ok "Claude is running" || no "Claude is running" "$out"
started=$(cat "$HOME/claude.started")
has "permission questions are on, whatever the user's settings say" "--permission-mode default" "$started"; hasnt "...and never skipped" "dangerously" "$started"
eq "the user's Claude settings are as they were" "$before $HOME/.claude/settings.json" "$(cat "$HOME/.claude/settings.json") $(find "$HOME/.claude" -type f)"
has "it is in the folder" "$HOME/code/app" "$started"; hasnt "nothing of aidc's run reaches it" "AIDC_" "$started"; hasnt "...nor of a Claude this was typed by" "CLAUDECODE" "$started"
eq "docker was not touched" "" "$log"
[ ! -e "$T/their-settings-ran" ] && ok "the user's tmux settings are not read" || no "the user's tmux settings are not read" ""
eq "...and their tmux has what it had" "main" "$(tmux -L mine list-sessions -F '#{session_name}')"
eq "only the user can open the socket's folder" "drwx------" "$(ls -ld "$(dirname "$SOCKET")" | cut -c1-10)"
aidc create demo --on desk; has "the name is taken" "demo is a session on desk already" "$out"
mkdir -p "$HOME/code/sealed/.aidc"; echo 'require_encryption: true' > "$HOME/code/sealed/.aidc/config.yaml"
for w in lsblk diskutil sysctl; do printf '#!/bin/bash\nexit 1\n' > "$T/bin/$w"; chmod +x "$T/bin/$w"; done   # a Mac's disk is encrypted, too
aidc create sealed --on desk --repo "$HOME/code/sealed"; eq "a repo that requires encryption, on a disk not shown to be" 1 "$rc"; has "...is refused, and why" "requires encrypted storage" "$out"; rm "$T/bin/lsblk" "$T/bin/diskutil" "$T/bin/sysctl"

echo "=== list, and what only a container has ==="
aidc list; has "marked in the list of everything" "desk (no container)" "$(printf '%s\n' "$out" | grep '^demo ')"; eq "...its taint is not said to be fine" "-" "$(printf '%s\n' "$out" | grep '^demo ' | cut -c75-83 | tr -d ' ')"
aidc list --on desk; has "...and in its own" "desk (no container)" "$out"
aidc status demo; has "status finds it" "in tmux with no container" "$out"; has "...and says what it has not" "no filter" "$out"
for c in "proxy demo" "network demo" "egress demo" "refresh demo" "upgrade demo" "restart demo" "audit list" "git status" "repo list" "storage check" "mcp status" "claude account list" "rebuild" "config"; do
    # shellcheck disable=SC2086  # words
    aidc $c --on desk; case "$rc:$out" in 2:*"does not apply on desk, which has no container: "*) ok "refused: $c" ;; *) no "refused: $c" "$rc $out" ;; esac
done
aidc nonsense --on desk; has "an unknown command is unknown" "Unknown subcommand: nonsense" "$out"
aidc audit list; has "the records: it has none, and that is said" "desk: no record is kept" "$out"
aidc storage check; has "the disks: not checked, and that is said" "not checked: its sessions have no container" "$out"
aidc status; has "it is counted" "1 on desk" "$out"
aidc login desk --check; eq "it needs no login" 0 "$rc"

echo "=== a prompt ==="
aidc send demo 'add a  test for $HOME "now"'; eq "sent" 0 "$rc"; until_says 'DID: add a  test for $HOME "now"' logs demo && ok "...as it was written" || no "...as it was written" "$out"
out=$(printf 'one\ntwo\003\n' | bash "$A" send demo - 2>&1); until_says "DID: one two" logs demo && ok "from stdin, as one message, and no key in it is pressed" || no "from stdin" "$out"
aidc send demo '!rm -rf .'; eq "a command Claude would run unasked" 2 "$rc"; has "...is not sent" "runs without asking" "$out"
# As a person's `aidc send`, as its stdin, and as aidc's server sends one (+send, over --here).
for c in '\000' '\033' ' \n\t' '\u200b' '\ufeff' '\u2060' '\u2800' '\u3164'; do
    out=$(printf "${c}!touch $T/ran" | bash "$A" send demo - 2>&1); eq "...nor behind $c" 2 $?
    out=$(printf "${c}!touch $T/ran" | bash "$A" --here tmux=desk +send demo 2>&1); rc=$?; eq "...and not for aidc's server" "0 command" "$rc $out"
done
out=$(printf 'two\n!touch %s\nlines' "$T/ran" | bash "$A" send demo - 2>&1); until_says "DID: two !touch $T/ran lines" logs demo && ok "a later line is no command: it is one line" || no "a later line is no command: it is one line" "$out"
aidc logs demo; hasnt "...none of them went in" "DID: !" "$out"; [ ! -e "$T/ran" ] && ok "...and nothing ran" || no "...and nothing ran" ""
touch "$HOME/keep-working"; aidc send demo work hard; eq "sent" 0 "$rc"; aidc send demo more; eq "while Claude works it is not" 3 "$rc"; has "...and why" "Claude is working in demo" "$out"; aidc status demo; has "status says so" "Claude:     working" "$out"; rm "$HOME/keep-working"
until_says "waiting for a prompt" status demo
aidc send demo ask me; aidc send demo more; eq "nor while it asks something" 3 "$rc"; has "...and who can answer" "waiting for you to answer a permission question: aidc attach demo" "$out"
tmux -S "$SOCKET" send-keys -t main:claude Escape; until_says "waiting for a prompt" status demo
tmux -S "$SOCKET" send-keys -t main:claude 'my own words'; sleep 0.5; aidc send demo more; eq "nor over what somebody typed" 3 "$rc"; has "...and why" "text in its input box that nobody sent" "$out"
aidc logs demo; hasnt "...none of them went in" "DID: more" "$out"
tmux -S "$SOCKET" send-keys -t main:claude Enter; sleep 0.5
tmux -S "$SOCKET" send-keys -t main:claude '/exit' Enter; until_says "not running" status demo && ok "Claude ended: status says so" || no "Claude ended: status says so" "$out"
aidc send demo "touch $T/ran"; eq "a shell is not given a prompt" 3 "$rc"; sleep 0.3; [ ! -e "$T/ran" ] && ok "...it would have run it" || no "...it would have run it" ""

touch "$HOME/new-folder"; aidc create fresh --on desk --repo "$HOME/code/app"; eq "a folder new to Claude" 0 "$rc"; has "...create says what it asks first" "Claude first asks whether you trust this folder" "$out"
aidc send fresh hello; eq "...a prompt waits for the answer" 3 "$rc"; has "...and says for what" "asking whether you trust this folder: open it and answer, aidc attach fresh" "$out"
tmux -S "${SOCKET%/*}/fresh.sock" send-keys -t main:claude Enter; until_says "waiting for a prompt" status fresh && ok "...once it is answered it takes one" || no "...once it is answered it takes one" "$out"
aidc kill fresh; rm "$HOME/new-folder"

echo "=== Claude has no login ==="
touch "$HOME/not-logged-in"; aidc create out --on desk --repo "$HOME/code/app"; eq "it is made" 0 "$rc"
has "...and create says at once what to do" "Claude is not logged in, and answers nothing: open it and type /login, aidc attach out" "$out"; hasnt "...with no word of a Mac" "macOS" "$out"
aidc send out hello; eq "no prompt goes in" 3 "$rc"; has "...and why" "not sent: Claude in out is not logged in" "$out"
aidc logs out; hasnt "...none did" "DID: hello" "$out"
aidc status out; has "status says it" "Claude:     not logged in" "$out"; aidc list; has "...and list" "not logged in" "$(grep '^out ' <<<"$out")"
mkdir -p "$HOME/.claude"; echo '{"claudeAiOauth":{}}' > "$HOME/.claude/.credentials.json"
aidc send out hello; eq "a login that came since is used, whatever the row still says" 0 "$rc"; until_says "DID: hello" logs out && ok "...it went in" || no "...it went in" "$out"
rm "$HOME/not-logged-in"; touch "$HOME/login-ended"; aidc send out again; until_says "its login has ended" status out && ok "one that ended: status says it" || no "one that ended: status says it" "$out"
aidc list; has "...and list" "login ended" "$(grep '^out ' <<<"$out")"
rm "$HOME/login-ended"; aidc send out "once more"; eq "...a prompt goes in, which is how Claude finds a new one" 0 "$rc"; has "...with a word on it" "login there had ended" "$out"; until_says "DID: once more" logs out && ok "...and it is answered" || no "...and it is answered" "$out"
aidc kill out; rm "$HOME/.claude/.credentials.json"

echo "=== aidc is updated while a session runs ==="
# As an update does it: a new folder beside the old one, the name on the PATH moved, the old one deleted.
mkdir -p "$T/v1/mcp" "$T/path"; cp -R "$AIDC_ROOT/scripts" "$AIDC_ROOT/VERSION" "$T/v1/"; cp -R "$AIDC_ROOT/mcp/src" "$T/v1/mcp/"
cp -R "$T/v1" "$T/v2"; ln -s "$T/v1/scripts/aidc" "$T/path/aidc"
out=$(bash "$T/path/aidc" create kept --on desk --repo "$HOME/code/app" 2>&1 </dev/null); eq "made by the version before" 0 $?
until_says "waiting for a prompt" status kept
ln -sfn "$T/v2/scripts/aidc" "$T/path/aidc"; rm -rf "${T:?}/v1"
events() { find "${SOCKET%/*}/kept.notes/hook-events" -name '*.json' | wc -l | tr -d ' '; }
before=$(events); aidc send kept hello; eq "a prompt goes in" 0 "$rc"; until_says "DID: hello" logs kept && ok "...and no hook refuses it" || no "...and no hook refuses it" "$out"
for _ in $(seq 1 20); do [ "$(events)" -ge $((before + 2)) ] && break; sleep 0.1; done
eq "...its events are still reported" $((before + 2)) "$(events)"
hook=$(grep -o '{"hooks.*' "$HOME/claude.started" | head -n1 | python3 -c 'import json,sys; print(json.JSONDecoder().raw_decode(sys.stdin.read())[0]["hooks"]["Stop"][0]["hooks"][0]["command"])')
gone=$(python3 -c 'import shlex,sys; w=shlex.split(sys.argv[1]); w[4]="/nonexistent/python3"; print(shlex.join(w))' "$hook")
before=$(events); echo '{"hook_event_name":"Stop"}' | sh -c "$gone"; eq "the Python it was made with is gone too: 0" 0 $?; eq "...and another one reports" $((before + 1)) "$(events)"
aidc kill kept; out=$(echo '{}' | sh -c "$hook" 2>&1); eq "with the session's own folder gone: still 0, and silent" "0 " "$? $out"
# ~/.ssh/authorized_keys names aidc as the PATH has it, so what the server asks is run by the new version.
line=$(cd "$AIDC_ROOT/scripts/lib" && python3 -Bc 'import runthere; print(runthere.there(["aidc", "--served", "tmux=desk"]))')
hasnt "the line for aidc's server names no version's folder" "$T" "$line"; hasnt "...nor this one" "$AIDC_ROOT" "$line"

echo "=== attach ==="
person() { tmux -f /dev/null -L people new-session -d -s "$1" -x 100 -y 20 "bash '$A' attach demo $2 2>'$T/$1.out'; echo \$? > '$T/$1.rc'"; }
there() { tmux -S "$SOCKET" list-clients -t main 2>/dev/null | grep -c .; }
wait_for() { for _ in $(seq 1 50); do [ "$(eval "$1")" = "$2" ] && return 0; sleep 0.1; done; return 1; }
person ann ""; wait_for there 1 && ok "a terminal, from inside another tmux too" || no "a terminal" "$(cat "$T/ann.out")"
person bob ""; wait_for "cat '$T/bob.rc' 2>/dev/null" 3 && ok "a second one is asked first" || no "a second one is asked first" "$(cat "$T/bob.out")"; has "...with what to type" "aidc attach demo --share" "$(cat "$T/bob.out")"
person eve --share; wait_for there 2 && ok "--share: both are in" || no "--share: both are in" "$(cat "$T/eve.out")"
aidc logs demo --follow; has "logs are not followed" "aidc attach demo --watch" "$out"

echo "=== kill ==="
aidc kill demo; eq "killed" 0 "$rc"; [ ! -e "$SOCKET" ] && ok "nothing of it is left" || no "nothing of it is left" ""; aidc list; hasnt "...in the list either" "demo " "$out"
has "the user's own tmux goes on" main "$(tmux -L mine list-sessions -F '#{session_name}')"
aidc kill demo --on desk; has "again: there is none" "no such session on desk: demo" "$out"
mkdir -p "$(dirname "$SOCKET")"; python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCKET"
aidc list --on desk; hasnt "a socket left by a restart is no session" "demo " "$out"; aidc create demo --on desk; eq "...and its name is free" 0 "$rc"; aidc kill demo

echo "=== on another machine ==="
aidc connection add lap tmux --ssh lap.example; eq "added" 0 "$rc"; has "it says where" "tmux on the machine at lap.example, with no container" "$out"
aidc connection add mac remote --ssh lap.example; eq "its Docker is another connection" 0 "$rc"
aidc connection use lap; has "it cannot be the default either" "never the default" "$out"
echo "connection: lap" > "$HOME/.config/aidc/config.yaml"; aidc create x; has "...nor by hand" "say --on lap each time" "$out"; rm "$HOME/.config/aidc/config.yaml"
aidc create far --on lap; eq "made" 0 "$rc"; has "in the same folder there" "$OTHER/code/app" "$out"; has "...and what it has not is said" "no filter" "$out"
aidc list; has "marked in the list" "lap (no container)" "$(printf '%s\n' "$out" | grep '^far ')"; eq "...once" 1 "$(printf '%s\n' "$out" | grep -c '^far ')"
until_says "waiting for a prompt" status far && ok "found by name" || no "found by name" "$out"
aidc send far "it's \$5; go"; until_says "DID: it's \$5; go" logs far && ok "a prompt" || no "a prompt" "$out"
aidc send far work; aidc send far more; eq "the exit code comes back" 3 "$rc"
aidc proxy far; eq "what only a container has" 2 "$rc"; has "...is refused under this side's name" "does not apply on lap" "$out"
aidc attach far; has "attach needs a terminal" "terminal" "$out"
aidc kill far; eq "killed" 0 "$rc"; aidc list; hasnt "...and gone" "far " "$out"
mv "$T/bin/claude" "$T/claude"; aidc create far --on lap; has "no Claude there" "Claude Code is not installed on lap" "$out"; mv "$T/claude" "$T/bin/claude"

echo "=== the same list on the other machine ==="
mkdir -p "$OTHER/.config/aidc/synced"; cp "$HOME/.config/aidc/synced/"connection-*.yaml "$OTHER/.config/aidc/synced/"
out=$(HOME="$OTHER" bash "$A" connection list 2>&1); has "its own tmux, by the name it has here" "lap                  tmux               this machine: answers" "$out"
has "one with no address is said, with what to type" "aidc connection add desk tmux --ssh HOST" "$out"

echo ""; echo "tmux sessions: passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
