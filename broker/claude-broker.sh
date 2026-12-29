#!/usr/bin/env bash
# claude-broker: a user's Claude account broker (K8S-16, K8S-17; docs/design-12-kubernetes.md,
# "Claude: logins, account switching, history").
#
# One pod per user, in the user's namespace. It holds each Claude account the user added, in a
# folder of its own on a claim only this pod mounts (BROKER_HOME/accounts/<name>/, Claude Code's
# own config dir for that account, refresh token included). Each session's Claude config dir is
# its own folder of the user's claude-config claim (BROKER_ACCESS/<session>/, mounted whole at
# /home/vscode/.claude by that session's pod alone; this pod mounts the claim whole). Into it the
# broker writes the active account's credentials with the refresh token left out, by rename (a
# real file: Claude Code refuses a .credentials.json that is a symlink), so the session's Claude
# uses them on its next message and never refreshes (sessions never race each other over a
# rotating refresh token).
#
# All token handling is Claude Code's own: an account is added by Claude's normal login run
# here (`login`), and renewed by running Claude Code in the account's folder when its access
# token is near expiry (`renew`), which refreshes as Claude does before any call. This program
# only copies what Claude wrote, without the refresh token.
#
# Switching (K8S-17): each session's statusline wrapper (aidc-claude-usage) leaves its weekly
# usage in its Claude config dir (.aidc-usage.json), and its StopFailure rate_limit hook a
# .aidc-limit.json there. When the active account's weekly usage reaches its threshold
# (switch_at), or a session hit its rate limit, the broker moves to the next account of the
# cycle that is not known to be at its own threshold: at once in `auto` mode, or, in `wait`
# mode, it records the switch as waiting for the user (`claude-broker use <name>`).
#
# An account's hard limit (K8S-30; stop_at, none unless set) is the weekly usage no session takes it
# past: the broker moves away from it as at its threshold, to an account past its own threshold too
# when no other has room, and with none left the sessions on it pause (.aidc-paused in the session's
# folder, which its aidc-claude-usage hold hook waits on) until the week resets, an account has room
# or the setting changes. In `wait` mode they pause there until the user switches.
#
# Verbs (run in the pod; the user's CLI reaches them with kubectl exec, aidc claude account):
#   serve                 a pass every BROKER_INTERVAL seconds, for ever
#   pass                  one pass: renew what is near expiry, decide the active account,
#                         write every session's credentials
#   login <account>       Claude's own login, for a new account or to log one in again
#   remove <account>      Claude's logout for it, and its folder removed
#   list [--json]         the accounts: order, threshold, state, usage seen, expiry, last renewal
#   use <account> [<session>]
#                         make it the active account now, in every session (and clear a waiting
#                         switch, and every session's own account); with a session, that session
#                         alone (its own account, below)
#   session <name>        ready a session's folder and write its credentials now
#   forget <name>         remove a session's Claude config dir (aidc kill)
#
# A session's own account (owner ruling 2026-12-04): `use <account> <session>` puts one session on
# an account of its own (state.json .own[<session>]), which it keeps while the others move, until
# it is switched again: by name, or with every session by `use <account>`. When its account
# reaches its limit (a session hit the weekly limit, or its weekly usage is 100%, or at its stop_at;
# not its switch_at, which governs the shared order), it moves on to the next account in the order that is not.
#
# Files are written by temp then rename (a session's from a folder of the broker's own, never
# from inside the session's: stage_dir); state.json is the broker's own
# record (active, waiting switch, sessions' own accounts, per account: renewal, usage seen, rate
# limit).
set -uo pipefail

BROKER_HOME="${BROKER_HOME:-/var/lib/claude-broker}"
BROKER_ACCESS="${BROKER_ACCESS:-/var/aidc/claude-config}"
BROKER_CONFIG="${BROKER_CONFIG:-/etc/claude-broker/config.json}"
BROKER_CLAUDE="${BROKER_CLAUDE:-claude}"
BROKER_INTERVAL="${BROKER_INTERVAL:-60}"
# The git agent's Claude (uid 2000, a member of group 1000) reads its credentials through their
# group.
BROKER_GIT_SESSION="${BROKER_GIT_SESSION:-git}"
# Usage reported longer ago than this says nothing about the account now.
BROKER_USAGE_FRESH_S="${BROKER_USAGE_FRESH_S:-1800}"
# Claude Code refreshes an access token only in the last minutes before it expires (seen: 4.5
# minutes before, Claude Code 2.1.332); a prompt run earlier succeeds on the old token. A renewal
# that finds the token not due yet tries again this long before its expiry.
BROKER_CLAUDE_WINDOW_S="${BROKER_CLAUDE_WINDOW_S:-240}"
# A rate limit with no reset time is taken to last this long.
BROKER_LIMIT_S="${BROKER_LIMIT_S:-3600}"
# How long before a login ends the sessions and the list start to say so (three days).
BROKER_LOGIN_WARN_S="${BROKER_LOGIN_WARN_S:-259200}"

ACCOUNTS="${BROKER_HOME}/accounts"
STATE="${BROKER_HOME}/state.json"

log() { printf '%s claude-broker: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
say() { printf '%s\n' "$*" >&2; }

now_s() { date -u +%s; }

# valid_name <name>: an account or session name: lower-case letters, digits and dashes, as a
# Kubernetes name is (it is a folder name here, so nothing that could leave the folder).
valid_name() {
    printf '%s' "$1" | grep -Ex '[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?' >/dev/null
}

# A session's folder is the session's to write, and a session may be prompt-injected
# (docs/security-model.md): any name in it can become a symbolic link or a pipe between two of
# the broker's steps. So the broker opens no name there for writing (stage_dir), and reads one
# only by a single open that refuses a link and does not wait on a pipe (read_session_file).

# stage_dir <path>: the folder <path>'s temp file is made in. For a file of a session's folder
# it is a folder of the broker's own beside the sessions' (same volume, so the rename is one
# step; no session mounts it, each mounting its own folder alone): a temp name inside the
# session's folder could be swapped for a link to an account's credentials, which the write
# would then follow. Its name starts with a dot, which no session's name can (valid_name).
# Anything else is written in its own folder, which only the broker can write.
STAGING="${BROKER_ACCESS}/.broker-staging"
stage_dir() {
    case "$1" in
        "${BROKER_ACCESS}"/*)
            [ ! -L "$STAGING" ] || rm -f -- "$STAGING"
            if [ ! -d "$STAGING" ] && ! mkdir -m 0700 -- "$STAGING" 2>/dev/null; then
                log "cannot make ${STAGING}: the folder above it must be the broker's, or the staging folder already there"
                return 1
            fi
            printf '%s' "$STAGING" ;;
        *) dirname -- "$1" ;;
    esac
}

# read_session_file <path>: a file of a session's folder on stdout, non-zero when it cannot be
# read. A symbolic link is refused, a pipe with no writer reads as empty, no more than 4 MiB is
# read (the largest of these files, Claude's .claude.json, is well under 1 MiB; a session could
# leave one of any size, or a pipe it keeps writing to, and what is read is held in memory), and
# nothing waits longer than five seconds. A file cut short is not valid JSON and matches nothing,
# so it is not acted on.
read_session_file() {
    timeout 5 dd if="$1" iflag=nofollow,nonblock bs=65536 count=64 status=none 2>/dev/null
}

# write_file <path> <mode> : stdin to <path> by temp (stage_dir) then rename. The rename
# replaces the name itself, so a link or a pipe a session left there is not followed.
write_file() {
    local path="$1" mode="$2" dir tmp
    dir=$(stage_dir "$path") || return 1
    tmp=$(mktemp "${dir}/.$(basename -- "$path").XXXXXX") || return 1
    # -T: a name a session made a folder is refused, never written into.
    if cat > "$tmp" && chmod "$mode" "$tmp" && mv -fT -- "$tmp" "$path"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# --- configuration --------------------------------------------------------------------------

# config_json: the user's settings ({accounts: [{name, switch_at, stop_at}], switch, renew_margin_s});
# {} when there are none.
config_json() {
    if [ -s "$BROKER_CONFIG" ] && jq -e 'type == "object"' "$BROKER_CONFIG" >/dev/null 2>&1; then
        cat "$BROKER_CONFIG"
    else
        printf '{}'
    fi
}

# switch_mode: auto (the default) or wait.
switch_mode() {
    local m
    m=$(config_json | jq -r '.switch // "auto"')
    case "$m" in wait) printf 'wait' ;; *) printf 'auto' ;; esac
}

# renew_margin_s: renew an access token this long before it expires (default an hour).
renew_margin_s() {
    local m
    m=$(config_json | jq -r '.renew_margin_s // 3600')
    case "$m" in ''|*[!0-9]*) m=3600 ;; esac
    printf '%s' "$m"
}

# logged_in_accounts: the accounts with a login, one name a line, in name order.
logged_in_accounts() {
    local d n
    [ -d "$ACCOUNTS" ] || return 0
    for d in "$ACCOUNTS"/*/; do
        [ -d "$d" ] || continue
        n=$(basename -- "$d")
        valid_name "$n" || continue
        [ -s "${d}.credentials.json" ] && printf '%s\n' "$n"
    done | LC_ALL=C sort
}

# cycle: the order accounts are used in, one name a line: the configured order (claude_accounts)
# of the accounts that have a login, then any other logged-in account in name order.
cycle() {
    local have
    have=$(logged_in_accounts)
    [ -n "$have" ] || return 0
    config_json | jq -r --arg have "$have" '
        ($have | split("\n") | map(select(length > 0))) as $h
        | (reduce ((.accounts // [])[] | .name | select(type == "string")) as $x
             ([]; if any(.[]; . == $x) then . else . + [$x] end)) as $order
        | [$order[] | select(. as $x | any($h[]; . == $x))]
          + [$h[] | select(. as $x | any($order[]; . == $x) | not)]
        | .[]'
}

# switch_at <account>: the weekly usage (percent) at which the broker moves away from it.
switch_at() {
    local v
    v=$(config_json | jq -r --arg n "$1" '[(.accounts // [])[] | select(.name == $n) | .switch_at][0] // 90')
    case "$v" in ''|*[!0-9]*) v=90 ;; esac
    printf '%s' "$v"
}

# stop_at <account>: its hard limit (percent of its week), "" when it has none.
stop_at() {
    config_json | jq -r --arg n "$1" '[(.accounts // [])[] | select(.name == $n) | .stop_at][0]
        | if type == "number" and . >= 1 and . <= 100 then floor else empty end'
}

# --- state ----------------------------------------------------------------------------------

state_json() {
    if [ -s "$STATE" ] && jq -e 'type == "object"' "$STATE" >/dev/null 2>&1; then
        cat "$STATE"
    else
        printf '{}'
    fi
}

# state_update <jq filter> [jq args...]: state.json changed by the filter, written whole. Says so
# in the log when it cannot be (a full or read-only claim), and returns 1: what follows a failed
# update must not be logged as done.
state_update() {
    local filter="$1" new
    shift
    if new=$(state_json | jq -c "$@" "$filter") && printf '%s\n' "$new" | write_file "$STATE" 0600; then
        return 0
    fi
    log "could not record the broker's state in ${STATE} (is its claim full or read-only?)"
    STATE_FAILED=1
    return 1
}

# --- credentials ----------------------------------------------------------------------------

account_creds() { printf '%s/%s/.credentials.json' "$ACCOUNTS" "$1"; }

# expires_s <account>: when the account's access token expires, epoch seconds (0 when unknown).
expires_s() {
    local ms
    ms=$(jq -r '.claudeAiOauth.expiresAt // 0' "$(account_creds "$1")" 2>/dev/null) || ms=0
    case "$ms" in ''|*[!0-9]*) ms=0 ;; esac
    printf '%s' $((ms / 1000))
}

# login_ends_s <account>: when the login itself ends, epoch seconds (0 when Claude Code did not say).
# A renewal does not move it: only logging in again does.
login_ends_s() {
    local ms
    ms=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0 | floor' "$(account_creds "$1")" 2>/dev/null) || ms=0
    case "$ms" in ''|*[!0-9]*) ms=0 ;; esac
    printf '%s' $((ms / 1000))
}

# day_hhmm <epoch-s>: a day and time, UTC, for people.
day_hhmm() { date -u -d "@${1}" '+%b %-d %H:%M UTC' 2>/dev/null || printf '%s' "$1"; }

# access_only <account>: the account's credentials with the refresh token left out, on stdout.
access_only() {
    jq -c '{claudeAiOauth: (.claudeAiOauth | del(.refreshToken))}
           | select(.claudeAiOauth.accessToken | type == "string" and length > 0)' \
        "$(account_creds "$1")" 2>/dev/null
}

# hhmm <epoch-s>: the time of day, UTC, for the log.
hhmm() { date -u -d "@${1}" +%H:%M:%SZ 2>/dev/null || printf '%s' "$1"; }

# LIMIT_WEEKLY_RE: Claude's words for its weekly limit, the same pattern the StopFailure hook
# reads a limit's kind with (aidc-claude-usage, .devcontainer/claude-usage.sh; a test keeps the
# two the same).
LIMIT_WEEKLY_RE='weekly|seven[ _-]?day|7[ -]day'

# limit_refusal <claude's output>: true when Claude refused the prompt for a usage limit (its
# weekly limit, by the hook's pattern, or a session or rate limit), not for a login it could not
# use.
limit_refusal() {
    printf '%s' "$1" | grep -Ei 'limit' >/dev/null || return 1
    printf '%s' "$1" | grep -Ei "${LIMIT_WEEKLY_RE}|(hit|reached|exceeded).{0,40}limit|limit.{0,20}(reached|resets|exceeded)|usage limit|rate limit" >/dev/null
}

# renew <account>: Claude Code refreshes the account's token when it is within the margin of
# expiring; recorded in state.json either way. Returns 1 on a failure.
#
# Success is judged by the stored token, never by Claude's exit: Claude Code refreshes before
# its API call, so a prompt then refused (the account at its weekly limit, say) has still
# renewed the login, and a token whose expiry moved on, or is beyond the margin, is renewed.
# Claude refreshes only in its own last minutes (BROKER_CLAUDE_WINDOW_S), so before that window
# a token left as it was is not due yet: after a prompt that ran well, or one refused for a usage
# limit (an account at its limit still needs its login kept), which is no failure. Any other
# failure before the window is recorded, but the next try still waits for the window
# (renew_next_s): one prompt a minute would be refused the same way for an hour. Inside the
# window every pass tries, and a prompt there that left the token unrenewed, whatever it said, is
# a failure, recorded and said (RENEWAL FAILING): a login that ended is still reported. A
# recorded failure is cleared by a later renewal, or when the token is found renewed already
# (by a login, or a session).
renew() {
    local name="$1" exp before now margin out rc=0 next why
    exp=$(expires_s "$name") now=$(now_s) margin=$(renew_margin_s)
    if [ "$exp" -gt $((now + margin)) ]; then
        if [ "$(state_json | jq -r --arg n "$name" '(.accounts[$n] // {}) | has("renew_error") or has("renew_next_s")')" = true ]; then
            state_update '.accounts[$n] |= del(.renew_error, .renew_next_s)' --arg n "$name" || return 1
            log "${name}: its access token is renewed already (it expires at $(hhmm "$exp"))"
        fi
        return 0
    fi
    # A login past its end cannot be renewed, and its last try said so: only a new login helps.
    local ends
    ends=$(login_ends_s "$name")
    if [ "$ends" -gt 0 ] && [ "$ends" -le "$now" ] && [ "$exp" -le "$now" ] \
        && [ -n "$(state_json | jq -r --arg n "$name" '.accounts[$n].renew_error // ""')" ]; then
        return 1
    fi
    next=$(state_json | jq -r --arg n "$name" '.accounts[$n].renew_next_s // 0')
    case "$next" in ''|*[!0-9]*) next=0 ;; esac
    # Inside Claude's window every pass tries, whatever an earlier try set.
    [ "$exp" -gt $((now + BROKER_CLAUDE_WINDOW_S)) ] && [ "$next" -gt "$now" ] && return 0
    before="$exp"
    log "renewing ${name} (its access token expires at $(hhmm "$exp"))"
    # The cheapest call that makes Claude Code refresh: `claude auth status` only reads the
    # stored login (Claude Code 2.1.332), so a one-word prompt to the smallest model, with no
    # tools, MCP servers, slash commands or session kept.
    out=$(CLAUDE_CONFIG_DIR="${ACCOUNTS}/${name}" HOME="${ACCOUNTS}/${name}" \
        timeout 120 "$BROKER_CLAUDE" -p --model haiku --tools "" --strict-mcp-config \
        --disable-slash-commands --no-session-persistence "Reply with the word ok." </dev/null 2>&1) || rc=$?
    exp=$(expires_s "$name") now=$(now_s)
    if [ "$exp" -gt $((now + margin)) ] || [ "$exp" -gt "$before" ]; then
        state_update '.accounts[$n] = ((.accounts[$n] // {}) + {renewed_at: $at} | del(.renew_error, .renew_next_s))' \
            --arg n "$name" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
        log "renewed ${name}"
        return 0
    fi
    if [ "$rc" != 0 ]; then
        out=$(printf '%s' "$out" | tr -d '\r' | tail -n 3 | tr '\n' ' ' | head -c 300)
    fi
    if [ "$exp" -gt $((now + BROKER_CLAUDE_WINDOW_S)) ]; then
        next=$((exp - BROKER_CLAUDE_WINDOW_S))
        if [ "$rc" = 0 ] || limit_refusal "$out"; then
            why="Claude Code refreshes a token only in its last minutes"
            [ "$rc" = 0 ] || why="Claude refused the prompt for a limit (${out}); it refreshes a token only in its last minutes"
            state_update '.accounts[$n] = ((.accounts[$n] // {}) + {renew_next_s: $x} | del(.renew_error))' \
                --arg n "$name" --argjson x "$next" || return 1
            log "${name}: renewal not due yet (${why}; it expires at $(hhmm "$exp")): next try at $(hhmm "$next")"
            return 0
        fi
        state_update '.accounts[$n] = ((.accounts[$n] // {}) + {renew_error: $e, renew_failed_at: $at, renew_next_s: $x})' \
            --arg n "$name" --arg e "${out:-claude exited ${rc}}" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson x "$next"
        log "could not renew ${name}: ${out:-claude exited ${rc}} (next try at $(hhmm "$next"), in Claude's own refresh window)"
        return 1
    fi
    [ "$rc" = 0 ] && out="Claude Code ran but did not refresh the token (it expires at $(hhmm "$exp"))"
    state_update '.accounts[$n] = ((.accounts[$n] // {}) + {renew_error: $e, renew_failed_at: $at} | del(.renew_next_s))' \
        --arg n "$name" --arg e "${out:-claude exited ${rc}}" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    log "could not renew ${name}: ${out:-claude exited ${rc}}"
    return 1
}

# --- usage and switching --------------------------------------------------------------------

# usage_reports: every session's fresh usage report, one JSON object a line ({session, account,
# seven_day, resets_at, at_s, judged}): what its statusline wrapper wrote, credited to the account
# the report names (the wrapper's, at the source); a report naming none is not counted. judged is
# "call_time" when the wrapper saw the numbers' API call begin after the broker named that
# account (claude-usage.sh: the entry the call answers is later than .aidc-account), else "".
usage_reports() {
    local f now fresh n
    now=$(now_s) fresh="$BROKER_USAGE_FRESH_S"
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        f="${BROKER_ACCESS}/${n}/.aidc-usage.json"
        read_session_file "$f" | jq -c --arg s "$n" --argjson now "$now" --argjson fresh "$fresh" '
            select(type == "object" and (.at_s | type) == "number" and ($now - .at_s) <= $fresh
                   and (.seven_day | type) == "number" and (.account | type) == "string" and .account != "")
            | {session: $s, account, seven_day, resets_at: (.resets_at // null), at_s,
               judged: (if .judged == "call_time" then "call_time" else "" end)}' 2>/dev/null
    done < <(sessions)
}

# rate_limited_since <epoch-s>: the sessions whose Claude hit its rate limit since then, one
# {session, account, at_s, kind} a line (their StopFailure rate_limit hook's .aidc-limit.json,
# naming the account it was on; kind weekly when Claude said the weekly limit was reached, else
# rate).
rate_limited_since() {
    local since="$1" f n
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        f="${BROKER_ACCESS}/${n}/.aidc-limit.json"
        read_session_file "$f" | jq -c --arg s "$n" --argjson since "$since" '
            select((.at_s | type) == "number" and .at_s > $since and (.account | type) == "string"
                   and .account != "")
            | {session: $s, account, at_s, kind: (if .kind == "weekly" then "weekly" else "rate" end)}' 2>/dev/null
    done < <(sessions)
}


# JQ_EPOCH: a reset time as Claude Code gives it (epoch seconds) or an ISO time, as epoch seconds;
# null when there is none.
JQ_EPOCH='def epoch: if type == "number" then . elif type == "string" then (sub("\\.[0-9]+"; "") | fromdateiso8601? // 0) else null end;'

# record_usage: what the sessions reported, into state.json per account (the newest report, with
# its source), and rate limits, which mark the account the session was on as at its limit.
#
# A report is credited only to the account whose credentials produced it. The session's status
# line shows the numbers of its last API call, which right after a switch are the previous
# account's under the new account's name. The wrapper drops those it can tell (claude-usage.sh)
# and marks a report judged by its call's time (judged "call_time": the call began after the
# session was put on the named account): that report is the named account's, counted whatever
# reset time another account shares, since Claude rounds reset times to the hour and two
# accounts can share one. Only a report the wrapper could not judge so is checked here: one
# carrying another account's stored numbers (its usage and its reset time both), and not the
# named account's own reset time, is that other account's, and is not counted.
#
# A session's limit event is authoritative for the account it was on: a weekly limit makes the
# account's usage 100% (source limit) until its week resets (its known reset time, else an hour);
# any other rate limit marks it limited for an hour.
record_usage() {
    local reports last limits line s acct t kind
    reports=$(usage_reports)
    if [ -n "$reports" ]; then
        state_update '
            reduce ($r | split("\n")[] | select(length > 0) | fromjson | select(.account != "")) as $x
              (.;
               ($x.resets_at) as $rx
               | (if $x.judged == "call_time" or $rx == null
                     or ((.accounts[$x.account].resets_at // null) == $rx) then false
                  else any((.accounts // {}) | to_entries[];
                           .key != $x.account and .value.resets_at == $rx
                           and .value.usage == $x.seven_day) end) as $others
               | if (((.accounts[$x.account].usage_at_s // 0) <= $x.at_s) and ($others | not))
                  then .accounts[$x.account] = ((.accounts[$x.account] // {})
                       + {usage: $x.seven_day, usage_at_s: $x.at_s, resets_at: $x.resets_at, usage_source: "statusline"})
                  else . end)' --arg r "$reports"
    fi
    last=$(state_json | jq -r '.limits_read_s // 0')
    limits=$(rate_limited_since "$last")
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        s=$(printf '%s' "$line" | jq -r .session) t=$(printf '%s' "$line" | jq -r .at_s)
        acct=$(printf '%s' "$line" | jq -r .account) kind=$(printf '%s' "$line" | jq -r .kind)
        if [ "$kind" = weekly ]; then
            log "session ${s} hit the weekly limit of ${acct}"
            state_update "${JQ_EPOCH}"'
                ((.accounts[$a].resets_at // null) | epoch) as $reset
                | .accounts[$a] = ((.accounts[$a] // {})
                    + {usage: 100, usage_at_s: $t, usage_source: "limit", limit_kind: "weekly",
                       limited_until_s: (if $reset != null and $reset > $t then $reset else $t + $d end)})' \
                --arg a "$acct" --argjson t "$t" --argjson d "$BROKER_LIMIT_S"
        else
            log "session ${s} hit the rate limit of ${acct}"
            state_update '.accounts[$a] = ((.accounts[$a] // {}) + {limited_until_s: ($t + $d), limit_kind: "rate"})' \
                --arg a "$acct" --argjson t "$t" --argjson d "$BROKER_LIMIT_S"
        fi
    done <<<"$limits"
    state_update '.limits_read_s = $n' --argjson n "$(now_s)"
}

# spent_reason <account> [<percent>]: why the account cannot be used now, as far as the broker
# knows: login_ended (its access token expired and renewing it fails), weekly_limit (a session hit
# its weekly limit, and its week has not reset), rate_limited (a session hit its rate limit within
# the hour), hard_limit (its weekly usage is at its stop_at), threshold (its weekly usage is at its switch_at, or <percent> when given, and its week
# has not reset); "" when it can be used (or nothing is known). A usage reading with no reset time
# counts as long as a limit with none does (BROKER_LIMIT_S): weeks later it says nothing (found
# 2026-12-04: a 100% from a limit four days old, after the week had reset, held an account spent
# with no end).
spent_reason() {
    local name="$1" at now
    at="${2:-$(switch_at "$name")}" now=$(now_s)
    local hard
    hard=$(hard_limit_until "$name")
    if [ "$(expires_s "$name")" -le "$now" ] \
        && [ -n "$(state_json | jq -r --arg n "$name" '.accounts[$n].renew_error // ""')" ]; then
        printf 'login_ended'
        return 0
    fi
    state_json | jq -r --arg n "$name" --argjson at "$at" --argjson now "$now" --argjson d "$BROKER_LIMIT_S" \
        --arg hard "$hard" "${JQ_EPOCH}"'
        (.accounts[$n] // {}) as $a
        | ($a.resets_at | epoch) as $reset
        | if ($a.limited_until_s // 0) > $now then (if $a.limit_kind == "weekly" then "weekly_limit" else "rate_limited" end)
          elif $hard != "" then "hard_limit"
          elif ($a.usage // -1) >= $at
               and (if $reset == null then (($a.usage_at_s // 0) + $d) > $now else $reset > $now end) then "threshold"
          else "" end' 2>/dev/null
}

# hard_limit_until <account>: the epoch second its hard limit holds until (its week's reset, or an
# hour after a reading with no reset time), "" when it is under it or has none.
hard_limit_until() {
    local stop
    stop=$(stop_at "$1")
    [ -n "$stop" ] || return 0
    state_json | jq -r --arg n "$1" --argjson stop "$stop" --argjson now "$(now_s)" --argjson d "$BROKER_LIMIT_S" "${JQ_EPOCH}"'
        (.accounts[$n] // {}) as $a
        | (($a.resets_at | epoch) // (($a.usage_at_s // 0) + $d)) as $until
        | if ($a.usage // -1) >= $stop and $until > $now then ($until | floor) else empty end' 2>/dev/null
}

# spent <account>: 0 when it cannot be used now (spent_reason), 1 when it can.
spent() { [ -n "$(spent_reason "$1")" ]; }

# ended_logins: the accounts whose login ended, in the order, on one line; "" when none did.
ended_logins() {
    local n out=""
    while IFS= read -r n; do
        [ -n "$n" ] && [ "$(spent_reason "$n")" = login_ended ] && out="${out}${out:+ }${n}"
    done < <(cycle)
    printf '%s' "$out"
}

# login_notice [<account>]: what to say of the logins (that account's only, when given): one that
# ended, else the one that ends first within BROKER_LOGIN_WARN_S; "" when neither.
login_notice() {
    local n ends now first="" first_ends=0
    now=$(now_s)
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        if [ "$(spent_reason "$n")" = login_ended ]; then
            printf "%s's login ended: aidc claude account add %s" "$n" "$n"
            return 0
        fi
        ends=$(login_ends_s "$n")
        [ "$ends" -gt 0 ] && [ "$ends" -le $((now + BROKER_LOGIN_WARN_S)) ] || continue
        [ -n "$first" ] && [ "$ends" -ge "$first_ends" ] || { first="$n" first_ends="$ends"; }
    done < <(if [ -n "${1:-}" ]; then printf '%s\n' "$1"; else cycle; fi)
    # Past its end it still serves until its last access token runs out: it cannot be renewed any more.
    if [ -n "$first" ] && [ "$first_ends" -le "$now" ]; then
        printf "%s's login ended: aidc claude account add %s" "$first" "$first"
        return 0
    fi
    [ -z "$first" ] || printf "%s's login ends %s: aidc claude account add %s" "$first" "$(day_hhmm "$first_ends")" "$first"
}

# at_limit <account>: 0 when a session on its own account must move on from it: its login ended,
# or it is at its limit (weekly or rate limit hit, weekly usage 100% or at its stop_at); not at its switch_at.
at_limit() { [ -n "$(spent_reason "$1" 100)" ]; }

# own_account <session>: the session's own account (use <account> <session>), or "".
own_account() { state_json | jq -r --arg s "$1" '(.own // {})[$s] // ""'; }

# decide_own: each session on an account of its own that is at its limit moves on to the next in
# the order that is not; one with none stays (its Claude says so when it is refused). An own
# account whose login was removed, or a session that is gone, is forgotten.
decide_own() {
    local s acct next list
    list=$(state_json | jq -r '(.own // {}) | to_entries[] | "\(.key) \(.value)"')
    while read -r s acct; do
        [ -n "$s" ] || continue
        if [ ! -d "${BROKER_ACCESS}/${s}" ] || [ ! -s "$(account_creds "$acct")" ]; then
            state_update 'del(.own[$s])' --arg s "$s"
            log "session ${s} back on the active account (${acct} $( [ -d "${BROKER_ACCESS}/${s}" ] && echo "has no login" || echo "session gone"))"
            continue
        fi
        at_limit "$acct" || continue
        next=$(next_account_under "$acct" 100)
        [ -n "$next" ] || continue
        state_update '.own[$s] = $n' --arg s "$s" --arg n "$next"
        log "session ${s} moved from ${acct} (at its limit) to ${next}"
    done <<<"$list"
}

# reason_text <account> <reason>: the reason in words, for the list, the log and the notices.
reason_text() {
    case "$2" in
        login_ended) printf 'its login ended (renewal failing): aidc claude account add %s' "$1" ;;
        weekly_limit) printf 'at its weekly limit (a session hit it)' ;;
        rate_limited) printf 'at its rate limit' ;;
        hard_limit) printf 'at its hard limit (%s%%)' "$(stop_at "$1")" ;;
        threshold) printf 'at its weekly threshold (%s%%)' "$(switch_at "$1")" ;;
    esac
}

# log_states: one log line per account whose state changed since the last one logged (usable,
# or why not), so the log says each change once.
log_states() {
    local n reason was
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        reason=$(spent_reason "$n")
        was=$(state_json | jq -r --arg n "$n" '.accounts[$n].state_logged // "none"')
        [ "${reason:-usable}" != "$was" ] || continue
        state_update '.accounts[$n] = ((.accounts[$n] // {}) + {state_logged: $r})' --arg n "$n" --arg r "${reason:-usable}" || continue
        if [ -n "$reason" ]; then log "${n}: $(reason_text "$n" "$reason")"; else log "${n}: usable"; fi
    done < <(cycle)
}

# next_account <after>: the first account after <after> in the cycle that is not spent; "" when
# every other one is.
next_account() { next_account_under "$1" ""; }

# next_account_under <after> [<percent>]: next_account, judging each by <percent> instead of its
# switch_at when given (a session's own account moves on at its limit).
next_account_under() {
    local after="$1" pct="${2:-}" list n i count start
    mapfile -t list < <(cycle)
    count=${#list[@]}
    [ "$count" -gt 0 ] || return 0
    start=0
    for i in "${!list[@]}"; do [ "${list[$i]}" = "$after" ] && start=$((i + 1)); done
    for ((i = 0; i < count; i++)); do
        n=${list[$(((start + i) % count))]}
        [ "$n" = "$after" ] && continue
        [ -n "$(spent_reason "$n" "$pct")" ] || { printf '%s' "$n"; return 0; }
    done
}

# decide: the active account after this pass, into state.json (active; waiting in wait mode;
# none_usable when no account can be used: logins_ended when none has a login that works,
# limits when every one is at a limit, paused when the active one is at its hard limit).
decide() {
    local active next first reason n ended=1
    active=$(state_json | jq -r '.active // ""')
    first=$(cycle | head -n1)
    if [ -z "$active" ] || [ ! -s "$(account_creds "$active")" ]; then
        [ -n "$first" ] || { state_update 'del(.active, .waiting, .none_usable)'; return 0; }
        state_update '.active = $a | del(.waiting)' --arg a "$first" || return 1
        log "active account: ${first}"
        active="$first"
    fi
    reason=$(spent_reason "$active")
    [ -n "$reason" ] || { state_update 'del(.waiting, .none_usable)'; return 0; }
    next=$(next_account "$active")
    # At its hard limit nothing more may run on it: an account past its threshold but not at a
    # limit of its own has room.
    local hard
    hard=$(hard_limit_until "$active")
    [ -n "$next" ] || [ -z "$hard" ] || next=$(next_account_under "$active" 100)
    if [ -z "$next" ]; then
        while IFS= read -r n; do
            [ -n "$n" ] && [ "$(spent_reason "$n")" != login_ended ] && ended=0
        done < <(cycle)
        local what=limits
        [ -z "$hard" ] || what=paused
        [ "$ended" = 1 ] && what=logins_ended
        local was
        was=$(state_json | jq -r '.none_usable // ""')
        state_update '.none_usable = $w | del(.waiting)' --arg w "$what" || return 1
        local gone
        gone=$(ended_logins)
        [ "$was" = "$what" ] \
            || log "no account can be used ($( if [ "$what" = logins_ended ]; then echo "every login ended: aidc claude account add <name> again for each"; elif [ -n "$gone" ]; then echo "login ended: ${gone}; the others at a limit"; else echo "every one at a limit"; fi )): $( [ -n "$hard" ] && echo "sessions pause on" || echo "staying on" ) ${active}"
        return 0
    fi
    # An account whose login ended serves nothing: the switch does not wait for the user.
    if [ "$(switch_mode)" = wait ] && [ "$reason" != login_ended ]; then
        local waited
        waited=$(state_json | jq -r '.waiting // ""')
        state_update '.waiting = $n | del(.none_usable)' --arg n "$next" || return 1
        [ "$waited" = "$next" ] \
            || log "${active} is $(reason_text "$active" "$reason"): switch to ${next} waiting for you (claude-broker use ${next})"
        return 0
    fi
    state_update '.active = $n | .switched_at = $at | .switched_from = $f | del(.waiting, .none_usable)' \
        --arg n "$next" --arg f "$active" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
    log "switched from ${active} ($(reason_text "$active" "$reason")) to ${next}"
}

# --- sessions -------------------------------------------------------------------------------

# session_folder <name>: the session's Claude config dir, made when missing (0700, the broker's
# uid being the session user's). The pod's own init step gives an existing one its owner and mode
# (the git agent's: uid 2000, group 1000), which this leaves as they are.
session_folder() {
    local dir="${BROKER_ACCESS}/$1"
    [ ! -L "$dir" ] || rm -f -- "$dir"
    if [ ! -d "$dir" ]; then
        mkdir -m 0700 -- "$dir" || return 1
    fi
    printf '%s' "$dir"
}

# write_session <name>: the active account's access-only credentials, its name, who Claude says
# it is logged in as (write_identity) and any notice, into the session's folder, each only when
# it changed (a rename Claude sees as a new file).
write_session() {
    local name="$1" dir active creds mode notice waiting
    dir=$(session_folder "$name") || { log "cannot ready ${name}'s folder"; return 1; }
    mode=0600
    [ "$name" = "$BROKER_GIT_SESSION" ] && mode=0640
    active=$(state_json | jq -r '.active // ""')
    # Its own account, when it has one (use <account> <session>).
    local own
    own=$(own_account "$name")
    [ -z "$own" ] || active="$own"
    if [ -z "$active" ]; then
        # Credentials the broker wrote go with its accounts; a session's own login stays.
        if [ -f "${dir}/.aidc-account" ]; then rm -f -- "${dir}/.credentials.json" "${dir}/.aidc-account"; fi
        rm -f -- "${dir}/.aidc-paused"
        printf 'no Claude account added: aidc claude account add <name>\n' | _write_if_changed "${dir}/.aidc-notice" "$mode"
        return 0
    fi
    creds=$(access_only "$active") || creds=""
    if [ -n "$creds" ]; then
        printf '%s\n' "$creds" | _write_if_changed "${dir}/.credentials.json" "$mode"  || return 1
    fi
    printf '%s\n' "$active" | _write_if_changed "${dir}/.aidc-account" "$mode" || return 1
    write_identity "$name" "$dir" "$active"
    waiting=$(state_json | jq -r '.waiting // ""')
    notice=""
    case "$(state_json | jq -r '.none_usable // ""')" in
        logins_ended) notice="every Claude account's login has ended: aidc claude account add <name> again for each (aidc claude account list)" ;;
        limits)
            notice="every Claude account is at a limit: staying on ${active} (aidc claude account list)"
            # Not at a limit but logged out: the user can put that right.
            local gone
            gone=$(ended_logins)
            [ -z "$gone" ] || notice="$(login_notice "${gone%% *}") (no other has room: staying on ${active})" ;;
    esac
    if [ -n "$own" ]; then
        # Its notice is its own account's: the shared account's state (a waiting switch, every
        # account at a limit) is not this session's.
        notice=""
        if [ "$(spent_reason "$own")" = login_ended ]; then
            notice="$(login_notice "$own")"
        elif [ -n "$(state_json | jq -r --arg a "$own" '.accounts[$a].renew_error // ""')" ]; then
            notice="${own}: renewal failing, see aidc claude account list"
        elif at_limit "$own"; then
            notice="${own} is at its limit and no other account can be used: aidc claude account use <name> ${name}"
            local out_of
            out_of=$(ended_logins)
            [ -z "$out_of" ] || notice="${own} is at its limit; $(login_notice "${out_of%% *}")"
        else
            notice=$(login_notice "$own")
        fi
    elif [ -n "$notice" ]; then
        :
    elif [ -n "$waiting" ]; then
        notice="${active} at its threshold: aidc claude account use ${waiting}"
    elif [ -n "$(state_json | jq -r --arg a "$active" '.accounts[$a].renew_error // ""')" ]; then
        notice="${active}: renewal failing, see aidc claude account list"
    else
        notice=$(login_notice)
    fi
    # Written last: a session that goes on finds its new account's credentials already there.
    local until
    until=$(hard_limit_until "$active")
    if [ -n "$until" ]; then
        notice="paused: ${active} is at its hard limit ($(stop_at "$active")%) until $(date -u -d "@${until}" '+%b %-d %H:%M UTC')"
        if [ -z "$own" ] && [ -n "$waiting" ]; then
            notice="${notice}; to go on now: aidc claude account use ${waiting}"
        else
            notice="${notice}; it goes on by itself then, or when another account has room"
            # One the user can give it now: an account that is only logged out.
            local logged_out
            logged_out=$(ended_logins)
            [ -z "$logged_out" ] || notice="${notice}. $(login_notice "${logged_out%% *}")"
        fi
        jq -n -c --arg why "$notice" --argjson u "$until" '{why: $why, until_s: $u}' \
            | _write_if_changed "${dir}/.aidc-paused" "$mode" || return 1
    else
        rm -f -- "${dir}/.aidc-paused"
    fi
    if [ -n "$notice" ]; then
        printf '%s\n' "$notice" | _write_if_changed "${dir}/.aidc-notice" "$mode"
    else
        rm -f -- "${dir}/.aidc-notice"
    fi
}

# write_identity <session> <dir> <account>: who the session's Claude says it is logged in as.
# Claude Code keeps the login's account (email, organization, plan) in its config dir's
# .claude.json, as oauthAccount, written at login and never after: a session whose credentials
# the broker changed went on showing the old account's email in /status. The account's own
# .claude.json, written by its login here, holds the right one; it replaces the session's when
# they name different accounts, every other key of the session's file kept. A session with no
# .claude.json yet (Claude has not started there) is left for a later pass. Not the git agent's:
# its Claude runs as another user and must stay the owner of a file it rewrites.
#
# The session's file is the session's to write, and a session may be prompt-injected
# (docs/security-model.md): what is read from it goes back into its folder, so it is read once,
# by an open that refuses a symbolic link (a link to an account's credentials here, swapped in
# after a check by name, would hand the session the refresh token) and does not wait on a pipe,
# and both the comparison and the new file come from that one read.
#
# Claude rewrites this file as it runs; one change of its own made between the read and the
# rename here is lost (a counter, a tip shown). Each write is logged: one a switch is the rule,
# one every pass would be Claude writing its old account back.
write_identity() {
    local name="$1" dir="$2" account="$3" src dst cur new
    [ "$name" != "$BROKER_GIT_SESSION" ] || return 0
    src="${ACCOUNTS}/${account}/.claude.json" dst="${dir}/.claude.json"
    [ -f "$src" ] || return 0
    cur=$(read_session_file "$dst") || return 0
    [ -n "$cur" ] || return 0
    printf '%s' "$cur" | jq -e --slurpfile a "$src" '
        . as $s
        | ($a[0] | type) == "object" and ($s | type) == "object"
          and ($a[0].oauthAccount | type) == "object" and ($a[0].oauthAccount.accountUuid | type) == "string"
          and ($s.oauthAccount.accountUuid? // "") != $a[0].oauthAccount.accountUuid' >/dev/null 2>&1 || return 0
    new=$(printf '%s' "$cur" | jq --slurpfile a "$src" '.oauthAccount = $a[0].oauthAccount' 2>/dev/null) || new=""
    [ -n "$new" ] || { log "could not name ${account} in ${name}'s .claude.json"; return 0; }
    if printf '%s\n' "$new" | write_file "$dst" 0600; then
        log "named ${account} in ${name}'s .claude.json"
    else
        log "could not name ${account} in ${name}'s .claude.json"
    fi
}

# _write_if_changed <path> <mode>: stdin to <path> by rename unless it holds that already.
_write_if_changed() {
    local path="$1" mode="$2" new cur
    new=$(cat)
    if cur=$(read_session_file "$path") && [ "$cur" = "$new" ]; then
        return 0
    fi
    printf '%s\n' "$new" | write_file "$path" "$mode"
}

# sessions: every session folder there is, one name a line.
sessions() {
    local d n
    [ -d "$BROKER_ACCESS" ] || return 0
    for d in "$BROKER_ACCESS"/*/; do
        [ -d "$d" ] || continue
        n=$(basename -- "$d")
        valid_name "$n" && printf '%s\n' "$n"
    done
}

# --- verbs ----------------------------------------------------------------------------------

# locked <function> [args...]: run it holding the broker's lock, so a pass, a login's pass, a
# use or a remove never run at once (two Claude Code processes refreshing one rotating refresh
# token, or one state update losing another's).
locked() {
    ( flock -w 900 9 || { log "the broker's lock stayed held: ${1} not run"; exit 1; }; "$@" ) 9>>"${BROKER_HOME}/.lock"
}

# do_pass: returns 1 when any state update or session write failed (serve says the pass failed).
do_pass() {
    local n bad=0
    STATE_FAILED=0
    # A temp file a killed pass left behind (passes hold the lock, so none this old is in use).
    [ ! -d "$STAGING" ] || find "$STAGING" -type f -mmin +10 -delete 2>/dev/null
    while IFS= read -r n; do
        [ -n "$n" ] && renew "$n"
    done < <(logged_in_accounts)
    record_usage
    log_states
    decide || bad=1
    decide_own
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        write_session "$n" || { log "could not write ${n}'s credentials"; bad=1; }
    done < <(sessions)
    [ "$bad" = 0 ] && [ "$STATE_FAILED" = 0 ]
}

do_serve() {
    mkdir -p -- "$ACCOUNTS" "$BROKER_ACCESS" || { log "cannot make ${ACCOUNTS}"; exit 1; }
    chmod 0700 "$BROKER_HOME" "$ACCOUNTS" 2>/dev/null || true
    log "serving (accounts: $(logged_in_accounts | paste -sd' ' -))"
    while :; do
        locked do_pass || log "a pass failed; trying again in ${BROKER_INTERVAL}s"
        sleep "$BROKER_INTERVAL"
    done
}

do_login() {
    local name="${1:-}" dir
    valid_name "$name" || { say "an account name is lower-case letters, digits and dashes (for example: work)"; return 2; }
    dir="${ACCOUNTS}/${name}"
    mkdir -p -- "$dir" && chmod 0700 "$dir" || { say "cannot make ${dir}"; return 1; }
    say "Logging in account ${name} with Claude's own login. Open the link it prints in your"
    say "browser, sign in to the Claude account you want as ${name}, and paste the code back here."
    CLAUDE_CONFIG_DIR="$dir" HOME="$dir" "$BROKER_CLAUDE" auth login --claudeai || {
        say "the login did not finish; nothing was changed for ${name}"; return 1; }
    if ! jq -e '.claudeAiOauth.refreshToken | type == "string" and length > 0' "${dir}/.credentials.json" >/dev/null 2>&1; then
        say "Claude logged in but left no renewable login in ${dir} (a token without a refresh token cannot be renewed here)"
        return 1
    fi
    locked state_update '.accounts[$n] = ((.accounts[$n] // {}) | del(.renew_error, .renew_failed_at, .renew_next_s))' --arg n "$name"
    say "account ${name} added"
    locked do_pass
}

do_remove() {
    local name="${1:-}"
    valid_name "$name" || { say "no such account: ${name}"; return 2; }
    [ -d "${ACCOUNTS}/${name}" ] || { say "no such account: ${name}"; return 1; }
    CLAUDE_CONFIG_DIR="${ACCOUNTS}/${name}" HOME="${ACCOUNTS}/${name}" timeout 60 "$BROKER_CLAUDE" auth logout </dev/null >/dev/null 2>&1 \
        || say "Claude's logout for ${name} did not finish (its login is removed here anyway)"
    rm -rf -- "${ACCOUNTS:?}/${name}"
    state_update 'del(.accounts[$n]) | if .active == $n then del(.active) else . end
                  | if .waiting == $n then del(.waiting) else . end' --arg n "$name"
    say "account ${name} removed"
    do_pass
}

do_use() {
    local name="${1:-}" session="${2:-}" n
    valid_name "$name" && [ -s "$(account_creds "$name")" ] || { say "no such account: ${name:-}"; return 1; }
    if [ -n "$(hard_limit_until "$name")" ]; then
        say "${name} is at its hard limit ($(stop_at "$name")%): nothing was changed. Use another account, or raise its stop_at in claude_accounts and run aidc claude broker start"
        return 1
    fi
    if [ "$(spent_reason "$name")" = login_ended ]; then
        say "${name}'s login ended: nothing was changed. Log it in again with aidc claude account add ${name}, then switch to it"
        return 1
    fi
    if [ -n "$session" ]; then
        valid_name "$session" && [ -d "${BROKER_ACCESS}/${session}" ] \
            || { say "no session ${session} uses the broker (a session uses it when it was made while the broker ran)"; return 1; }
        state_update '.own[$s] = $n' --arg s "$session" --arg n "$name" \
            || { say "could not record ${name} for ${session}"; return 1; }
        say "${session} is on ${name}, until you switch it again (aidc claude account use <name> ${session}, or every session with aidc claude account use <name>)"
        write_session "$session"
        return 0
    fi
    state_update '.active = $n | .switched_at = $at | del(.waiting, .own)' --arg n "$name" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || { say "could not record ${name} as the active account"; return 1; }
    say "active account: ${name}, in every session"
    while IFS= read -r n; do [ -n "$n" ] && write_session "$n"; done < <(sessions)
}

do_session() {
    local name="${1:-}"
    valid_name "$name" || { say "not a session name: ${name}"; return 2; }
    [ -n "$(state_json | jq -r '.active // ""')" ] || decide
    write_session "$name"
}

do_forget() {
    local name="${1:-}"
    valid_name "$name" || { say "not a session name: ${name}"; return 2; }
    local rc=0 left
    rm -rf -- "${BROKER_ACCESS:?}/${name}" || rc=$?
    state_update 'del(.own[$s])' --arg s "$name"
    # On a cluster the folder's own entry is in a claim whose top is root's: what it held is gone, and
    # the empty folder is not the broker's to remove. 3 says that apart from login files left behind.
    if [ "$rc" != 0 ] && [ -d "${BROKER_ACCESS}/${name}" ] && [ ! -L "${BROKER_ACCESS}/${name}" ] \
        && left=$(ls -A "${BROKER_ACCESS}/${name}" 2>/dev/null) && [ -z "$left" ]; then rc=3; fi
    # rm's answer is the one that counts: aidc kill falls back to a root removal when it failed.
    return "$rc"
}

# do_list [--json]: one row per account in the cycle's order.
do_list() {
    local json n rows="" st active waiting exp reason
    st=$(state_json)
    active=$(printf '%s' "$st" | jq -r '.active // ""')
    waiting=$(printf '%s' "$st" | jq -r '.waiting // ""')
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        exp=$(expires_s "$n")
        reason=$(spent_reason "$n")
        rows="${rows}$(printf '%s' "$st" | jq -c --arg n "$n" --arg active "$active" --arg waiting "$waiting" \
            --argjson at "$(switch_at "$n")" --argjson exp "$exp" --argjson spent "$([ -n "$reason" ] && echo true || echo false)" \
            --argjson ends "$(login_ends_s "$n")" --argjson warn "$BROKER_LOGIN_WARN_S" \
            --arg stop "$(stop_at "$n")" --arg reason "$reason" --arg why "$(reason_text "$n" "$reason")" --argjson now "$(now_s)" "${JQ_EPOCH}"'
            (.accounts[$n] // {}) as $a
            | ($a.resets_at | epoch) as $reset
            | {name: $n, active: ($n == $active), next: ($n == $waiting), switch_at: $at,
               stop_at: (if $stop == "" then null else ($stop | tonumber) end),
               expires_at: (if $exp > 0 then ($exp | todateiso8601) else null end),
               login_ends_at: (if $ends > 0 then ($ends | todateiso8601) else null end),
               login_ends_soon: ($ends > $now and $ends <= $now + $warn),
               login_ended: ($ends > 0 and $ends <= $now),
               usage: ($a.usage // null), usage_reset: ($a.usage != null and $reset != null and $reset <= $now), resets_at: ($a.resets_at // null),
               usage_source: (if $a.usage == null then null else ($a.usage_source // "statusline") end),
               usage_at: (if $a.usage_at_s == null then null else ($a.usage_at_s | todateiso8601) end),
               usage_age_s: (if $a.usage_at_s == null then null else ($now - $a.usage_at_s) end), spent: $spent,
               spent_reason: (if $reason == "" then null else $reason end),
               why: (if $why == "" then null else $why end),
               renewed_at: ($a.renewed_at // null), renew_error: ($a.renew_error // null)}')
"
    done < <(cycle)
    json=$(printf '%s' "$rows" | jq -s -c --arg mode "$(switch_mode)" --arg none "$(printf '%s' "$st" | jq -r '.none_usable // ""')" \
        --argjson own "$(printf '%s' "$st" | jq -c '.own // {}')" \
        --argjson paused "$([ -n "$active" ] && [ -n "$(hard_limit_until "$active")" ] && echo true || echo false)" \
        '{switch: $mode, paused: $paused, none_usable: (if $none == "" then null else $none end), accounts: ., own: $own}')
    if [ "${1:-}" = --json ]; then
        printf '%s\n' "$json"
        return 0
    fi
    printf '%s' "$json" | jq -r '
        "switch: \(.switch)",
        (if (.accounts | length) == 0 then "no accounts: aidc claude account add <name>" else
          (.accounts[] | "\(if .active then "*" elif .next then ">" else " " end) \(.name)  switch at \(.switch_at)%\(if .stop_at then "  stop at \(.stop_at)%" else "" end)  usage \(if .usage == null then "?" elif .usage_reset then "? (its week has reset since it was last seen)" else "\(.usage)% (\(if .usage_source == "limit" then "a session hit its limit" else "status line" end), \(.usage_age_s | if . < 60 then "just now" elif . < 3600 then "\(. / 60 | floor)m ago" elif . < 86400 then "\(. / 3600 | floor)h ago" else "\(. / 86400 | floor)d ago" end))" end)\(if .spent then " (\(.why))" else "" end)  expires \(.expires_at // "?")\(if .login_ends_soon then "  LOGIN ENDS \(.login_ends_at): aidc claude account add \(.name)" elif .login_ended and .spent_reason != "login_ended" then "  LOGIN ENDED \(.login_ends_at): aidc claude account add \(.name)" else "" end)\(if .renew_error then "  RENEWAL FAILING: \(.renew_error)" else "" end)")
         end),
        (if .none_usable == "logins_ended" then "NO ACCOUNT CAN BE USED: every login ended; aidc claude account add <name> again for each"
         elif .paused then "SESSIONS ARE PAUSED: the active account is at its hard limit; they go on when its week resets or another account has room\([.accounts[] | select(.spent_reason == "login_ended") | .name] | if length > 0 then "; log in again: \(join(", "))" else "" end)"
         elif .none_usable == "limits" and any(.accounts[]; .spent_reason == "login_ended") then "no account can be used: \([.accounts[] | select(.spent_reason == "login_ended") | .name] | join(", ")) must be logged in again, and the others are at a limit: staying on the active one"
         elif .none_usable == "limits" then "no account is under its limit: staying on the active one" else empty end),
        (if any(.accounts[]; .next) then "> waiting: aidc claude account use \([.accounts[] | select(.next) | .name][0])" else empty end),
        (.own | to_entries[] | "session \(.key) is on its own account: \(.value) (aidc claude account use <name> \(.key) moves it; aidc claude account use <name> moves every session)")'
}

main() {
    local verb="${1:-}"
    shift || true
    case "$verb" in
        serve) do_serve ;;
        pass) locked do_pass ;;
        login) do_login "$@" ;;
        remove) locked do_remove "$@" ;;
        list) do_list "$@" ;;
        use) locked do_use "$@" ;;
        session) locked do_session "$@" ;;
        forget) locked do_forget "$@" ;;
        *) say "usage: claude-broker serve|pass|login <account>|remove <account>|list [--json]|use <account> [<session>]|session <name>|forget <name>"; return 2 ;;
    esac
}

# Sourced by tests/unit/test-claude-broker.sh, which runs the functions that ship.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
