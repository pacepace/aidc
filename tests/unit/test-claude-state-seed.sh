#!/usr/bin/env bash
# Unit test for the ~/.claude.json seed filter (scripts/lib/claude-state.sh).
#
# The dev container owns its Claude config directory and logs in on its own.
# The only thing it takes from the host's ~/.claude.json is onboarding state
# plus this project's trust entry -- never the host's account and never another
# project's state. This test pins that boundary against the shipped filter.
#
# No Docker required. Hygiene: scratch lives under tests/scratch/ (gitignored).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

SCRATCH="$AIDC_ROOT/tests/scratch/claude-state-unit-$$"
PASS=0
FAIL=0
cleanup() { rm -rf "$SCRATCH" 2>/dev/null || true; }
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH"
# docker and kubectl first on PATH are stubs, or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/stub-bin"

# shellcheck source=../../scripts/lib/claude-state.sh
. "$AIDC_ROOT/scripts/lib/claude-state.sh"

assert() {
    local desc="$1" cmd="$2"
    if eval "$cmd" >/dev/null 2>&1; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc"; echo "        cmd: $cmd"; FAIL=$((FAIL + 1))
    fi
}

HOST="$SCRATCH/claude.json"
cat > "$HOST" <<'EOF'
{
  "hasCompletedOnboarding": true,
  "theme": "dark",
  "editorMode": "vim",
  "numStartups": 42,
  "cachedFeatureFlags": {"a": true},
  "additionalModelCostsCache": {"m": 1},
  "oauthAccount": {"emailAddress": "someone@example.com", "organizationUuid": "org-1"},
  "primaryApiKey": "sk-ant-api03-not-for-the-container",
  "customApiKeyResponses": {"approved": ["abcd"]},
  "mcpServers": {"corp": {"command": "x", "env": {"CORP_TOKEN": "hunter2"}}},
  "someFutureAccessToken": "leak",
  "claudeCodeFirstTokenDate": "2026-01-01",
  "projects": {
    "/code/org/app": {"hasTrustDialogAccepted": true, "allowedTools": ["Bash"],
                      "history": [{"display": "host prompt text"}],
                      "mcpServers": {"proj": {"command": "y", "env": {"K": "v"}}}},
    "/code/org/lib": {"hasTrustDialogAccepted": true},
    "/code/org/app/sub": {"hasTrustDialogAccepted": true},
    "/code/other": {"hasTrustDialogAccepted": true, "history": [{"display": "secret prompt"}]},
    "/code/org": {"hasTrustDialogAccepted": true}
  }
}
EOF

echo "[1/3] single-repo session (workspace == repo)"
OUT="$SCRATCH/single.json"
aidc_claude_state_seed "$HOST" /code/org/app /code/org/app > "$OUT"
assert "output is valid JSON" "jq -e . '$OUT'"
assert "onboarding state is kept" "jq -e '.hasCompletedOnboarding == true and .theme == \"dark\" and .editorMode == \"vim\"' '$OUT'"
assert "host account is dropped" "jq -e 'has(\"oauthAccount\") | not' '$OUT'"
assert "API key, approved-key hashes and user MCP servers are dropped" \
    "jq -e '(has(\"primaryApiKey\") or has(\"customApiKeyResponses\") or has(\"mcpServers\")) | not' '$OUT'"
assert "a key that merely LOOKS like a secret is dropped too (name pattern)" \
    "jq -e '(has(\"someFutureAccessToken\") or has(\"claudeCodeFirstTokenDate\")) | not' '$OUT'"
assert "Claude's caches are dropped (they outgrew what a kubectl apply can carry)" \
    "jq -e '[keys[] | test(\"cache\"; \"i\")] | any | not' '$OUT'"
assert "no remaining top-level key matches the secret-name pattern" \
    "jq -e '[keys[] | test(\"apikey|token|secret|credential|password|oauth|mcp\"; \"i\")] | any | not' '$OUT'"
assert "this repo's prompt history is not copied" \
    "jq -e '.projects[\"/code/org/app\"] | has(\"history\") | not' '$OUT'"
assert "this repo's project-scope MCP servers are not copied" \
    "jq -e '.projects[\"/code/org/app\"] | has(\"mcpServers\") | not' '$OUT'"
assert "this repo's allowed-tools list is kept" \
    "jq -e '.projects[\"/code/org/app\"].allowedTools == [\"Bash\"]' '$OUT'"
assert "this repo's project entry is kept" "jq -e '.projects[\"/code/org/app\"].hasTrustDialogAccepted == true' '$OUT'"
assert "a subdirectory of the repo is kept" "jq -e '.projects | has(\"/code/org/app/sub\")' '$OUT'"
assert "a sibling project is dropped" "jq -e '.projects | has(\"/code/org/lib\") | not' '$OUT'"
assert "an unrelated project (with history) is dropped" "jq -e '.projects | has(\"/code/other\") | not' '$OUT'"
assert "the parent directory is dropped" "jq -e '.projects | has(\"/code/org\") | not' '$OUT'"
echo

echo "[2/3] workspace session (siblings mounted)"
OUT="$SCRATCH/ws.json"
aidc_claude_state_seed "$HOST" /code/org/app /code/org > "$OUT"
assert "repo, siblings and the workspace root are kept" \
    "jq -e '(.projects | keys | sort) == [\"/code/org\",\"/code/org/app\",\"/code/org/app/sub\",\"/code/org/lib\"]' '$OUT'"
assert "unrelated project still dropped" "jq -e '.projects | has(\"/code/other\") | not' '$OUT'"
assert "host account still dropped" "jq -e 'has(\"oauthAccount\") | not' '$OUT'"
echo

echo "[3/3] edge cases"
printf '{"hasCompletedOnboarding": true}' > "$SCRATCH/noprojects.json"
assert "a file with no projects key yields an empty projects map" \
    "aidc_claude_state_seed '$SCRATCH/noprojects.json' /r /r | jq -e '.projects == {}'"
printf 'not json' > "$SCRATCH/bad.json"
assert "unparseable input fails (caller falls back to in-container onboarding)" \
    "! aidc_claude_state_seed '$SCRATCH/bad.json' /r /r"
printf '%s' '{"theme":"x","projects":{"/Users/a/r":{"allowedTools":["Bash"]},"/Users/a/r/sub":{},"/Users/a/r2":{},"/o":{}}}' > "$SCRATCH/rekey.json"
assert "rekey moves the project and its subfolders to the other path, nothing else" \
    "[ \"\$(aidc_claude_state_rekey /Users/a/r /home/a/r < '$SCRATCH/rekey.json' | jq -c .)\" = '{\"theme\":\"x\",\"projects\":{\"/home/a/r\":{\"allowedTools\":[\"Bash\"]},\"/home/a/r/sub\":{},\"/Users/a/r2\":{},\"/o\":{}}}' ]"
assert "rekey to the same path changes nothing" \
    "[ \"\$(aidc_claude_state_rekey /Users/a/r /Users/a/r < '$SCRATCH/rekey.json' | jq -c .)\" = \"\$(jq -c . '$SCRATCH/rekey.json')\" ]"
echo

echo "passed: $PASS"
echo "failed: $FAIL"
[ "$FAIL" -eq 0 ]
