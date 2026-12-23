#!/usr/bin/env bash
# Unit test for scripts/lib/attach.sh (CLI-31): aidc attach never disconnects anyone unasked.
#
# It runs the REAL program aidc runs in the container against a real tmux server of its own.
# The people are windows of a second private server, each running an attach. That the commands of
# both backends run this program is in test-docker-git.sh, test-k8s-git.sh and
# test-k8s-session.sh; the Docker session's own command is checked here with a stand-in docker.
#
# Without tmux only that part is skipped. The sockets live under a short mktemp dir in /tmp: a unix
# socket path longer than 108 bytes cannot be used.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
export AIDC_SCRIPTS="$AIDC_ROOT/scripts"
PASS=0 FAIL=0

T="$(mktemp -d /tmp/aidc-attach.XXXXXX)"
export LANG=C.UTF-8
inner() { env -u TMUX TMUX_TMPDIR="$T/in" tmux "$@"; }
outer() { env -u TMUX TMUX_TMPDIR="$T/out" tmux "$@"; }
cleanup() { outer kill-server 2>/dev/null; inner kill-server 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/in" "$T/out" "$T/bin" "$T/fake"

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1 ($2)"; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "want '$2' in '$3'" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want '$2', got '$3'"; fi; }

# person <name> <mode> [<columns>]: someone at a terminal running the attach. What it prints and
# its exit status are kept in $T/<name>.out and .rc once it ends.
cat > "$T/run.sh" <<'S'
#!/usr/bin/env bash
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
. "$AIDC_SCRIPTS/lib/attach.sh"
unset TMUX; export TMUX_TMPDIR="$T_DIR/in"
"${AIDC_ATTACH_CMD[@]}" "$2" "aidc attach demo" 2>"$T_DIR/$1.out"
echo $? > "$T_DIR/$1.rc"
S
person() {
    rm -f "$T/$1.out" "$T/$1.rc"
    outer new-session -d -s "$1" -x "${3:-100}" -y 20 "T_DIR='$T' AIDC_SCRIPTS='$AIDC_SCRIPTS' bash '$T/run.sh' $1 $2"
    settle "$1"
}
# settle <name>: until the person is attached or their command has ended.
settle() {
    local i before
    before=${CLIENTS:-0}
    for i in $(seq 1 50); do
        [ ! -f "$T/$1.rc" ] || break
        [ "$(there)" -le "$before" ] || break
        sleep 0.1
    done
    sleep 0.2; CLIENTS=$(there)
}
there() { inner list-clients -t main 2>/dev/null | grep -c .; }
gone() { for _ in $(seq 1 30); do [ ! -f "$T/$1.rc" ] || return 0; sleep 0.1; done; return 1; }

if ! command -v tmux >/dev/null 2>&1; then
    echo "  SKIP: the parts on a real tmux server (tmux not installed)"
else
echo "=== attach never takes over unasked ==="
inner -f /dev/null new-session -d -s main -x 100 -y 20 "cat > '$T/typed'"
CLIENTS=0
person ann ask
eq "nobody there: a plain attach goes in" 1 "$(there)"
person bob ask
gone bob; eq "somebody there: a plain attach is refused" 3 "$(cat "$T/bob.rc")"
out=$(cat "$T/bob.out")
has "...saying someone is, and since when" "another terminal is connected (last used less than a minute ago), so nothing was changed" "$out"
for s in share watch take-over; do has "...with the command for --$s" "aidc attach demo --$s" "$out"; done
eq "...and they are still connected" 1 "$(there)"

echo "=== --share ==="
person cat share
eq "--share joins them" 2 "$(there)"
outer send-keys -t ann -l "from-ann "; outer send-keys -t cat -l "from-cat"; outer send-keys -t cat Enter; sleep 0.4
eq "both can type in the same window" "from-ann from-cat" "$(cat "$T/typed")"
person dan ask
gone dan; has "with two there, the refusal counts them" "2 other terminals are connected" "$(cat "$T/dan.out")"

echo "=== --take-over ==="
person eve take
sleep 0.3; eq "--take-over leaves only the one who asked" 1 "$(there)"
gone ann && gone cat; eq "...the others' attach ended" "0 0" "$(cat "$T/ann.rc") $(cat "$T/cat.rc")"

echo "=== --watch ==="
before=$(inner display-message -p -t main '#{window_width}')
CLIENTS=1; person fay watch 40
eq "--watch joins them" 2 "$(there)"
outer send-keys -t fay -l "nope"; outer send-keys -t fay Enter; sleep 0.4
eq "...and cannot type" "from-ann from-cat" "$(cat "$T/typed")"
eq "...nor change the window's size, from a smaller terminal" "$before" "$(inner display-message -p -t main '#{window_width}')"
outer kill-session -t eve; sleep 0.4; CLIENTS=$(there)
person gus ask
eq "someone who only watches is in nobody's way: a plain attach goes in, and they stay" 2 "$(there)"
fi

echo "=== the switches ==="
args() { bash -c 'die() { echo "error: $*"; exit 1; }; . "$AIDC_SCRIPTS/lib/attach.sh"; aidc_attach_args "$@"; echo "$ATTACH_MODE:$ATTACH_NAME"' _ "$@"; }
eq "none: ask" "ask:demo" "$(args demo)"
eq "--take-over" "take:demo" "$(args demo --take-over)"
eq "before the name" "watch:demo" "$(args --watch demo)"
has "two different ones are refused" "error: give one of" "$(args demo --share --watch)"
has "an unknown one is refused" "error: unknown option: --shared" "$(args demo --shared)"
has "two sessions are refused" "error: aidc attach takes one session" "$(args demo other)"

echo "=== how long ago the other terminal was used ==="
printf '#!/bin/sh\n[ "$1" = list-clients ] && echo "$CLIENT_LINES"\nexit 0\n' > "$T/fake/tmux"; chmod +x "$T/fake/tmux"   # its own folder: cleanup needs the real one
ago() { # <seconds>...: the refusal with terminals last used that long ago
    local now lines="" s; now=$(date +%s)
    for s in "$@"; do lines="${lines}0:$((now - s)) "; done
    CLIENT_LINES="$lines" PATH="$T/fake:$PATH" bash -c '. "$AIDC_SCRIPTS/lib/attach.sh"; "${AIDC_ATTACH_CMD[@]}" ask "aidc attach demo"' 2>&1
}
has "minutes" "last used 25 min ago" "$(ago 1510)"
has "hours, for the laptop that went to sleep" "last used 9 hours ago" "$(ago 33000)"
has "of several, the one used last" "2 other terminals are connected (last used 5 min ago)" "$(ago 33000 310)"

echo "=== a Docker session's command ==="
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/docker.log"\n[ "$1" = ps ] && echo aidc-demo-dev\nexit 0\n' "$T" > "$T/bin/docker"
chmod +x "$T/bin/docker"
export PATH="$T/bin:$PATH"
[ "$(command -v docker)" = "$T/bin/docker" ] || { echo "FATAL: the stand-in docker is not first on PATH"; exit 1; }
mkdir -p "$T/home"
HOME="$T/home" bash "$AIDC_SCRIPTS/cmd-attach.sh" demo --take-over >/dev/null 2>&1
has "it runs as the session's user in its dev container" "exec -it -u vscode aidc-demo-dev sh -c" "$(cat "$T/docker.log")"
has "...with the switch" "aidc-attach take aidc attach demo" "$(cat "$T/docker.log")"
HOME="$T/home" AIDC_ATTACH_BACKEND=" --backend docker" bash "$AIDC_SCRIPTS/cmd-attach.sh" demo >/dev/null 2>&1
has "...and offers commands that name the backend given" "aidc-attach ask aidc attach demo --backend docker" "$(cat "$T/docker.log")"

echo
echo "attach: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
