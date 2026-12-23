#!/usr/bin/env bash
# Unit tests for aidc storage setup and move (scripts/lib/storage-move.sh). They move a person's
# conversations, so what is proven is that nothing is lost: at any interruption, on a full disk,
# while something writes, or with a folder that is not the encrypted one.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored), HOME included; docker
# and pgrep are stubs first on PATH, and the tests refuse to run without them.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"; AIDC_SCRIPTS="$AIDC_ROOT/scripts"; export AIDC_ROOT AIDC_SCRIPTS
SCRATCH="$AIDC_ROOT/tests/scratch/storage-move-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
BIN="$SCRATCH/bin"; export HOME="$SCRATCH/home" D_LOG="$SCRATCH/docker.log"
E="$HOME/crypt/aidc"; CFG="$HOME/.config/aidc/config.yaml"
mkdir -p "$BIN" "$HOME"; : > "$D_LOG"
assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}
has() { case "$3" in *"$2"*) assert_eq "$1" 1 1 ;; *) assert_eq "$1" "...$2..." "$3" ;; esac; }
# docker: D_VOLS exist, D_IN are folders in the encrypted one, D_PS is what ps prints, D_COPY=1 a bad copy.
cat > "$BIN/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
case "$1 $2" in
    "info "*) echo Ubuntu ;;
    "volume ls") [ -z "${D_DOWN:-}" ] || exit 1; printf '%s\n' ${D_VOLS:-} ;;
    "volume inspect") v="${!#}"; case " ${D_VOLS:-} " in *" $v "*) ;; *) exit 1 ;; esac
        case " ${D_IN:-} " in *" $v "*) echo "$HOME/crypt/aidc/docker/_shared/$v" ;; *) echo "<no value>" ;; esac ;;
    "ps "*) printf '%b' "${D_PS:-}" ;;
    "run "*) case "$*" in *" sh compare") exit "${D_COPY:-0}" ;; esac ;;
esac
STUB
# shellcheck disable=SC2016  # the stub's own variables
printf '#!/usr/bin/env bash\ncase " ${RUNS:-} " in *" ${!#} "*) echo 123 ;; *) exit 1 ;; esac\n' > "$BIN/pgrep"
chmod +x "$BIN"/*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$BIN"
for t in docker pgrep; do [ "$(command -v "$t")" = "$BIN/$t" ] || { echo "refusing to run: $t is not the stub"; exit 1; }; done
unset AIDC_HOST_HOME AIDC_MCP_MOUNTS AIDC_MCP_STATE_HOST AIDC_STORAGE_VOLUMES DOCKER_HOST XDG_STATE_HOME XDG_CONFIG_HOME AIDC_AUDIT_DIR
# shellcheck source=../../scripts/docker/storage.sh
. "$AIDC_SCRIPTS/docker/storage.sh"
# shellcheck source=../../scripts/lib/storage-move.sh
. "$AIDC_SCRIPTS/lib/storage-move.sh"
aidc_enc_path() { case "$1" in "$HOME/crypt"*) echo "yes a test disk" ;; *) echo "no a plain disk" ;; esac; }
aidc_enc_docker() { echo "no a plain disk"; }
AIDC_VERSION_TAG=v0
move() { OUT=$(load_config; aidc_storage_move "${2:-0}" 2>&1 <<<"$1"); RC=$?; }
home() { # a home as it is before a move
    rm -rf "$HOME"; mkdir -p "$HOME/.claude/projects/r" "$HOME/aidc-audit/s" "$HOME/.local/state/aidc-mcp" "$HOME/.local/state/syncthing" "$E" "$(dirname "$CFG")"
    echo talk > "$HOME/.claude/projects/r/a b.jsonl"; ln -s r "$HOME/.claude/projects/alias"; echo '{}' > "$HOME/.claude.json"; chmod 600 "$HOME/.claude.json"
    echo t > "$HOME/aidc-audit/s/log"; echo m > "$HOME/.local/state/aidc-mcp/x"; echo d > "$HOME/.local/state/syncthing/config.xml"
    : > "$E/.aidc-storage"; printf 'storage:\n  encrypted_dir: ~/crypt/aidc\n' > "$CFG"
}

echo "=== setup ==="
setup() { OUT=$(aidc_storage_setup "$@" 2>&1 <<<"${ANS:-}"); RC=$?; }
mkdir -p "$HOME/crypt" "$HOME/plain"
setup; assert_eq "no folder named, none set: refused" 1 "$RC"
setup crypt/aidc; assert_eq "not a full path: refused" 1 "$RC"
setup "$HOME/plain/aidc"; has "a plain disk, or the locked one: refused" "Is its disk unlocked?" "$OUT"
assert_eq "...and nothing made" no "$(if [ -e "$HOME/plain/aidc" ] || [ -e "$CFG" ]; then echo yes; else echo no; fi)"
mkdir -p "$(dirname "$CFG")"; printf 'profile: node' > "$CFG"
setup "$HOME/crypt/aidc"; assert_eq "a folder in the encrypted disk" "0 700" "$RC $(stat -c %a "$E" 2>/dev/null || stat -f %Lp "$E")"
assert_eq "...is open now" "open $E" "$(aidc_storage_state)"
assert_eq "...and what the config said before is kept" node "$(aidc_yq .profile "$CFG")"
setup; assert_eq "again changes nothing" "0 1" "$RC $(grep -c encrypted_dir "$CFG")"
setup "$HOME/crypt/other"; has "another one than the config names: refused" "is already $E" "$OUT"
printf 'storage:\n  other: 1\n' > "$CFG"; setup "$HOME/crypt/aidc"; has "a storage section of the user's own is not edited" "add '  encrypted_dir: $E'" "$OUT"
if [ "$(uname -s)" != Darwin ]; then
    rm "$CFG"; uname() { echo Darwin; }
    ANS=n setup "$HOME/crypt/new"; assert_eq "a Mac's own disk, where a locked volume would look the same: asked, no" "1 no" "$RC $([ -e "$HOME/crypt/new" ] && echo yes || echo no)"
    ANS=y setup "$HOME/crypt/new"; assert_eq "...yes" 0 "$RC"
    unset -f uname
fi

echo "=== move ==="
home; before=$(_aidc_storage_list "$HOME/.claude"); move n
assert_eq "the first question, no: nothing is moved" "1 no" "$RC $([ -L "$HOME/.claude" ] && echo yes || echo no)"
for p in .claude .claude.json aidc-audit .local/state/aidc-mcp .local/state/syncthing; do has "...having listed ${p}" "$HOME/$p (" "$OUT"; done
move $'y\nn'; assert_eq "yes, keeping the originals" 0 "$RC"
for p in .claude:claude .claude.json:claude.json aidc-audit:audit .local/state/aidc-mcp:aidc-mcp .local/state/syncthing:syncthing; do
    assert_eq "${p%%:*} is a link into the folder" "$E/${p#*:}" "$(readlink "$HOME/${p%%:*}")"
    assert_eq "...and its original is kept" yes "$([ -e "$HOME/${p%%:*}.before-aidc-storage" ] && echo yes)"
done
assert_eq "everything in it is there, links and names with spaces too" "$before" "$(_aidc_storage_list "$HOME/.claude/.")"
assert_eq "...with its mode" 600 "$(stat -c %a "$E/claude.json" 2>/dev/null || stat -f %Lp "$E/claude.json")"
has "check counts the originals as places" "$HOME/.claude.before-aidc-storage" "$(aidc_enc_places "" "$HOME/aidc-audit")"
move n; has "again: only the question about the originals" "is in $E already" "$OUT"
move y; assert_eq "...yes: they are removed, the copies stay" "0 0 talk" "$RC $(find "$HOME" -name '*.before-aidc-storage' | wc -l | tr -d ' ') $(cat "$HOME/.claude/projects/r/a b.jsonl")"

echo "=== nothing is lost ==="
home; move y 1; : "answers the second question"
home; rm "$E/.aidc-storage"; move y 1
assert_eq "locked: refused, untouched" "1 no" "$RC $([ -L "$HOME/.claude" ] && echo yes || echo no)"
home; RUNS=claude; export RUNS; move y 1; assert_eq "while Claude runs: refused" 1 "$RC"; has "...saying so" "exit every one" "$OUT"
RUNS=syncthing move y 1; has "while Syncthing runs: refused" "Syncthing is running" "$OUT"; unset RUNS
assert_eq "...untouched" no "$([ -L "$HOME/.claude" ] && echo yes || echo no)"
home; r=$(cp() { command cp "$@"; echo more >> "$HOME/.claude/projects/r/a b.jsonl"; }; move n 1; echo "$RC $OUT")
has "something wrote during the copy: refused" "1 " "$r"; has "...saying so" "something is writing there" "$r"
assert_eq "...the original in place, whole" "talk more" "$([ -L "$HOME/.claude" ] || paste -sd' ' "$HOME/.claude/projects/r/a b.jsonl")"
move n 1; assert_eq "...and run again it goes through, past the copy that was left" "0 talk more" "$RC $(paste -sd' ' "$HOME/.claude/projects/r/a b.jsonl")"
home; r=$(df() { printf 'x\nx 1 1 10 1 x\n'; }; move n 1; echo "$OUT"); has "no room: refused" "not enough room" "$r"
home; ln -s ../../elsewhere "$HOME/.claude/projects/out"; move n 1; has "a link that would lead elsewhere: refused, named" "projects/out -> ../../elsewhere" "$OUT"
home; ln -s ../../aidc "$HOME/.claude/projects/r/in"; move n 1; assert_eq "...one that stays inside is not" "0" "$(printf '%s' "$OUT" | grep -c 'lead out')"
home; mkdir "$E/claude"; echo other > "$E/claude/f"; move n 1; has "both there: refused" "cannot tell which is right" "$OUT"
assert_eq "...both kept" "other talk" "$(cat "$E/claude/f" "$HOME/.claude/projects/r/a b.jsonl" | paste -sd' ' -)"
home; mv "$HOME/.claude" "$HOME/mine"; ln -s "$HOME/mine" "$HOME/.claude"; move n 1; has "a link of the user's own: left" "a link of your own" "$OUT"
echo "=== interrupted, then run again ==="
ok() { assert_eq "$1" "0 $E/claude talk" "$RC $(readlink "$HOME/.claude") $(cat "$HOME/.claude/projects/r/a b.jsonl")"; }
home; cp -a "$HOME/.claude" "$E/claude.partial"; rm "$E/claude.partial/projects/r/a b.jsonl"; move n 1; ok "in the copy"
home; cp -a "$HOME/.claude" "$E/claude"; mv "$HOME/.claude" "$HOME/.claude.before-aidc-storage"; move n 1; ok "between moving the original aside and the link"
home; mv "$HOME/.claude" "$HOME/.claude.before-aidc-storage"; move n 1; has "the original aside and no copy: said, not papered over with an empty one" "rename it back" "$OUT"
assert_eq "...no link to nothing" no "$([ -L "$HOME/.claude" ] && echo yes || echo no)"
home; cp -a "$HOME/.claude" "$E/claude"; move n 1; ok "between the copy and moving the original aside"

echo "=== files of aidc's containers' users ==="
# Another user's files cannot be made here: every file is one, and the container's work is logged.
real=$AIDC_STORAGE_AS_ROOT
as_root() {
    echo "$*" >> "$SCRATCH/root.log"
    case "$1" in
        ready) [ -z "${NO_IMAGE:-}" ] ;;
        copy) cp -a "$2/." "$3/" ;;
        compare) [ "$(_aidc_storage_list "$2")" = "$(_aidc_storage_list "$3")" ] ;;
        empty) find "$2" -mindepth 1 -delete ;;
    esac
}
AIDC_STORAGE_AS_ROOT=as_root
id() { echo 99999; }
home; : > "$SCRATCH/root.log"; NO_IMAGE=1 move n 1
has "no container to do it: refused, the folders named" "$HOME/aidc-audit" "$OUT"; assert_eq "...before anything is moved" "1 no" "$RC $([ -L "$HOME/.claude" ] && echo yes || echo no)"
home; mkdir "$E/audit.partial"; echo x > "$E/audit.partial/x"; : > "$SCRATCH/root.log"; move y 1
assert_eq "they are moved, all of them" "0 $E/audit t" "$RC $(readlink "$HOME/aidc-audit") $(cat "$HOME/aidc-audit/s/log")"
assert_eq "...an interrupted copy emptied, then copied, compared, and the original emptied, by the container" "empty copy compare empty" \
    "$(grep "audit" "$SCRATCH/root.log" | awk '{print $1}' | paste -sd' ' -)"
assert_eq "...and nothing of the originals left" 0 "$(find "$HOME" -name '*.before-aidc-storage' | wc -l | tr -d ' ')"
unset -f id; AIDC_STORAGE_AS_ROOT=$real

echo "=== one list of places ==="
for p in .config/syncthing "Library/Application Support/Syncthing"; do
    home; mkdir -p "$HOME/$p"; echo k > "$HOME/$p/key"; move n 1
    has "check counts what is left of ${p}" "$HOME/$p.before-aidc-storage" "$(aidc_enc_places "" "$HOME/aidc-audit")"
    assert_eq "...which moved beside the other sync folder" "0 k d" "$RC $(cat "$HOME/$p/key") $(cat "$HOME/.local/state/syncthing/config.xml")"
done
home; mkdir "$E/claude.partial"; echo x > "$E/claude.partial/x"
r=$(df() { if [ -e "$E/claude.partial" ]; then printf 'x\nx 1 1 10 1 x\n'; else command df "$@"; fi; }; move n 1; echo "$RC")
assert_eq "an interrupted copy does not take the room it needs itself" 0 "$r"

echo "=== Docker's shared volumes ==="
export D_VOLS="aidc-git-home aidc-claude-config other" D_IN="" D_PS=""
home; : > "$D_LOG"; move n 1
assert_eq "copied and compared, replaced by a folder" "0 1" "$RC $(grep -c "volume create .*device=$E/docker/_shared/aidc-git-home aidc-git-home$" "$D_LOG")"
assert_eq "...removed only after the copy" "copy compare volume" "$(grep -oE 'sh (copy|compare)$|^volume rm aidc-git-home' "$D_LOG" | head -3 | sed 's/^sh //;s/ rm.*//' | paste -sd' ' -)"
assert_eq "a volume that is not aidc's is not touched" 0 "$(grep -c 'volume rm other' "$D_LOG")"
home; : > "$D_LOG"; D_COPY=1 move n 1; assert_eq "a copy that differs: refused, no volume removed" "1 0" "$RC $(grep -c 'volume rm' "$D_LOG")"
home; D_PS='s1\n' move n 1; has "a session that runs: refused, named" "session s1" "$OUT"
D_IN="aidc-git-home aidc-claude-config"; : > "$D_LOG"; home; move n 1; assert_eq "already in the folder: left" "0 0" "$RC $(grep -c 'volume rm' "$D_LOG")"
has "Docker's storage: what is in the folder is said, and what is not keeps it from counting as encrypted" "no a plain disk; sessions' homes" "$(aidc_storage_docker)"
assert_eq "Docker does not list its volumes: cannot tell, never a yes" unknown "$(D_DOWN=1 aidc_storage_docker | cut -d' ' -f1)"
assert_eq "Docker's disk cannot be told: said as it is" "unknown Docker does not answer" "$(aidc_enc_docker() { echo "unknown Docker does not answer"; }; aidc_storage_docker)"
D_PS='aidc-git-fix-dev git-fix\n'; has "a session whose name starts like the git container's is a session" "session git-fix" "$(aidc_storage_volumes_busy aidc-git-requests)"
D_VOLS=aidc-git-requests D_IN=""; : > "$D_LOG"; aidc_storage_volumes_move aidc-git-requests >/dev/null 2>&1
assert_eq "...and its container is never removed" 0 "$(grep -c '^rm ' "$D_LOG")"; D_PS=""; D_IN="aidc-git-home aidc-claude-config"; D_VOLS="$D_IN"
D_VOLS="$D_VOLS aidc-old-dev-home"; has "...but not with an old session's volume outside" "no volumes not in your encrypted folder: aidc-old-dev-home" "$(aidc_storage_docker)"

echo
echo "storage move: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
