#!/usr/bin/env bash
# Unit test for when the dev image's aidc-claude wrapper resumes the project's
# conversation (--continue). The interactive agent resumes; a headless run
# (--print / -p, which is how session_invoke and session_invoke_async start Claude)
# never does. The orchestrator, 2026-10-22: every session_invoke resumed the resident agent's
# conversation, a huge context, and could act on its work, while the tool promised a
# fresh Claude.
#
# No Docker required: the wrapper's body is cut from .devcontainer/Dockerfile and
# run against a stub `claude` that records its arguments, with the resume check
# sourced from the repo's claude-state-install.sh instead of the image path.
# Scratch lives under tests/scratch/ (gitignored).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/aidc-claude-resume-unit-$$"
PASS=0
FAIL=0
cleanup() { rm -rf "$SCRATCH" 2>/dev/null || true; }
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

assert() {
    local desc="$1" cmd="$2"
    if eval "$cmd" >/dev/null 2>&1; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc"; echo "        cmd: $cmd"; FAIL=$((FAIL + 1))
    fi
}

HOMEDIR="$SCRATCH/home"
PROJECT="$SCRATCH/repo"
mkdir -p "$HOMEDIR/.local/bin" "$PROJECT"
WRAPPER="$SCRATCH/aidc-claude"
# The heredoc body between `RUN cat > /usr/local/bin/aidc-claude <<'EOF'` and EOF.
awk '/^RUN cat > \/usr\/local\/bin\/aidc-claude <<.EOF./ {on = 1; getline; next}
     on && /^EOF$/ {exit} on {print}' "$AIDC_ROOT/.devcontainer/Dockerfile" \
    | sed -e "s#/usr/local/bin/aidc-claude-state-install.sh#$AIDC_ROOT/.devcontainer/claude-state-install.sh#" \
          -e "s#/opt/aidc/messaging#$SCRATCH/messaging#" \
          -e "s#/usr/local/bin/aidc-claude-lease#$AIDC_ROOT/.devcontainer/claude-lease.sh#" \
          -e "s#/usr/local/bin/aidc-claude-plugins.sh#$AIDC_ROOT/.devcontainer/claude-plugins.sh#" \
    > "$WRAPPER"
assert "the wrapper body was found in the Dockerfile" "grep -q 'exec \"\${HOME}/.local/bin/claude\"' '$WRAPPER'"
SEEN="$SCRATCH/seen"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s"\n' "$SEEN" > "$HOMEDIR/.local/bin/claude"
chmod +x "$WRAPPER" "$HOMEDIR/.local/bin/claude"

# A conversation the project could resume.
CONV="$HOMEDIR/.claude/projects/$(printf '%s' "$PROJECT" | LC_ALL=C sed 's/[^a-zA-Z0-9]/-/g')"
mkdir -p "$CONV"
printf '{"type":"user","message":{"role":"user","content":"hi"}}\n' > "$CONV/s1.jsonl"

run() { (cd "$PROJECT" && HOME="$HOMEDIR" "$@" bash "$WRAPPER" "${ARGS[@]}") ; }

echo "[1/5] the interactive agent resumes"
ARGS=()
run env
assert "a bare launch with a conversation to resume gets --continue" "grep -qx -- --continue '$SEEN'"
run env AIDC_CLAUDE_RESUME=false
assert "AIDC_CLAUDE_RESUME=false turns it off" "! grep -qx -- --continue '$SEEN'"
echo

echo "[1b] messages: the messaging client's hooks and tools"
PLUGIN="$SCRATCH/messaging/plugin/3tears"; mkdir -p "$PLUGIN"
run env
assert "none when no service is set" "! grep -qx -- --plugin-dir '$SEEN'"
run env AIDC_MESSAGES=1
assert "a service is set: Claude gets them, before the session has joined" "grep -qx -- --plugin-dir '$SEEN' && grep -qx '$PLUGIN' '$SEEN'"
mkdir -p "$HOMEDIR/.3tears-agent-messaging"; echo '{}' > "$HOMEDIR/.3tears-agent-messaging/folders.json"
run env
assert "a session that joined later gets them too" "grep -qx -- --plugin-dir '$SEEN'"
ARGS=(--print x); run env AIDC_MESSAGES=1; ARGS=()
assert "a headless run does not: it is not the agent" "! grep -qx -- --plugin-dir '$SEEN'"
rm -rf "$HOMEDIR/.3tears-agent-messaging"; run env AIDC_MESSAGES=1; rm -rf "$SCRATCH/messaging"; run env AIDC_MESSAGES=1
assert "nor does an image without them" "! grep -qx -- --plugin-dir '$SEEN'"
echo

echo "[2/5] a headless run never resumes"
ARGS=(--print "what does f return?")
run env
assert "--print gets no --continue" "! grep -qx -- --continue '$SEEN'"
assert "and its prompt is passed through whole" "grep -qx 'what does f return?' '$SEEN'"
ARGS=(-p "x")
run env
assert "-p gets no --continue" "! grep -qx -- --continue '$SEEN'"
ARGS=(--print "x")
run env AIDC_CLAUDE_RESUME=true
assert "not even with AIDC_CLAUDE_RESUME=true" "! grep -qx -- --continue '$SEEN'"
echo

echo "[3/5] a cluster session resumes only its own conversation (the history folder is shared)"
OUT="$SCRATCH/transcript-out"; mkdir -p "$OUT"
printf '{"type":"user","message":{"role":"user","content":"theirs"}}\n' > "$CONV/other.jsonl"
touch -d '2 minutes ago' "$CONV/s1.jsonl"
ARGS=()
run env AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT="$OUT"
assert "a new session (nothing of its own yet) starts a new conversation: no --continue, no --resume" \
    "! grep -qx -- --continue '$SEEN' && ! grep -qx -- --resume '$SEEN'"
echo s1.jsonl > "$OUT/own-transcripts"
run env AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT="$OUT"
assert "its own newest conversation is resumed by id, though another session's is newer" \
    "grep -qx -- --resume '$SEEN' && grep -qx s1 '$SEEN' && ! grep -qx -- --continue '$SEEN'"
printf '{"cost":1}\n' > "$CONV/s2.jsonl"; echo s2.jsonl >> "$OUT/own-transcripts"
run env AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT="$OUT"
assert "a newer one of its own with no message is skipped" "grep -qx s1 '$SEEN'"
printf '{"machine":"mac","until_s":%s}' "$(( $(date +%s) + 600 ))" > "$CONV/s1.aidc-lease"
run env AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT="$OUT" AIDC_LEASE_MACHINE=cluster/s
assert "its own conversation open on another machine right now (its lease) is not resumed" "! grep -qx -- --resume '$SEEN'"
rm -f "$CONV/s1.aidc-lease"
ARGS=(--print x)
run env AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT="$OUT"
assert "a headless run still resumes nothing" "! grep -qx -- --resume '$SEEN'"
echo

echo "[4/5] the conversation named at create (aidc create --conversation) is taken up once"
ARGS=()
CFG="$HOMEDIR/.claude"
N="AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT=$OUT CLAUDE_CONFIG_DIR=$CFG AIDC_CONVERSATION_WAIT=0"
size=$(wc -c < "$CONV/other.jsonl" | tr -d ' ')
# shellcheck disable=SC2086  # one assignment per word
run env $N AIDC_CLAUDE_CONVERSATION="other:$size"
assert "it is resumed by id, though the session wrote another" "grep -qx -- --resume '$SEEN' && grep -qx other '$SEEN'"
# shellcheck disable=SC2086
run env $N AIDC_CLAUDE_CONVERSATION="other:$size"
assert "the next start resumes the session's own newest instead" "grep -qx s1 '$SEEN' && ! grep -qx other '$SEEN'"
rm -f "$CFG/.aidc-conversation-taken"
# shellcheck disable=SC2086
out=$(run env $N AIDC_CLAUDE_CONVERSATION="other:$((size + 1))" 2>&1)
assert "a copy still shorter than the one named is not resumed" "! grep -qx other '$SEEN'"
assert "...and how to take it up later is said" "printf '%s' \"\$out\" | grep '/resume other' >/dev/null"
rm -f "$CFG/.aidc-conversation-taken"
( sleep 3; printf '{"type":"user"}\n' >> "$CONV/other.jsonl" ) &
run env AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT="$OUT" CLAUDE_CONFIG_DIR="$CFG" AIDC_CONVERSATION_WAIT=20 \
    AIDC_CLAUDE_CONVERSATION="other:$((size + 5))" 2>/dev/null
wait
assert "one still syncing is waited for, then resumed" "grep -qx other '$SEEN'"
rm -f "$CFG/.aidc-conversation-taken"
printf '{"machine":"mac","until_s":%s}' "$(( $(date +%s) + 600 ))" > "$CONV/other.aidc-lease"
# shellcheck disable=SC2086,SC2034  # one assignment per word; out is read in the assert below
out=$(run env $N AIDC_LEASE_MACHINE=cluster/s AIDC_CLAUDE_CONVERSATION="other:1" 2>&1)
assert "one open on another machine is not resumed, and where is said" \
    "! grep -qx other '$SEEN' && printf '%s' \"\$out\" | grep 'open on mac' >/dev/null"
rm -f "$CFG/.aidc-conversation-taken"
# shellcheck disable=SC2086  # one assignment per word
run env $N AIDC_BACKEND=docker AIDC_CLAUDE_CONVERSATION="other:1" 2>/dev/null
assert "refused on Docker: no other conversation is continued instead" "! grep -qxE -- '--continue|--resume' '$SEEN'"
rm -f "$CFG/.aidc-conversation-taken"
( sleep 3; rm -f "$CONV/other.aidc-lease" ) &
run env AIDC_BACKEND=kubernetes AIDC_TRANSCRIPT_OUT="$OUT" CLAUDE_CONFIG_DIR="$CFG" AIDC_CONVERSATION_WAIT=20 \
    AIDC_CLAUDE_CONVERSATION="other:1" 2>/dev/null
wait
assert "one just closed elsewhere, its lease's removal still syncing, is waited for" "grep -qx other '$SEEN'"
rm -f "$CONV/other.aidc-lease" "$CFG/.aidc-conversation-taken"
ARGS=(--print x)
# shellcheck disable=SC2086
run env $N AIDC_CLAUDE_CONVERSATION="other:1"
assert "a headless run neither resumes it nor uses it up" \
    "! grep -qx -- --resume '$SEEN' && [ ! -e '$CFG/.aidc-conversation-taken' ]"
echo

echo "[5/5] what aidc create hands over (aidc_conversation_spec)"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
# shellcheck source=../../scripts/lib/claude-state.sh
. "$AIDC_ROOT/scripts/lib/claude-state.sh"
LEASE="$AIDC_ROOT/.devcontainer/claude-lease.sh"
printf '{"cost":1}\n' > "$CONV/empty.jsonl"
touch -d '1 minute ago' "$CONV/other.jsonl"
size=$(wc -c < "$CONV/other.jsonl" | tr -d ' ')
assert "latest: the newest that holds a message, and its size" \
    "[ \"\$(aidc_conversation_spec '$CONV' latest '$LEASE' demo)\" = 'other:$size' ]"
assert "an id this machine does not hold (a typo) fails" "! aidc_conversation_spec '$CONV' elsewhere '$LEASE' demo"
printf '{"type":"user"}\n' > "$CONV/other.sync-conflict-20261222-1-ABC.jsonl"
assert "latest passes over a copy Syncthing set aside" \
    "[ \"\$(aidc_conversation_spec '$CONV' latest '$LEASE' demo)\" = 'other:$size' ]"
assert "latest with no conversation here fails" "! aidc_conversation_spec '$SCRATCH/none' latest '$LEASE' demo"
assert "an id that is a path fails" "! aidc_conversation_spec '$CONV' ../other '$LEASE' demo"
printf '{"machine":"%s","until_s":%s}' "$(hostname)" "$(( $(date +%s) + 600 ))" > "$CONV/other.aidc-lease"
assert "one open on this very machine is refused" "! aidc_conversation_spec '$CONV' other '$LEASE' demo"
echo

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
