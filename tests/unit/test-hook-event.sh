#!/usr/bin/env bash
# MCP-46: a session's Claude Code hooks write each event as a file aidc-mcp reads, and the
# session's managed settings install them (keeping the shared plugins).
#
# Runs the shipped scripts (.devcontainer/hook-event.sh, .devcontainer/managed-settings.sh)
# against a temp dir. No Docker. Needs jq.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
HOOK="$AIDC_ROOT/.devcontainer/hook-event.sh"
PASS=0
FAIL=0
check() {
    if [ "$2" = "yes" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1"; FAIL=$((FAIL + 1)); fi
}
S=$(mktemp -d)
trap 'rm -rf "$S"' EXIT
OUT="$S/transcript-out"
mkdir -p "$OUT"
export AIDC_HOOK_EVENTS_DIR="$OUT/hook-events"
# a stand-in tmux: the pane's window is whatever $FAKE_WINDOW says (main:claude by default)
mkdir -p "$S/bin"
cat > "$S/bin/tmux" <<'TMUXSTUB'
#!/usr/bin/env bash
[ "$1" = display-message ] && printf '%s\n' "${FAKE_WINDOW:-main:claude}"
TMUXSTUB
chmod +x "$S/bin/tmux"
export PATH="$S/bin:$PATH" TMUX_PANE="%0"

run_hook() {   # run_hook <json>: the hook's exit code and what it printed
    local out rc
    out=$(printf '%s' "$1" | bash "$HOOK" 2>&1); rc=$?
    printf '%s|%s' "$rc" "$out"
}

echo "=== the writer: one file per event, Claude's input with event and at ==="
r=$(run_hook '{"hook_event_name":"Stop","session_id":"sid-1","last_assistant_message":"done.","stop_hook_active":false}')
check "a Stop event exits 0 and prints nothing (a Stop hook's output can be read as a decision)" \
    "$([ "$r" = "0|" ] && echo yes || echo no)"
files=("$AIDC_HOOK_EVENTS_DIR"/*.json)
check "it wrote one file" "$([ "${#files[@]}" -eq 1 ] && [ -f "${files[0]}" ] && echo yes || echo no)"
ev="${files[0]}"
check "event names the hook" "$([ "$(jq -r .event "$ev")" = "Stop" ] && echo yes || echo no)"
check "at is UTC with milliseconds" \
    "$(jq -r .at "$ev" | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$' >/dev/null && echo yes || echo no)"
check "the hook's own fields are kept: session_id and last_assistant_message" \
    "$([ "$(jq -r '.session_id + "|" + .last_assistant_message' "$ev")" = "sid-1|done." ] && echo yes || echo no)"

sleep 0.01
run_hook '{"hook_event_name":"Notification","session_id":"sid-1","notification_type":"permission_prompt","message":"Claude needs your permission to use Bash"}' >/dev/null
sleep 0.01
run_hook '{"hook_event_name":"UserPromptSubmit","session_id":"sid-1","prompt":"run the tests"}' >/dev/null
echo "=== the hook writer names this Claude's own transcripts (a shared history folder) ==="
OWN_OUT="$S/own-out"; mkdir -p "$OWN_OUT"
(
    export AIDC_HOOK_EVENTS_DIR="$OWN_OUT/hook-events"
    run_hook '{"hook_event_name":"SessionStart","session_id":"sid-9","transcript_path":"/home/vscode/.claude/projects/-home-a-r/sid-9.jsonl"}' >/dev/null
    run_hook '{"hook_event_name":"Stop","session_id":"sid-9","transcript_path":"/home/vscode/.claude/projects/-home-a-r/sid-9.jsonl"}' >/dev/null
    run_hook '{"hook_event_name":"Stop","session_id":"x","transcript_path":"/tmp/../etc/pass wd.jsonl"}' >/dev/null
)
check "own-transcripts names its transcript once, by file name; an odd name is not taken" \
    "$([ "$(cat "$OWN_OUT/own-transcripts" 2>/dev/null)" = sid-9.jsonl ] && echo yes || echo no)"
order=$(for f in "$AIDC_HOOK_EVENTS_DIR"/*.json; do jq -r .event "$f"; done | paste -sd' ' -)
check "names sort in the order the events happened (got: $order)" \
    "$([ "$order" = "Stop Notification UserPromptSubmit" ] && echo yes || echo no)"
check "a Notification keeps its type" \
    "$(cat "$AIDC_HOOK_EVENTS_DIR"/*.json | jq -r 'select(.event=="Notification") | .notification_type' | grep -x permission_prompt >/dev/null && echo yes || echo no)"
check "a UserPromptSubmit keeps the prompt" \
    "$(cat "$AIDC_HOOK_EVENTS_DIR"/*.json | jq -r 'select(.event=="UserPromptSubmit") | .prompt' | grep -x 'run the tests' >/dev/null && echo yes || echo no)"
others=0; badname=0
for f in "$AIDC_HOOK_EVENTS_DIR"/* "$AIDC_HOOK_EVENTS_DIR"/.[!.]*; do
    [ -e "$f" ] || continue
    case "$f" in *.json) ;; *) others=$((others + 1)) ;; esac
    [[ "$(basename "$f")" =~ ^[0-9]{19}-[0-9]+\.json$ ]] || badname=$((badname + 1))
done
check "no temp file is left (written by rename)" "$([ "$others" -eq 0 ] && echo yes || echo no)"
check "file names are <epoch-ns>-<pid>.json, sorting in time order" \
    "$([ "$badname" -eq 0 ] && echo yes || echo no)"

echo "=== the writer keeps only the newest events (the dir's one owner) ==="
P="$S/prune/hook-events"
mkdir -p "$P"
for i in 1 2 3 4 5; do printf '{}\n' > "$P/170000000000000000${i}-1.json"; done
printf 'x\n' > "$P/.keep-me.tmp"
r=$(AIDC_HOOK_EVENTS_DIR="$P" AIDC_HOOK_EVENTS_KEPT=3 run_hook '{"hook_event_name":"Stop","session_id":"sid-1"}')
check "it still exits 0 and prints nothing" "$([ "$r" = "0|" ] && echo yes || echo no)"
left=$(cd "$P" && ls -1 ./*.json | sed 's|^\./||' | paste -sd' ' -)
check "the oldest go, the newest 3 stay, the new event among them (got: $left)" \
    "$([ "$(printf '%s' "$left" | wc -w)" -eq 3 ] && case "$left" in "1700000000000000004-1.json 1700000000000000005-1.json "*) echo yes ;; *) echo no ;; esac)"
check "a file that is not an event is left alone" "$([ -f "$P/.keep-me.tmp" ] && echo yes || echo no)"
r=$(AIDC_HOOK_EVENTS_DIR="$P" run_hook '{"hook_event_name":"Stop","session_id":"sid-1"}')
check "under the default cap (200) nothing is removed" \
    "$([ "$(ls -1 "$P"/*.json | wc -l)" -eq 4 ] && echo yes || echo no)"
check "the cap is 200 by default" "$(grep -q 'AIDC_HOOK_EVENTS_KEPT:-200' "$HOOK" && echo yes || echo no)"

echo "=== the writer never fails or blocks Claude ==="
count() { local n=0 f; for f in "$AIDC_HOOK_EVENTS_DIR"/*.json; do [ -e "$f" ] && n=$((n + 1)); done; echo "$n"; }
before=$(count)
check "input that is not JSON exits 0 and writes nothing" \
    "$([ "$(run_hook 'not json')" = "0|" ] && [ "$(count)" -eq "$before" ] && echo yes || echo no)"
check "a JSON value that is not an object writes nothing" \
    "$([ "$(run_hook '[1,2]')" = "0|" ] && [ "$(count)" -eq "$before" ] && echo yes || echo no)"
r=$(printf '{}' | AIDC_HOOK_EVENTS_DIR="$S/no-mirror/hook-events" bash "$HOOK" 2>&1; echo "|$?")
check "a session without the mirror dir: exit 0, nothing created" \
    "$([ "$r" = "|0" ] && [ ! -e "$S/no-mirror" ] && echo yes || echo no)"
before=$(count)
r=$(printf '{"hook_event_name":"Stop"}' | env -u TMUX_PANE bash "$HOOK" 2>&1; echo "|$?")
check "a claude outside tmux (a headless --print run by docker exec): exit 0, nothing written" \
    "$([ "$r" = "|0" ] && [ "$(count)" -eq "$before" ] && echo yes || echo no)"
r=$(printf '{"hook_event_name":"Stop"}' | FAKE_WINDOW=main:shell bash "$HOOK" 2>&1; echo "|$?")
check "a claude in another tmux window: exit 0, nothing written" \
    "$([ "$r" = "|0" ] && [ "$(count)" -eq "$before" ] && echo yes || echo no)"
r=$(printf '{"hook_event_name":"Stop"}' | FAKE_WINDOW=other:claude bash "$HOOK" 2>&1; echo "|$?")
check "a claude in a window named claude of another tmux session: nothing written" \
    "$([ "$r" = "|0" ] && [ "$(count)" -eq "$before" ] && echo yes || echo no)"
chmod 0500 "$AIDC_HOOK_EVENTS_DIR"
r=$(printf '{"hook_event_name":"Stop"}' | bash "$HOOK" 2>&1; echo "|$?")
chmod 0700 "$AIDC_HOOK_EVENTS_DIR"
check "an unwritable events dir: exit 0, nothing printed" "$([ "$r" = "|0" ] && echo yes || echo no)"

echo "=== the managed settings install the hooks and keep the shared plugins ==="
# shellcheck source=../../.devcontainer/managed-settings.sh
. "$AIDC_ROOT/.devcontainer/managed-settings.sh"
reg="$S/installed_plugins.json"
printf '%s' '{"plugins":{"prawduct@prawduct":[{}],"other@market":[{}]}}' > "$reg"
root="$S/root"
check "the settings install (shared plugins on)" \
    "$(aidc_install_managed_settings "$root" "$reg" true && echo yes || echo no)"
ms="$root/etc/claude-code/managed-settings.json"
for e in SessionStart Stop Notification UserPromptSubmit; do
    check "the $e hook runs aidc-hook-event" \
        "$([ "$(jq -r ".hooks.${e}[0].hooks[0].command" "$ms")" = /usr/local/bin/aidc-hook-event ] && echo yes || echo no)"
done
check "the Notification hook has no matcher: every notification type" \
    "$([ "$(jq -r '.hooks.Notification[0] | has("matcher")' "$ms")" = false ] && echo yes || echo no)"
check "the shared plugins are still enabled" \
    "$([ "$(jq -c '.enabledPlugins' "$ms")" = '{"other@market":true,"prawduct@prawduct":true}' ] && echo yes || echo no)"
check "the file is 0644 and no temp is left" \
    "$([ "$(stat -c %a "$ms")" = 644 ] && [ "$(ls -A "$root/etc/claude-code")" = managed-settings.json ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false
check "share_plugins off: the hooks alone, no plugins enabled" \
    "$([ "$(jq -c 'keys' "$ms")" = '["hooks"]' ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$S/absent.json" true
check "share_plugins on with no registry: the hooks alone" \
    "$([ "$(jq -c 'keys' "$ms")" = '["hooks"]' ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false cluster
check "in a cluster session: a StopFailure hook for rate limits only, run by aidc-claude-usage" \
    "$([ "$(jq -c '.hooks.StopFailure' "$ms")" = '[{"matcher":"rate_limit","hooks":[{"type":"command","command":"/usr/local/bin/aidc-claude-usage rate-limited"}]}]' ] && echo yes || echo no)"
check "...and the status line through aidc-claude-usage (the weekly usage the account broker reads)" \
    "$([ "$(jq -c '.statusLine' "$ms")" = '{"type":"command","command":"/usr/local/bin/aidc-claude-usage statusline"}' ] && echo yes || echo no)"
check "...with aidc's four hooks still there, the hold's PreToolUse, and the conversation lease's PostToolUse and SessionEnd" \
    "$([ "$(jq -c '.hooks | keys' "$ms")" = '["Notification","PostToolUse","PreToolUse","SessionEnd","SessionStart","Stop","StopFailure","UserPromptSubmit"]' ] && echo yes || echo no)"
check "...the lease (one history across machines) runs at session start and end, each tool call (a long turn keeps it) and each turn's end, after aidc's event" \
    "$([ "$(jq -c '[.hooks.SessionStart, .hooks.PostToolUse, .hooks.Stop, .hooks.SessionEnd] | map(.[-1].hooks[0].command)' "$ms")" = '["/usr/local/bin/aidc-claude-lease hook","/usr/local/bin/aidc-claude-lease hook","/usr/local/bin/aidc-claude-lease hook","/usr/local/bin/aidc-claude-lease hook"]' ] && [ "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$ms")" = /usr/local/bin/aidc-hook-event ] && echo yes || echo no)"
check "...and a prompt goes through the lease alone, which hands only one it lets through to aidc-hook-event (a refused prompt opens no turn: no event of it)" \
    "$([ "$(jq -c '.hooks.UserPromptSubmit[:-1]' "$ms")" = '[{"hooks":[{"type":"command","command":"/usr/local/bin/aidc-claude-lease hook --then /usr/local/bin/aidc-hook-event"}]}]' ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false
check "on Docker neither (the host's status line is the session's own)" \
    "$([ "$(jq -c '[has("statusLine"), (.hooks | has("StopFailure")), (tostring | contains("hold"))]' "$ms")" = '[false,false,false]' ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false broker bypass
check "a Docker session the account broker manages: the status line and rate-limit hook the broker reads" \
    "$([ "$(jq -c '[.statusLine.command, .hooks.StopFailure[0].hooks[0].command]' "$ms")" = '["/usr/local/bin/aidc-claude-usage statusline","/usr/local/bin/aidc-claude-usage rate-limited"]' ] && echo yes || echo no)"
check "...and nothing else of a cluster session's: no lease (its history is its own), no bypass-warning skip" \
    "$([ "$(jq -c '[(.hooks | keys), has("skipDangerousModePermissionPrompt")]' "$ms")" = '[["Notification","PreToolUse","SessionStart","Stop","StopFailure","UserPromptSubmit"],false]' ] && echo yes || echo no)"
HOLD='[.hooks.UserPromptSubmit[-1], .hooks.PreToolUse[-1]] | map(. == HOOK) | all'
HOLD=${HOLD/HOOK/'{hooks:[{type:"command",command:"/usr/local/bin/aidc-claude-usage hold",timeout:691200,onFailure:"block",statusMessage:"aidc: checking the Claude account has room"}]}'}
check "...and the hold at each prompt and tool call: past a week long, and blocking should it end any other way than by itself (K8S-30)" \
    "$([ "$(jq -c "$HOLD" "$ms")" = true ] && [ "$(jq '.hooks.UserPromptSubmit | length' "$ms")" = 2 ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false cluster
check "...the same in a cluster session" "$([ "$(jq -c "$HOLD" "$ms")" = true ] && echo yes || echo no)"
check "the entrypoint asks for the broker form when aidc create said the broker manages the session" \
    "$(grep -q '\[ -z "$_managed_cluster" \] && \[ "${AIDC_CLAUDE_BROKER:-}" = 1 \] && _managed_cluster=broker' "$AIDC_ROOT/.devcontainer/entrypoint.sh" && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false cluster bypass
check "a cluster session launched with bypass skips the bypass-permissions warning (owner ruling 2026-11-27, cluster sessions trust their start folder)" \
    "$([ "$(jq -c '.skipDangerousModePermissionPrompt' "$ms")" = true ] && [ "$(jq -c '.hooks | has("StopFailure")' "$ms")" = true ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false cluster
check "...one launched without bypass does not" \
    "$([ "$(jq -c 'has("skipDangerousModePermissionPrompt")' "$ms")" = false ] && echo yes || echo no)"
aidc_install_managed_settings "$root" "$reg" false "" bypass
check "...nor a Docker session (the cluster's unattended first launch only)" \
    "$([ "$(jq -c 'has("skipDangerousModePermissionPrompt")' "$ms")" = false ] && echo yes || echo no)"
check "bypass is yolo (also the default when unset) and bypassPermissions, no other mode" \
    "$([ "$(for m in yolo "" bypassPermissions safe default acceptEdits auto dontAsk plan; do printf '%s,' "$(aidc_managed_bypass "$m")"; done)" = 'bypass,bypass,bypass,,,,,,,' ] && echo yes || echo no)"
# One source of truth: aidc-claude's own mode case decides how Claude is launched, so the bypass
# set is derived from it. Each mode aidc-claude accepts is run (a stub claude prints its flags);
# a launch with --dangerously-skip-permissions or --permission-mode bypassPermissions must be
# exactly where aidc_managed_bypass says bypass.
_ac="$S/aidc-claude" _ah="$S/ac-home"
# The script's text: from its #! line (after the RUN line and its "&& chmod" continuation) to EOF.
sed -n "/^RUN cat > \/usr\/local\/bin\/aidc-claude <<'EOF'/,/^EOF\$/p" "$AIDC_ROOT/.devcontainer/Dockerfile" \
    | sed -n '/^#!/,$p' | sed '$d' > "$_ac"
mkdir -p "$_ah/.local/bin"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' > "$_ah/.local/bin/claude"; chmod +x "$_ah/.local/bin/claude"
_modes=$(sed -n 's/.*unknown AIDC_CLAUDE_MODE=%s (expected \([a-zA-Z|]*\)).*/\1/p' "$_ac" | tr '|' ' ')
_agree=yes
for m in $_modes; do
    _flags=$(HOME="$_ah" AIDC_CLAUDE_MODE="$m" AIDC_CLAUDE_RESUME=false bash "$_ac" 2>&1 | paste -sd' ' -)
    case " $_flags " in *' --disallowedTools '*) ;; *) _agree="no ($m did not launch: '${_flags}')"; continue ;; esac
    case " $_flags " in *' --dangerously-skip-permissions '*|*' --permission-mode bypassPermissions '*) _want=bypass ;; *) _want= ;; esac
    [ "$(aidc_managed_bypass "$m")" = "$_want" ] || _agree="no ($m launches '${_flags}')"
done
[ "$_agree" = yes ] || echo "  (${_agree})" >&2
check "aidc_managed_bypass agrees with aidc-claude's launch flags for every mode it accepts ($(printf '%s' "$_modes" | wc -w) modes)" \
    "$([ -n "$_modes" ] && echo "$_agree" || echo "no (no modes read from the Dockerfile)")"
check "the entrypoint passes the session's claude_mode through it" \
    "$(grep -q '_managed_bypass=$(aidc_managed_bypass "${AIDC_CLAUDE_MODE:-yolo}")' "$AIDC_ROOT/.devcontainer/entrypoint.sh" && grep -q '"$_managed_cluster" "$_managed_bypass"; then' "$AIDC_ROOT/.devcontainer/entrypoint.sh" && echo yes || echo no)"
check "the entrypoint asks for the cluster form on Kubernetes only" \
    "$(grep -q '\[ "${AIDC_BACKEND:-}" = kubernetes \] && _managed_cluster=cluster' "$AIDC_ROOT/.devcontainer/entrypoint.sh" && echo yes || echo no)"
mkdir -p "$S/ro/etc"; chmod 0500 "$S/ro/etc"
err=$(aidc_install_managed_settings "$S/ro" "$reg" true 2>&1; echo "|$?")
chmod 0700 "$S/ro/etc"
check "a settings dir that cannot be written fails non-zero and says why" \
    "$(printf '%s' "$err" | grep 'cannot create' >/dev/null && [ "${err##*|}" != 0 ] && echo yes || echo no)"

echo "=== the image installs both, executable ==="
DF="$AIDC_ROOT/.devcontainer/Dockerfile"
check "the hook is copied to /usr/local/bin/aidc-hook-event" \
    "$(grep -qE '^COPY hook-event\.sh +/usr/local/bin/aidc-hook-event$' "$DF" && echo yes || echo no)"
check "the settings library is copied" \
    "$(grep -qE '^COPY managed-settings\.sh +/usr/local/bin/aidc-managed-settings\.sh$' "$DF" && echo yes || echo no)"
check "the hook is made executable" "$(grep -q '/usr/local/bin/aidc-hook-event \\' "$DF" && echo yes || echo no)"
check "aidc-claude-usage is copied and made executable" \
    "$(grep -qE '^COPY claude-usage\.sh +/usr/local/bin/aidc-claude-usage$' "$DF" && grep -q '/usr/local/bin/aidc-claude-usage \\' "$DF" && echo yes || echo no)"
check "the entrypoint installs the managed settings" \
    "$(grep -q 'aidc_install_managed_settings / ' "$AIDC_ROOT/.devcontainer/entrypoint.sh" && echo yes || echo no)"
check "a failed install says what follows: sends refused as session_outdated, no screen fallback" \
    "$(grep -q 'refuses prompts to this session (session_outdated)' "$AIDC_ROOT/.devcontainer/entrypoint.sh" \
        && ! grep -qi 'falls back to reading the screen' "$AIDC_ROOT/.devcontainer/entrypoint.sh" && echo yes || echo no)"

check "aidc create starts the session's hook events empty (a recreated session reads none of the old one's)" \
    "$(grep -q 'rm -rf -- "${MCP_TRANSCRIPTS_WRITE}/hook-events"' "$AIDC_ROOT/scripts/cmd-create.sh" && echo yes || echo no)"

echo
echo "hook events: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
