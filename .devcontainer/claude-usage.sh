#!/usr/bin/env bash
# aidc-claude-usage: what a cluster session's Claude tells the user's Claude account broker
# (K8S-17; docs/design-12-kubernetes.md, "Switching accounts mid-work").
#
#   aidc-claude-usage statusline     Claude Code's statusLine command (managed settings, in a
#                                    cluster session): reads the status JSON on stdin, leaves the
#                                    weekly usage in the Claude config dir (.aidc-usage.json:
#                                    {account, seven_day, resets_at, at_s, judged}; judged
#                                    "call_time" when the numbers' API call began after the
#                                    broker named this account), and prints the user's own
#                                    status line (their settings.json statusLine, run with the
#                                    same input) or a short one, and the broker's notice if any.
#                                    It also leaves the account and the notice in the session's
#                                    transcript mirror folder (claude-account.json: {account,
#                                    notice, at}), where the user's MCP server reads them for
#                                    session_status.
#   aidc-claude-usage rate-limited   Claude Code's StopFailure hook, matcher rate_limit: leaves
#                                    .aidc-limit.json ({account, at_s, kind}) there; kind is
#                                    weekly when Claude's words say the weekly limit was
#                                    reached, else rate.
#
#   aidc-claude-usage hold           Claude Code's UserPromptSubmit and PreToolUse hook: while the
#                                    broker has the session paused (.aidc-paused: {why, until_s};
#                                    its account at its hard limit, K8S-30), waits, so the turn
#                                    keeps its place and goes on by itself. Says why on the tmux
#                                    status line and to the MCP server.
#
# The broker reads the first two from the session's Claude config dir, its folder of the user's
# claude-config (a claim in a cluster, a volume on Docker). Only where a broker manages the session (it wrote .aidc-account) is anything written. It
# never fails, and only a pause holds Claude up: every path but a stopped hold exits 0.
set -u

dir="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
# Where a status line synced from a laptop lives: the user's shared Claude folder in a cluster
# session (AIDC_SHARED_CLAUDE, on the user's disk), else the Claude config dir.
shared="${AIDC_SHARED_CLAUDE:-$dir}"
mirror="${AIDC_TRANSCRIPT_OUT:-/var/aidc/transcript-out}"

# write_json <name> <json>: into the Claude config dir by temp then rename.
write_json() {
    local tmp
    tmp=$(mktemp "${dir}/.${1}.XXXXXX" 2>/dev/null) || return 0
    if printf '%s\n' "$2" > "$tmp" 2>/dev/null; then
        mv -fT -- "$tmp" "${dir}/${1}" 2>/dev/null || rm -f -- "$tmp"
    else
        rm -f -- "$tmp"
    fi
}

managed() { [ -f "${dir}/.aidc-account" ] && [ ! -L "${dir}/.aidc-account" ]; }

# account_now: the account the broker last gave this session ("" when none).
account_now() { managed && head -n1 -- "${dir}/.aidc-account" 2>/dev/null; }

# user_statusline: the user's own statusLine command from the session's settings.json, its
# ~/.claude/, /Users/<name>/.claude/ or /home/<name>/.claude/ path (a status line from a machine) made the shared
# Claude folder's; "" when there is none or it is this one.
user_statusline() {
    local cmd
    cmd=$(jq -r '.statusLine.command // empty | select(type == "string")' "${dir}/settings.json" 2>/dev/null) || return 0
    case "$cmd" in ""|*aidc-claude-usage*) return 0 ;; esac
    # shellcheck disable=SC2016  # the literal $HOME a settings file may hold
    cmd=$(printf '%s' "$cmd" | sed -e "s#~/\\.claude/#${shared}/#g" -e "s#\\\$HOME/\\.claude/#${shared}/#g" \
        -e "s#\\\${HOME}/\\.claude/#${shared}/#g" -e "s#/Users/[^/ ]*/\\.claude/#${shared}/#g" -e "s#/home/[^/ ]*/\\.claude/#${shared}/#g")
    printf '%s' "$cmd"
}

# last_call_times <status-json>: when Claude's last API call began and when it answered, as
# "<began> <answered>" in epoch seconds ("-" for one that cannot be read; nothing when the
# transcript shows no call). Answered is the transcript's newest assistant entry, a failed
# call's error included; began is the entry that call answers, the newest user entry (a typed
# message or a tool's result) before that reply's entries. A turn Claude Code refused without
# sending it (apiError stored_login_refused) is no call.
last_call_times() {
    local tp
    tp=$(printf '%s' "$1" | jq -r '.transcript_path // empty | select(type == "string")' 2>/dev/null) || return 0
    [ -n "$tp" ] && [ -f "$tp" ] || return 0
    tail -n 200 -- "$tp" 2>/dev/null | jq -R -r -s '
        [split("\n")[] | fromjson?
         | select(type == "object" and (.type == "assistant" or .type == "user") and (.timestamp | type) == "string")
         | select((.type == "assistant" and .apiError == "stored_login_refused") | not)
         | {type, t: (.timestamp | sub("\\.[0-9]+"; "") | fromdateiso8601?)}] as $e
        | ([range(0; $e | length) | select($e[.].type == "assistant")] | last) as $i
        | if $i == null then empty
          else ([range(0; $i) | select($e[.].type == "user")] | last) as $j
               | "\(if $j == null then "-" else $e[$j].t end) \($e[$i].t)" end' 2>/dev/null
}

do_statusline() {
    local at input input_usage usage cmd line notice times began called switched prev stale="" judged=""
    input=$(cat 2>/dev/null) || input=""
    if managed; then
        # The report names the account it measured, and is credited only to the account whose
        # credentials produced it. Claude shows the usage of its last API call: right after the
        # broker switches accounts the status still carries the old account's numbers. The
        # transcript says when that call began and answered, .aidc-account's time when the broker
        # named this account. A call that answered no later than that is another account's
        # (stale); so is one that began no later than that, though it answered after: it was
        # sent with the old account's credentials (seen live 2026-12-14: such a call's 95% was
        # counted for the account just switched to, which was moved away from a minute later).
        # A call that began after it is this account's, whatever reset time another account
        # shares (Claude rounds them to the hour). When the transcript cannot tell, numbers that
        # are the previous report's under a new account name are stale; the new account's first
        # call brings its own (each account's week resets at its own time).
        # Stale numbers are neither reported nor shown: the status line would put the old
        # account's week under the new account's name.
        times=$(last_call_times "$input")
        began="${times%% *}" called="${times##* }"
        switched=$(stat -c %Y -- "${dir}/.aidc-account" 2>/dev/null || stat -f %m -- "${dir}/.aidc-account" 2>/dev/null || true)
        case "$began" in ''|*[!0-9]*) began="" ;; esac
        case "$called" in ''|*[!0-9]*) called="" ;; esac
        case "$switched" in ''|*[!0-9]*) switched="" ;; esac
        if [ -n "$called" ] && [ -n "$switched" ] && [ "$called" -le "$switched" ]; then
            stale=1
        elif [ -n "$began" ] && [ -n "$switched" ] && [ "$began" -le "$switched" ]; then
            stale=1
        elif [ -n "$began" ] && [ -n "$switched" ]; then
            judged=call_time
        else
            prev=$(cat "${dir}/.aidc-usage.json" 2>/dev/null) || prev=""
            printf '%s' "$input" | jq -e --arg a "$(account_now)" --argjson p "${prev:-null}" '
                .rate_limits.seven_day as $w
                | ($w.used_percentage | type) == "number" and ($p | type) == "object"
                  and ($p.account // $a) != $a and $p.seven_day == $w.used_percentage
                  and $p.resets_at == ($w.resets_at // null)' >/dev/null 2>&1 && stale=1
        fi
        if [ -n "$stale" ]; then
            input_usage=""
            input=$(printf '%s' "$input" | jq -c 'del(.rate_limits)' 2>/dev/null) || input=""
        else
            input_usage="$input"
        fi
        # The numbers are as old as their call: a status line drawn again in an idle session must
        # not pass for newer than what a busy one has reported since. A number that changed is new
        # all the same: a subagent's calls move it, and are not in this transcript.
        at=$(date -u +%s)
        if [ -n "$judged" ]; then
            prev=$(jq -r --arg a "$(account_now)" --argjson i "$input_usage" '
                select(.account == $a) | if .seven_day == $i.rate_limits.seven_day.used_percentage
                    and .resets_at == ($i.rate_limits.seven_day.resets_at // null) then .at_s else "changed" end' \
                "${dir}/.aidc-usage.json" 2>/dev/null) || prev=""
            case "$prev" in
                changed) ;;
                ''|*[!0-9]*) at="$called" ;;
                *) at=$(( prev > called ? prev : called )) ;;
            esac
        fi
        usage=$(printf '%s' "$input_usage" | jq -c --argjson t "$at" --arg a "$(account_now)" --arg j "$judged" '
            .rate_limits.seven_day as $w
            | select(($w.used_percentage | type) == "number" and $a != "")
            | {account: $a, seven_day: $w.used_percentage, resets_at: ($w.resets_at // null), at_s: $t}
              + (if $j != "" then {judged: $j} else {} end)' 2>/dev/null) || usage=""
        [ -z "$usage" ] || write_json .aidc-usage.json "$usage"
    fi
    cmd=$(user_statusline)
    if [ -n "$cmd" ]; then
        line=$(printf '%s' "$input" | timeout 5 sh -c "$cmd" 2>/dev/null) || line=""
    else
        line=$(printf '%s' "$input" | jq -r '
            [(.model.display_name // empty),
             (.rate_limits.seven_day.used_percentage // empty | "week \(floor)%")] | join("  ")' 2>/dev/null) || line=""
    fi
    if managed; then
        line="${line}${line:+  }[$(head -n1 "${dir}/.aidc-account" 2>/dev/null)]"
    fi
    [ -z "$line" ] || printf '%s\n' "$line"
    notice=""
    if [ -f "${dir}/.aidc-notice" ] && [ ! -L "${dir}/.aidc-notice" ]; then
        notice=$(head -n1 "${dir}/.aidc-notice" 2>/dev/null) || notice=""
        [ -z "$notice" ] || printf 'aidc: %s\n' "$notice"
    fi
    managed && tell_mcp "$notice"
}

# tell_mcp <notice>: the account and the notice in the mirror, for the user's MCP server
# (session_status's claude_account).
tell_mcp() {
    local doc tmp
    [ -d "$mirror" ] || return 0
    doc=$(jq -n -c --arg a "$(head -n1 "${dir}/.aidc-account" 2>/dev/null)" --arg n "$1" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{account: $a, notice: (if $n == "" then null else $n end), at: $at}' 2>/dev/null) || return 0
    tmp=$(mktemp "${mirror}/.claude-account.XXXXXX" 2>/dev/null) || return 0
    if printf '%s\n' "$doc" > "$tmp" 2>/dev/null; then
        mv -fT -- "$tmp" "${mirror}/claude-account.json" 2>/dev/null || rm -f -- "$tmp"
    else
        rm -f -- "$tmp"
    fi
}

# paused_why: why the broker has this session paused (its account at its hard limit), nothing when
# it has not. A pause past its time has ended, whether or not the broker is there to take it away.
paused_why() {
    managed && [ -f "${dir}/.aidc-paused" ] && [ ! -L "${dir}/.aidc-paused" ] || return 0
    jq -r --argjson now "$(date -u +%s)" 'select(type == "object" and (.until_s | type) == "number" and .until_s > $now)
        | .why | select(type == "string")' "${dir}/.aidc-paused" 2>/dev/null
}

# show_pause <why>: on the tmux status line, and to the MCP server; "" clears it, leaving what else
# the broker has to say.
show_pause() {
    if [ -n "${TMUX_PANE:-}" ]; then
        if [ -n "$1" ]; then tmux set-option -t main @aidc_paused "aidc: $1" 2>/dev/null
        else tmux set-option -t main -u @aidc_paused 2>/dev/null; fi
    fi
    tell_mcp "${1:-$(broker_notice)}"
}

# broker_notice: the broker's own notice for this session, if any.
broker_notice() {
    [ -f "${dir}/.aidc-notice" ] && [ ! -L "${dir}/.aidc-notice" ] && head -n1 "${dir}/.aidc-notice" 2>/dev/null
}

# keep_lease <hook-input>: in a cluster session, the conversation's lease renewed as a tool call
# renews it (aidc-claude-lease), so no other machine takes the conversation over meanwhile.
keep_lease() {
    [ -n "${AIDC_LEASE_MACHINE:-}" ] || return 0
    printf '%s' "$1" | jq -c '.hook_event_name = "PostToolUse"' 2>/dev/null \
        | "${AIDC_CLAUDE_LEASE_COMMAND:-/usr/local/bin/aidc-claude-lease}" hook >/dev/null 2>&1
}

# do_hold: while the session is paused, wait; then let the prompt or the tool call go on. Esc in
# Claude ends the wait (the hook is stopped), and the notice with it; a hold stopped that way lets
# nothing through (exit 2).
do_hold() {
    local input why now shown="${dir}/.aidc-pause-shown" renewed=0 t
    input=$(cat 2>/dev/null) || input=""
    why=$(paused_why)
    if [ -z "$why" ]; then
        # The notice of a hold that was killed before it could take it down.
        if [ -n "${TMUX_PANE:-}" ] && [ -e "$shown" ]; then rm -f -- "$shown"; show_pause ""; fi
        return 0
    fi
    trap 'rm -f -- "${dir}/.aidc-pause-shown"; show_pause ""; echo "aidc: the wait for the Claude account was stopped" >&2; exit 2' TERM INT HUP
    [ -z "${TMUX_PANE:-}" ] || : > "$shown" 2>/dev/null
    show_pause "$why"
    while now=$(paused_why); [ -n "$now" ]; do
        # Again when another hold of this session (a parallel tool call's) was stopped and took it down.
        if [ "$now" != "$why" ] || { [ -n "${TMUX_PANE:-}" ] && [ ! -e "$shown" ]; }; then
            why="$now"
            [ -z "${TMUX_PANE:-}" ] || : > "$shown" 2>/dev/null
            show_pause "$why"
        fi
        t=$(date -u +%s)
        if [ $((t - renewed)) -ge "${AIDC_HOLD_LEASE_S:-120}" ]; then keep_lease "$input"; renewed=$t; fi
        sleep "${AIDC_HOLD_POLL_S:-5}" & wait $!
    done
    rm -f -- "$shown"
    show_pause ""
}

do_rate_limited() {
    local input kind=rate
    input=$(cat 2>/dev/null) || input=""
    managed || return 0
    # Claude's words for the limit it hit: the hook's error and message fields only (wherever
    # in its JSON they are), never its paths or ids (a repo folder named "weekly-report" says
    # nothing about the limit).
    printf '%s' "$input" | jq -r '[paths(strings) as $p
            | select(($p | last | tostring) | test("error|message|reason|detail"; "i"))
            | getpath($p)] | join(" ")' 2>/dev/null \
        | grep -Ei 'weekly|seven[ _-]?day|7[ -]day' >/dev/null && kind=weekly
    write_json .aidc-limit.json "$(jq -n -c --arg a "$(account_now)" --argjson t "$(date -u +%s)" --arg k "$kind" \
        '{account: $a, at_s: $t, kind: $k}')"
}

case "${1:-}" in
    statusline) do_statusline ;;
    rate-limited) do_rate_limited ;;
    hold) do_hold ;;
esac
exit 0
