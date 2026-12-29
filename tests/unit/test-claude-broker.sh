#!/usr/bin/env bash
# Unit tests for the Claude account broker (broker/claude-broker.sh; K8S-16, K8S-17): accounts
# added by Claude's own login, renewed by Claude Code near expiry, the active account's
# credentials written into each session's folder without the refresh token, and switching on
# weekly usage or a rate limit, automatically or waiting for the user, around the cycle.
#
# Claude Code is a PATH stub (no network, no real login). Needs jq; skips without it.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/claude-broker-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

assert_eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc (want '$want', got '$got')"; FAIL=$((FAIL + 1))
    fi
}
assert_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: $desc (no '$needle' in: $(printf '%s' "$hay" | tail -5))"; FAIL=$((FAIL + 1)) ;;
    esac
}
assert_not_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  FAIL: $desc ('$needle' present in: $(printf '%s' "$hay" | tail -5))"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

# The claude stub: logs each call (with its CLAUDE_CONFIG_DIR) to $C_LOG.
#   auth login   writes a login for the account (its folder's name): access token at-<name>-1,
#                refresh token rt-<name>, expiring in $C_LOGIN_EXP_S seconds (default 8 hours);
#                C_NO_REFRESH=1 leaves the refresh token out
#   -p ...       a refresh, as Claude does before a call: the access token's number goes up and
#                it expires in 8 hours; C_RENEW_FAIL=1 fails without writing; C_RENEW_NOOP=1
#                answers ok and leaves the token as it is (Claude Code before its own refresh
#                window, the last minutes before expiry); C_RENEW_LIMIT=1 refuses the prompt
#                for the weekly limit, as Claude does, without refreshing; C_RENEW_LIMIT=refresh
#                refreshes first, as Claude Code does before its call, then refuses
#   auth logout  nothing
cat > "$SCRATCH/bin/claude" <<'STUB_CLAUDE_BROKER_r7'
#!/bin/sh
printf '%s|%s\n' "$(basename "$CLAUDE_CONFIG_DIR")" "$*" >> "$C_LOG"
f="$CLAUDE_CONFIG_DIR/.credentials.json"
name=$(basename "$CLAUDE_CONFIG_DIR")
case "$*" in
    "auth login"*)
        exp=$(( ($(date +%s) + ${C_LOGIN_EXP_S:-28800}) * 1000 ))
        if [ "${C_NO_REFRESH:-}" = 1 ]; then
            printf '{"claudeAiOauth":{"accessToken":"at-%s-1","expiresAt":%s,"scopes":["user:inference"],"subscriptionType":"max"}}\n' "$name" "$exp" > "$f"
        else
            printf '{"claudeAiOauth":{"accessToken":"at-%s-1","refreshToken":"rt-%s","expiresAt":%s,"scopes":["user:inference"],"subscriptionType":"max"}}\n' "$name" "$name" "$exp" > "$f"
        fi ;;
    "-p "*)
        [ "${C_RENEW_FAIL:-}" = 1 ] && { echo "OAuth token refresh failed: invalid_grant" >&2; exit 1; }
        [ "${C_RENEW_NOOP:-}" = 1 ] && { echo ok; exit 0; }
        [ "${C_RENEW_LIMIT:-}" = 1 ] && { echo "You've hit your weekly limit · resets Dec 2, 10am (UTC)"; exit 1; }
        n=$(jq -r '.claudeAiOauth.accessToken | split("-") | last | tonumber' "$f")
        exp=$(( ($(date +%s) + 28800) * 1000 ))
        jq -c --arg t "at-${name}-$((n + 1))" --argjson e "$exp" '.claudeAiOauth.accessToken = $t | .claudeAiOauth.expiresAt = $e' "$f" > "$f.new" && mv "$f.new" "$f"
        [ "${C_RENEW_LIMIT:-}" = refresh ] && { echo "You've hit your weekly limit · resets Dec 2, 10am (UTC)"; exit 1; }
        echo ok ;;
    "auth logout"*) : ;;
esac
STUB_CLAUDE_BROKER_r7
chmod +x "$SCRATCH/bin/claude"

# fresh: a new broker world (claims, config) for one case.
fresh() {
    W="$SCRATCH/w$1"
    rm -rf "$W"
    mkdir -p "$W/home" "$W/access" "$W/etc"
    export BROKER_HOME="$W/home" BROKER_ACCESS="$W/access" \
        BROKER_CONFIG="$W/etc/config.json" BROKER_CLAUDE="$SCRATCH/bin/claude" C_LOG="$W/claude.log"
    : > "$C_LOG"
    printf '%s' "${2:-{\}}" > "$BROKER_CONFIG"
}

broker() { bash "$AIDC_ROOT/broker/claude-broker.sh" "$@"; }

# usage <session> <account> <percent> [<resets_at epoch>] [<judged>]: the session's statusline
# report, naming the account it measured (the broker gave the session that account: checked);
# judged "call_time" as the wrapper marks a report whose call began after the switch.
usage() {
    assert_eq "(the session $1 is on $2)" "$2" "$(cat "$BROKER_ACCESS/$1/.aidc-account")"
    jq -n -c --arg a "$2" --argjson p "$3" --argjson r "${4:-null}" --argjson t "$(date +%s)" --arg j "${5:-}" \
        '{account: $a, seven_day: $p, resets_at: $r, at_s: $t} + (if $j != "" then {judged: $j} else {} end)' \
        > "$BROKER_ACCESS/$1/.aidc-usage.json"
}

echo "== an account added by Claude's own login reaches a session without its refresh token"
fresh 1
out=$(broker login work 2>&1)
assert_has "login says the account was added" "account work added" "$out"
assert_has "Claude's own login ran in the account's folder" "work|auth login --claudeai" "$(cat "$C_LOG")"
broker session s1 2>/dev/null
creds=$(cat "$BROKER_ACCESS/s1/.credentials.json" 2>/dev/null)
assert_eq "the session's credentials carry the access token" "at-work-1" "$(printf '%s' "$creds" | jq -r .claudeAiOauth.accessToken)"
assert_not_has "the refresh token never reaches a session" "rt-work" "$creds"
assert_eq "the session's folder names the account" "work" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "the session's credentials are its own (0600)" "600" "$(stat -c %a "$BROKER_ACCESS/s1/.credentials.json")"
assert_eq "the session's folder is closed to others (0700)" "700" "$(stat -c %a "$BROKER_ACCESS/s1")"
assert_eq "the broker's copy keeps the refresh token" "rt-work" "$(jq -r .claudeAiOauth.refreshToken "$BROKER_HOME/accounts/work/.credentials.json")"

echo "== a login with no renewable token is refused"
fresh 2
out=$(C_NO_REFRESH=1 broker login work 2>&1); rc=$?
assert_eq "it fails" "1" "$rc"
assert_has "and says why" "no renewable login" "$out"

echo "== names that could leave their folder are refused"
fresh 3
out=$(broker login ../x 2>&1); rc=$?
assert_eq "an account named ../x is refused" "2" "$rc"
out=$(broker session ../x 2>&1); rc=$?
assert_eq "a session named ../x is refused" "2" "$rc"
assert_eq "nothing was made outside the claims" "" "$(find "$W" -mindepth 1 -maxdepth 1 ! -name home ! -name access ! -name etc ! -name claude.log)"

echo "== with no account, a session is told how to add one"
fresh 4
broker session s1 2>/dev/null
assert_has "its notice says aidc claude account add" "aidc claude account add" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_eq "and it gets no credentials" "no" "$([ -e "$BROKER_ACCESS/s1/.credentials.json" ] && echo yes || echo no)"
printf '{"claudeAiOauth":{"accessToken":"own"}}' > "$BROKER_ACCESS/s1/.credentials.json"
broker pass 2>/dev/null
assert_eq "a session's own login is left as it is" "own" "$(jq -r .claudeAiOauth.accessToken "$BROKER_ACCESS/s1/.credentials.json")"

echo "== renewal: only near expiry, by Claude Code itself"
fresh 5
broker login work >/dev/null 2>&1
: > "$C_LOG"
broker pass 2>/dev/null
assert_not_has "a token far from expiry is not renewed" "-p" "$(cat "$C_LOG")"
fresh 6
C_LOGIN_EXP_S=600 broker login work >/dev/null 2>&1
broker session s1 2>/dev/null
broker pass 2>/dev/null
assert_has "a token within the margin is renewed by running Claude in its folder" "work|-p --model haiku" "$(cat "$C_LOG")"
assert_eq "the session gets the renewed token" "at-work-2" "$(jq -r .claudeAiOauth.accessToken "$BROKER_ACCESS/s1/.credentials.json")"
assert_has "the renewal is recorded" "renewed_at" "$(cat "$BROKER_HOME/state.json")"

echo "== a renewal Claude finds not due yet is no failure, and waits for Claude's own window"
fresh 18
# The login's own pass is the first try.
C_LOGIN_EXP_S=3000 C_RENEW_NOOP=1 broker login work >/dev/null 2>"$W/log1"
assert_has "the prompt that left the token as it was is logged as not due yet" "work: renewal not due yet" "$(cat "$W/log1")"
assert_not_has "never as a failure" "could not renew" "$(cat "$W/log1")"
assert_eq "the list shows no renewal failing" "null" "$(broker list --json | jq -r '.accounts[0].renew_error')"
assert_eq "the next try is set to Claude's window, 240s before expiry" "yes" \
    "$(jq -r --argjson e "$(( $(jq -r .claudeAiOauth.expiresAt "$BROKER_HOME/accounts/work/.credentials.json") / 1000 ))" \
        'if .accounts.work.renew_next_s == ($e - 240) then "yes" else "no" end' "$BROKER_HOME/state.json")"
C_RENEW_NOOP=1 broker pass 2>"$W/log2"; C_RENEW_NOOP=1 broker pass 2>>"$W/log2"
assert_eq "later passes before then run no prompt (one prompt so far, not one a minute)" "1" "$(grep -c -- '-p --model haiku' "$C_LOG")"
assert_eq "...and log nothing of it" "" "$(cat "$W/log2")"
jq '.claudeAiOauth.expiresAt = (now + 200 | floor) * 1000' "$BROKER_HOME/accounts/work/.credentials.json" > "$W/c" \
    && mv "$W/c" "$BROKER_HOME/accounts/work/.credentials.json"
C_RENEW_NOOP=1 broker pass 2>"$W/log3"
assert_has "inside Claude's window, a prompt that still did not refresh is a real failure, said" \
    "could not renew work: Claude Code ran but did not refresh the token" "$(cat "$W/log3")"
assert_has "...and shown in the list" "RENEWAL FAILING: Claude Code ran but did not refresh" "$(broker list 2>/dev/null)"
broker pass 2>"$W/log4"
assert_has "a refresh then is a renewal" "renewed work" "$(cat "$W/log4")"
assert_eq "...clearing the failure" "null" "$(broker list --json | jq -r '.accounts[0].renew_error')"

echo "== a failed renewal shows in the list and in the session's notice"
fresh 7
C_LOGIN_EXP_S=600 C_RENEW_FAIL=1 broker login work >/dev/null 2>&1
broker session s1 2>/dev/null
C_RENEW_FAIL=1 broker pass 2>"$W/log1"
list=$(broker list 2>/dev/null)
assert_has "the list says the renewal is failing, with Claude's words" "RENEWAL FAILING: OAuth token refresh failed: invalid_grant" "$list"
assert_eq "list --json carries it" "OAuth token refresh failed: invalid_grant" "$(broker list --json | jq -r '.accounts[0].renew_error')"
assert_has "the session's notice points to the list" "renewal failing" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_eq "a failure before Claude's window backs off to that window: the next pass runs no prompt" "1" "$(grep -c -- '-p --model haiku' "$C_LOG")"
assert_eq "...and the next try is set to the window" "yes" \
    "$(jq -r --argjson e "$(( $(jq -r .claudeAiOauth.expiresAt "$BROKER_HOME/accounts/work/.credentials.json") / 1000 ))" \
        'if .accounts.work.renew_next_s == ($e - 240) then "yes" else "no" end' "$BROKER_HOME/state.json")"
jq '.claudeAiOauth.expiresAt = (now + 200 | floor) * 1000' "$BROKER_HOME/accounts/work/.credentials.json" > "$W/c" \
    && mv "$W/c" "$BROKER_HOME/accounts/work/.credentials.json"
broker pass 2>/dev/null
assert_eq "a later good renewal clears it" "null" "$(broker list --json | jq -r '.accounts[0].renew_error')"

echo "== a renewal refused for the weekly limit"
fresh 19
# Before Claude's window: not due yet, no failure, one prompt (the login's own pass).
C_LOGIN_EXP_S=3000 C_RENEW_LIMIT=1 broker login work >/dev/null 2>"$W/log1"
assert_has "before Claude's window it is not due yet" "work: renewal not due yet (Claude refused the prompt for a limit" "$(cat "$W/log1")"
assert_not_has "...never a failure" "could not renew" "$(cat "$W/log1")"
assert_eq "...nor shown as one" "null" "$(broker list --json | jq -r '.accounts[0].renew_error')"
assert_not_has "...in the list either" "RENEWAL FAILING" "$(broker list 2>/dev/null)"
C_RENEW_LIMIT=1 broker pass 2>"$W/log2"; C_RENEW_LIMIT=1 broker pass 2>>"$W/log2"
assert_eq "later passes before the window run no prompt" "1" "$(grep -c -- '-p --model haiku' "$C_LOG")"
assert_eq "...and log nothing" "" "$(cat "$W/log2")"
# Inside the window: Claude Code refreshes before its call, so a refused prompt there renewed.
jq '.claudeAiOauth.expiresAt = (now + 200 | floor) * 1000' "$BROKER_HOME/accounts/work/.credentials.json" > "$W/c" \
    && mv "$W/c" "$BROKER_HOME/accounts/work/.credentials.json"
C_RENEW_LIMIT=refresh broker pass 2>"$W/log3"
assert_has "a refused prompt that refreshed the token is a renewal, whatever Claude's exit" "renewed work" "$(cat "$W/log3")"
assert_eq "...recorded as one" "null" "$(broker list --json | jq -r '.accounts[0].renew_error')"
# Inside the window, refused and not refreshed: a real failure, said (a login that ended).
jq '.claudeAiOauth.expiresAt = (now + 200 | floor) * 1000' "$BROKER_HOME/accounts/work/.credentials.json" > "$W/c" \
    && mv "$W/c" "$BROKER_HOME/accounts/work/.credentials.json"
C_RENEW_LIMIT=1 broker pass 2>"$W/log4"
assert_has "inside the window a refusal that left the token unrenewed is a failure" "could not renew work: You've hit your weekly limit" "$(cat "$W/log4")"
assert_has "...shown in the list" "RENEWAL FAILING: You've hit your weekly limit" "$(broker list 2>/dev/null)"
C_RENEW_LIMIT=1 broker pass 2>/dev/null
assert_eq "...and inside the window every pass tries" "4" "$(grep -c -- '-p --model haiku' "$C_LOG")"

echo "== a login that ended, while the others are at a limit: said, never called a limit"
fresh 60 '{"accounts":[{"name":"a"},{"name":"b"},{"name":"c"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1; broker login c >/dev/null 2>&1
broker session s1 2>/dev/null
# login_end ACCOUNT SECONDS-FROM-NOW [ended]: when its login ends; ended also expires its token, as Claude Code leaves it.
login_end() {
    jq --argjson s "$2" --arg e "${3:-}" '.claudeAiOauth.refreshTokenExpiresAt = ((now + $s | floor) * 1000)
        | if $e != "" then .claudeAiOauth.expiresAt = 0 else . end' "$BROKER_HOME/accounts/$1/.credentials.json" > "$W/c" \
        && mv "$W/c" "$BROKER_HOME/accounts/$1/.credentials.json"
}
login_end a -60 ended
now=$(date +%s)
jq --argjson t "$now" '.active = "b" | .accounts.a += {usage: 83, usage_at_s: ($t - 900000), resets_at: ($t - 800000)}
    | .accounts.b += {usage: 94, usage_at_s: $t, resets_at: ($t + 86400)}
    | .accounts.c += {usage: 90, usage_at_s: $t, resets_at: ($t + 86400)}' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
: > "$C_LOG"
C_RENEW_FAIL=1 broker pass 2>"$W/log1"
list=$(broker list 2>/dev/null)
assert_eq "it stays on the active account" "b" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_has "the list names the account to log in again" "no account can be used: a must be logged in again, and the others are at a limit" "$list"
assert_not_has "...and does not call it a limit" "no account is under its limit" "$list"
assert_has "a usage from before its week reset is not shown as its usage" "a  switch at 90%  usage ? (its week has reset since it was last seen)" "$list"
assert_eq "...and list --json marks it" "true false" "$(broker list --json | jq -r '[.accounts[] | select(.name != "c") | .usage_reset] | join(" ")')"
assert_eq "the session is told what to do" "a's login ended: aidc claude account add a (no other has room: staying on b)" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_has "the log says the same" "login ended: a; the others at a limit" "$(cat "$W/log1")"
C_RENEW_FAIL=1 broker pass 2>"$W/log2"
assert_eq "a login past its end is tried once, not every pass" "1" "$(grep -c '^a|-p' "$C_LOG")"
assert_eq "...and logged once" "" "$(cat "$W/log2")"
out=$(broker use a 2>&1); rc=$?
assert_eq "switching to it by hand is refused" "1 b" "$rc $(broker list --json | jq -r '.accounts[] | select(.active) | .name')"
assert_has "...saying how to log it in" "aidc claude account add a" "$out"
out=$(broker use a s1 2>&1); rc=$?
assert_eq "...for one session too" "1 {}" "$rc $(broker list --json | jq -c .own)"
broker login a >/dev/null 2>&1
assert_eq "logged in again, every session moves to it at once" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...with no notice left" "no" "$([ -e "$BROKER_ACCESS/s1/.aidc-notice" ] && echo yes || echo no)"

echo "== a login is said to end, and to have ended, while other accounts still have room"
fresh 61 '{"accounts":[{"name":"a"},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
login_end b 345600; broker pass 2>/dev/null
assert_eq "four days before, nothing is said" "no" "$([ -e "$BROKER_ACCESS/s1/.aidc-notice" ] && echo yes || echo no)"
login_end a 172800; login_end b 86400; broker pass 2>/dev/null
assert_has "within three days the sessions are told, the first to end named" "b's login ends " "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_has "...with the command" "aidc claude account add b" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_eq "the list warns of both" "2" "$(broker list 2>/dev/null | grep -c 'LOGIN ENDS ')"
login_end b -60; broker pass 2>/dev/null
assert_eq "ended, with its last token still good: the sessions are told it ended" "b's login ended: aidc claude account add b" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_has "...and so does the list say" ": aidc claude account add b" "$(broker list 2>/dev/null | grep '  b  .*  LOGIN ENDED ')"
assert_eq "...and list --json" "false true" "$(broker list --json | jq -r '[.accounts[].login_ended] | join(" ")')"
login_end b -60 ended; C_RENEW_FAIL=1 broker pass 2>/dev/null
assert_eq "...and the list says it once when the token is gone too" "0 1" "$(broker list 2>/dev/null | grep -c 'LOGIN ENDED ') $(broker list 2>/dev/null | grep -c 'its login ended')"
assert_eq "an unused account's login that ended is said at once, before it is needed" "b's login ended: aidc claude account add b" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
broker use a s1 2>/dev/null
assert_has "a session on its own account hears of that account's login only" "a's login ends " "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"

echo "== a login that ended is said to a paused session, and to one on its own account"
fresh 62 '{"accounts":[{"name":"a","stop_at":50},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null; broker session s2 2>/dev/null
broker use b s2 2>/dev/null
login_end b -60 ended
usage s1 a 60 "$(( $(date +%s) + 86400 ))"
C_RENEW_FAIL=1 broker pass 2>/dev/null
assert_has "paused: it says which account to log in again" "another account has room. b's login ended: aidc claude account add b" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_has "...and so does what its hook shows" "aidc claude account add b" "$(jq -r .why "$BROKER_ACCESS/s1/.aidc-paused")"
assert_has "...and the list" "SESSIONS ARE PAUSED: the active account is at its hard limit; they go on when its week resets or another account has room; log in again: b" "$(broker list 2>/dev/null)"
assert_eq "its own account's login ended: its notice says that, with the command" "b's login ended: aidc claude account add b" "$(cat "$BROKER_ACCESS/s2/.aidc-notice")"
broker login b >/dev/null 2>&1
assert_eq "logged in again, the paused session goes on with it" "b no" "$(cat "$BROKER_ACCESS/s1/.aidc-account") $([ -e "$BROKER_ACCESS/s1/.aidc-paused" ] && echo yes || echo no)"
broker use b 2>/dev/null; broker use b s2 2>/dev/null
login_end a -60 ended
usage s2 b 100 "$(( $(date +%s) + 86400 ))"
C_RENEW_FAIL=1 broker pass 2>/dev/null
assert_eq "its own account at its limit, the other logged out: it says which to log in" "b is at its limit; a's login ended: aidc claude account add a" "$(cat "$BROKER_ACCESS/s2/.aidc-notice")"

echo "== a failure is cleared when the token is found renewed already"
fresh 20
C_LOGIN_EXP_S=200 C_RENEW_FAIL=1 broker login work >/dev/null 2>&1
assert_eq "(the renewal failed)" "OAuth token refresh failed: invalid_grant" "$(broker list --json | jq -r '.accounts[0].renew_error')"
jq '.claudeAiOauth.expiresAt = (now + 28800 | floor) * 1000' "$BROKER_HOME/accounts/work/.credentials.json" > "$W/c" \
    && mv "$W/c" "$BROKER_HOME/accounts/work/.credentials.json"
: > "$C_LOG"
broker pass 2>"$W/log1"
assert_eq "a token renewed elsewhere clears the failure" "null" "$(broker list --json | jq -r '.accounts[0].renew_error')"
assert_not_has "...without a prompt" "-p" "$(cat "$C_LOG")"
assert_has "...and says so once" "work: its access token is renewed already" "$(cat "$W/log1")"
broker pass 2>"$W/log2"
assert_eq "...once" "" "$(cat "$W/log2")"

echo "== the broker reads the weekly limit with the StopFailure hook's own words"
assert_eq "the same pattern in both" \
    "$(grep -o "grep -Ei '[^']*' >/dev/null && kind=weekly" "$AIDC_ROOT/.devcontainer/claude-usage.sh" | sed "s/^grep -Ei '//; s/' >\/dev\/null && kind=weekly$//")" \
    "$(sed -n "s/^LIMIT_WEEKLY_RE='\(.*\)'$/\1/p" "$AIDC_ROOT/broker/claude-broker.sh")"

echo "== switching on weekly usage, automatically, in the configured order"
fresh 8 '{"accounts":[{"name":"work","switch_at":90},{"name":"personal","switch_at":70}],"switch":"auto"}'
broker login personal >/dev/null 2>&1
broker login work >/dev/null 2>&1
broker session s1 2>/dev/null; broker session s2 2>/dev/null
jq 'del(.active)' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
broker pass 2>/dev/null
assert_eq "with none active, the first account of the configured order is (not of name order)" "work" "$(broker list --json | jq -r '.accounts[] | select(.active) | .name')"
usage s1 work 89
broker pass 2>/dev/null
assert_eq "below its threshold it stays" "work" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
usage s1 work 91
broker pass 2>/dev/null
assert_eq "at its threshold the broker moves to the next account" "personal" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "every session gets the new account's token" "at-personal-1" "$(jq -r .claudeAiOauth.accessToken "$BROKER_ACCESS/s2/.credentials.json")"
broker pass 2>/dev/null
assert_eq "the old account's report, still in place after the switch, is not counted for the new one" "personal" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...the new account has no usage yet" "null" "$(broker list --json | jq -r '.accounts[] | select(.name == "personal") | .usage')"
jq -c 'del(.account)' "$BROKER_ACCESS/s1/.aidc-usage.json" > "$W/u" && mv "$W/u" "$BROKER_ACCESS/s1/.aidc-usage.json"
broker pass 2>/dev/null
assert_eq "a report naming no account is not counted" "null" "$(broker list --json | jq -r '.accounts[] | select(.name == "personal") | .usage')"
usage s1 personal 75 "$(( $(date +%s) + 86400 ))"
broker pass 2>/dev/null
assert_eq "when every other account is spent too, it stays" "personal" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_has "and the list says why" "(at its weekly threshold (70%))" "$(broker list 2>/dev/null)"
assert_has "...and that no account is under its limit" "no account is under its limit" "$(broker list 2>/dev/null)"
assert_has "the sessions are told" "every Claude account is at a limit" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"

echo "== the order is a cycle; a usage past its reset time no longer counts"
fresh 9 '{"accounts":[{"name":"a","switch_at":50},{"name":"b","switch_at":50}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
usage s1 a 60 "$(( $(date +%s) - 10 ))"   # a's week was reset already
broker pass 2>/dev/null
assert_eq "usage from before its reset does not move it" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
usage s1 a 60 "$(( $(date +%s) + 3600 ))"
broker pass 2>/dev/null
assert_eq "a -> b" "b" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
jq '.accounts.a.resets_at = 1' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
usage s1 b 80 "$(( $(date +%s) + 3600 ))"
broker pass 2>/dev/null
assert_eq "b -> a again: after the last comes the first" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"

echo "== any number of accounts: four, one unlisted, a spent one skipped, the cycle wraps"
fresh 21 '{"accounts":[{"name":"w","switch_at":50},{"name":"x","switch_at":50},{"name":"y","switch_at":50}]}'
broker login w >/dev/null 2>&1; broker login x >/dev/null 2>&1; broker login y >/dev/null 2>&1
broker login z >/dev/null 2>&1
broker session s1 2>/dev/null
broker pass 2>/dev/null
assert_eq "the first of the configured order is used first" "w" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "the cycle: the configured order, then the unlisted account" "w x y z" \
    "$(broker list --json | jq -r '[.accounts[].name] | join(" ")')"
usage s1 w 60 "$(( $(date +%s) + 3600 ))"
broker pass 2>/dev/null
assert_eq "w -> x" "x" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
# y hit its weekly limit in another session (the broker's record of it)
jq --argjson t "$(( $(date +%s) + 3600 ))" '.accounts.y.limited_until_s = $t | .accounts.y.limit_kind = "weekly"' \
    "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
# x's own numbers (70%, its own reset time): a report carrying w's stored usage and reset time
# both would be taken for w's and not counted, which on a fast runner (both reset times in one
# second) left the session on x
usage s1 x 70 "$(( $(date +%s) + 7200 ))"
broker pass 2>/dev/null
assert_eq "x -> z: y, at its weekly limit, is skipped" "z" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
jq '.accounts.w.resets_at = 1' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
usage s1 z 95 "$(( $(date +%s) + 3600 ))"
broker pass 2>/dev/null
assert_eq "z -> w: past the fourth comes the first, whose week reset" "w" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"

echo "== wait mode: the switch waits for the user"
fresh 10 '{"accounts":[{"name":"work","switch_at":90},{"name":"personal","switch_at":90}],"switch":"wait"}'
broker login work >/dev/null 2>&1; broker login personal >/dev/null 2>&1
broker session s1 2>/dev/null
usage s1 work 95
broker pass 2>/dev/null
assert_eq "the active account stays" "work" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_has "the session's notice names the command" "aidc claude account use personal" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_has "the list says it waits" "> waiting: aidc claude account use personal" "$(broker list 2>/dev/null)"
broker use personal 2>/dev/null
assert_eq "use switches at once" "at-personal-1" "$(jq -r .claudeAiOauth.accessToken "$BROKER_ACCESS/s1/.credentials.json")"
assert_eq "and clears the waiting switch" "no" "$([ -e "$BROKER_ACCESS/s1/.aidc-notice" ] && echo yes || echo no)"
out=$(broker use nosuch 2>&1); rc=$?
assert_eq "use refuses an account that has no login" "1" "$rc"

echo "== a session's rate limit moves the broker on (StopFailure rate_limit)"
fresh 11 '{"accounts":[{"name":"work"},{"name":"personal"}]}'
broker login work >/dev/null 2>&1; broker login personal >/dev/null 2>&1
broker session s1 2>/dev/null
broker pass 2>/dev/null
printf '{"account":"work","at_s":%s}\n' "$(( $(date +%s) - 7200 ))" > "$BROKER_ACCESS/s1/.aidc-limit.json"
broker pass 2>/dev/null
assert_eq "a rate limit from before the last pass does not" "work" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
sleep 1
printf '{"account":"work","at_s":%s}\n' "$(date +%s)" > "$BROKER_ACCESS/s1/.aidc-limit.json"
broker pass 2>/dev/null
assert_eq "a new one does" "personal" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
ln -s /etc/passwd "$BROKER_ACCESS/s1/.aidc-usage.json"
broker pass 2>/dev/null
assert_eq "a usage file that is a symlink is not read" "personal" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"

echo "== after a weekly-limit switch, the old account's week is never credited to the new one"
# Seen live: a session's first call hit main's weekly limit; the broker switched it to second;
# then its status line, still showing that call's numbers, reported main's week as second's.
fresh 19 '{"accounts":[{"name":"main","switch_at":90},{"name":"second","switch_at":90}]}'
broker login main >/dev/null 2>&1; broker login second >/dev/null 2>&1
broker session s1 2>/dev/null
R_MAIN=$(( $(date +%s) + 86400 ))
usage s1 main 70 "$R_MAIN"
broker pass 2>/dev/null
assert_has "the list gives the usage's source and age" "usage 70% (status line, just now)" "$(broker list 2>/dev/null)"
assert_eq "list --json too" "statusline" "$(broker list --json | jq -r '.accounts[] | select(.name == "main") | .usage_source')"
sleep 1
printf '{"account":"main","at_s":%s,"kind":"weekly"}\n' "$(date +%s)" > "$BROKER_ACCESS/s1/.aidc-limit.json"
broker pass 2>"$W/log1"
assert_eq "the weekly limit moves the session to second" "second" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_has "the log names the weekly limit" "session s1 hit the weekly limit of main" "$(cat "$W/log1")"
assert_eq "the limit event is authoritative: main is at 100%, from the limit" "100 limit" \
    "$(broker list --json | jq -r '.accounts[] | select(.name == "main") | "\(.usage) \(.usage_source)"')"
assert_has "the list says why, and where the number came from" "usage 100% (a session hit its limit, just now) (at its weekly limit (a session hit it))" "$(broker list 2>/dev/null)"
assert_eq "main stays limited until its week resets" "$R_MAIN" "$(jq -r '.accounts.main.limited_until_s' "$BROKER_HOME/state.json")"
usage s1 second 100 "$R_MAIN"
broker pass 2>/dev/null
assert_eq "a report under second's name carrying main's week is not second's" "null" \
    "$(broker list --json | jq -r '.accounts[] | select(.name == "second") | .usage')"
assert_eq "so second is not marked at its threshold, and the session stays on it" "second" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_not_has "...and nothing claims every account is at a limit" "no account is under its limit" "$(broker list 2>/dev/null)"
usage s1 second 5 "$(( R_MAIN + 3600 ))"
broker pass 2>/dev/null
assert_eq "second's own week is counted" "5" "$(broker list --json | jq -r '.accounts[] | select(.name == "second") | .usage')"

echo "== two accounts whose weeks reset at the same hour each have their own usage"
# Claude rounds reset times to the hour, so two accounts opened in the same hour share one. A
# shared reset time alone must not drop the second account's reports, or its threshold never fires.
fresh 23 '{"accounts":[{"name":"a","switch_at":90},{"name":"b","switch_at":90}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
R_SAME=$(( $(date +%s) + 86400 ))
usage s1 a 40 "$R_SAME"
broker pass 2>/dev/null
assert_eq "(a's usage is counted)" "40" "$(broker list --json | jq -r '.accounts[] | select(.name == "a") | .usage')"
broker use b 2>/dev/null
usage s1 b 40 "$R_SAME" call_time
broker pass 2>/dev/null
assert_eq "b's report, judged by its call's time, is b's though a holds the same reset time and usage" "40" \
    "$(broker list --json | jq -r '.accounts[] | select(.name == "b") | .usage')"
assert_eq "a keeps its own number" "40" "$(broker list --json | jq -r '.accounts[] | select(.name == "a") | .usage')"
sleep 1
usage s1 b 95 "$R_SAME"
broker pass 2>/dev/null
assert_eq "b's later reports are counted too (the reset time is b's own now)" "95" \
    "$(broker list --json | jq -r '.accounts[] | select(.name == "b") | .usage')"
assert_eq "so b's threshold fires: the session moves off b" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
fresh 24 '{"accounts":[{"name":"a"},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
usage s1 a 40 "$R_SAME"; broker pass 2>/dev/null
broker use b 2>/dev/null
usage s1 b 12 "$R_SAME"
broker pass 2>/dev/null
assert_eq "a report the wrapper could not judge, with a's reset time but not a's usage, is b's" "12" \
    "$(broker list --json | jq -r '.accounts[] | select(.name == "b") | .usage')"
jq 'del(.accounts.b.usage, .accounts.b.usage_at_s, .accounts.b.resets_at, .accounts.b.usage_source)' \
    "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
sleep 1
usage s1 b 40 "$R_SAME"
broker pass 2>/dev/null
assert_eq "one carrying a's very numbers (usage and reset time) under b's name is a's, not counted for b" "null" \
    "$(broker list --json | jq -r '.accounts[] | select(.name == "b") | .usage')"

echo "== an account whose login ended (expired, renewal failing) is moved away from"
fresh 14 '{"accounts":[{"name":"a"},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
assert_eq "(a is active)" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
jq '.claudeAiOauth.expiresAt = 1000' "$BROKER_HOME/accounts/a/.credentials.json" > "$W/c" && mv "$W/c" "$BROKER_HOME/accounts/a/.credentials.json"
C_RENEW_FAIL=1 broker pass 2>"$W/log1"
assert_eq "its sessions move to the next healthy account" "b" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "list says why, with the command" "its login ended (renewal failing): aidc claude account add a" \
    "$(broker list --json | jq -r '.accounts[] | select(.name == "a") | .why')"
assert_has "the log says the change and the switch" "a: its login ended (renewal failing)" "$(cat "$W/log1")"
C_RENEW_FAIL=1 broker pass 2>"$W/log2"
assert_eq "...once: a pass with no change logs nothing of it" "0" "$(grep -c 'a: its login ended' "$W/log2")"
jq '.claudeAiOauth.expiresAt = 1000' "$BROKER_HOME/accounts/b/.credentials.json" > "$W/c" && mv "$W/c" "$BROKER_HOME/accounts/b/.credentials.json"
C_RENEW_FAIL=1 broker pass 2>/dev/null
assert_has "with no account usable, the sessions are told every account needs adding again" \
    "every Claude account's login has ended: aidc claude account add <name> again for each" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_has "...and the list" "NO ACCOUNT CAN BE USED" "$(broker list 2>/dev/null)"
fresh 16 '{"accounts":[{"name":"a"},{"name":"b"}],"switch":"wait"}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
jq '.claudeAiOauth.expiresAt = 1000' "$BROKER_HOME/accounts/a/.credentials.json" > "$W/c" && mv "$W/c" "$BROKER_HOME/accounts/a/.credentials.json"
C_RENEW_FAIL=1 broker pass 2>/dev/null
assert_eq "in wait mode too: a login that ended does not wait for the user" "b" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"

echo "== a state that cannot be recorded is said, and no switch is logged as done"
fresh 17 '{"accounts":[{"name":"a","switch_at":50},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
usage s1 a 60
chmod 0400 "$BROKER_HOME/state.json"; chmod 0500 "$BROKER_HOME"
out=$(broker pass 2>&1); rc=$?
chmod 0700 "$BROKER_HOME"; chmod 0600 "$BROKER_HOME/state.json"
assert_has "the failed write is said" "could not record the broker's state" "$out"
assert_eq "no switch is logged that was not recorded" "0" "$(printf '%s' "$out" | grep -c 'switched from')"
assert_eq "the pass reports it failed" "1" "$rc"

echo "== passes never run at once"
fresh 15
broker login work >/dev/null 2>&1
( exec 9>>"$BROKER_HOME/.lock"; flock 9; sleep 3 ) &
holder=$!
sleep 1
start=$(date +%s); broker pass 2>/dev/null; took=$(( $(date +%s) - start ))
wait "$holder"
assert_eq "a pass waits for the one holding the lock" "yes" "$([ "$took" -ge 1 ] && echo yes)"

echo "== the git agent reads its credentials through their group; forget removes a session's"
fresh 12
broker login work >/dev/null 2>&1
mkdir -m 0770 "$BROKER_ACCESS/git"
broker session git 2>/dev/null
assert_eq "git's folder keeps the mode its pod gave it" "770" "$(stat -c %a "$BROKER_ACCESS/git")"
assert_eq "git's credentials 0640" "640" "$(stat -c %a "$BROKER_ACCESS/git/.credentials.json")"
mkdir "$BROKER_ACCESS/s9" "$BROKER_ACCESS/s9/.credentials.json"
broker session s9 2>/dev/null
assert_eq "a .credentials.json a session made a folder is never written into" "" "$(ls -A "$BROKER_ACCESS/s9/.credentials.json")"
broker session s1 2>/dev/null
broker forget s1 2>/dev/null
assert_eq "forget removes the folder" "no" "$([ -e "$BROKER_ACCESS/s1" ] && echo yes || echo no)"

echo "== remove logs the account out and moves on"
fresh 13
broker login work >/dev/null 2>&1; broker login personal >/dev/null 2>&1
broker session s1 2>/dev/null
first=$(cat "$BROKER_ACCESS/s1/.aidc-account")
broker remove "$first" >/dev/null 2>&1
assert_has "Claude's logout ran for it" "${first}|auth logout" "$(cat "$C_LOG")"
assert_eq "its folder is gone" "no" "$([ -e "$BROKER_HOME/accounts/$first" ] && echo yes || echo no)"
assert_eq "the session is on the other account" "1" "$(cat "$BROKER_ACCESS/s1/.aidc-account" | grep -cvx "$first")"


echo "== one session on an account of its own (owner ruling 2026-12-04)"
fresh 40 '{"accounts":[{"name":"a","switch_at":90},{"name":"b","switch_at":90},{"name":"c","switch_at":90}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1; broker login c >/dev/null 2>&1
broker session s1 2>/dev/null; broker session s2 2>/dev/null
out=$(broker use b s1 2>&1)
assert_has "use <account> <session> says it, and how it ends" "s1 is on b, until you switch it again" "$out"
assert_eq "that session is on it" "b" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...with its credentials" "at-b-1" "$(jq -r .claudeAiOauth.accessToken "$BROKER_ACCESS/s1/.credentials.json")"
assert_eq "the others stay on the active account" "a" "$(cat "$BROKER_ACCESS/s2/.aidc-account")"
assert_has "list names it" "session s1 is on its own account: b" "$(broker list 2>/dev/null)"
assert_eq "...in --json too" '{"s1":"b"}' "$(broker list --json | jq -c .own)"
usage s2 a 95 $(( $(date +%s) + 86400 ))
broker pass 2>/dev/null
assert_eq "the active account at its switch_at: the others move on" "b" "$(cat "$BROKER_ACCESS/s2/.aidc-account")"
broker use c 2>/dev/null
assert_eq "...and a switch of every session moves them" "c" "$(cat "$BROKER_ACCESS/s2/.aidc-account")"
assert_eq "...that session too: its own account is over" "c" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...and forgotten" '{}' "$(broker list --json | jq -c .own)"
broker use a s1 2>/dev/null
broker use b 2>/dev/null
broker use a s1 2>/dev/null
usage s1 a 95 $(( $(date +%s) + 86400 ))
broker pass 2>/dev/null
assert_eq "its own account past its switch_at, under its limit: it stays" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
sleep 1
usage s1 a 100 $(( $(date +%s) + 86400 ))
broker pass 2>"$W/own.log"
assert_eq "at its limit (100%): it moves on to the next account in the order that is not" "b" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...still its own (the others' switch does not move it back)" '{"s1":"b"}' "$(broker list --json | jq -c .own)"
assert_has "...and the broker says so" "session s1 moved from a" "$(cat "$W/own.log")"
out=$(broker use b nosuch 2>&1); rc=$?
assert_eq "a session that does not use the broker is refused" "1" "$rc"
assert_has "...saying so" "no session nosuch uses the broker" "$out"
out=$(broker use nosuch s1 2>&1); rc=$?
assert_eq "an account that has no login is refused" "1" "$rc"
broker forget s1 2>/dev/null
assert_eq "a session forgotten (aidc kill) loses its own account" '{}' "$(broker list --json | jq -c .own)"

echo "== a session's own account: its notices, and when it is forgotten"
fresh 42 '{"accounts":[{"name":"a"},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null; broker session s2 2>/dev/null
broker use b s1 2>/dev/null
jq '.accounts.b.renew_error = "invalid_grant" | .waiting = "b"' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
broker session s1 2>/dev/null
assert_eq "its own account's renewal failing: its notice says so (not the shared account's waiting switch)" \
    "b: renewal failing, see aidc claude account list" "$(cat "$BROKER_ACCESS/s1/.aidc-notice" 2>/dev/null)"
now=$(date +%s)
jq --argjson t "$now" 'del(.accounts.b.renew_error, .waiting)
    | .accounts.a += {usage: 100, usage_at_s: $t, usage_source: "limit", limit_kind: "weekly", limited_until_s: ($t + 3600)}
    | .accounts.b += {usage: 100, usage_at_s: $t, usage_source: "limit", limit_kind: "weekly", limited_until_s: ($t + 3600)}' \
    "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
broker session s1 2>/dev/null
assert_eq "its own account at its limit with no other usable: it stays, and its notice says so and how to move it" \
    "b is at its limit and no other account can be used: aidc claude account use <name> s1" "$(cat "$BROKER_ACCESS/s1/.aidc-notice" 2>/dev/null)"
jq 'del(.accounts.a.usage, .accounts.a.limited_until_s, .accounts.b.usage, .accounts.b.limited_until_s)' \
    "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
broker remove b >/dev/null 2>&1
assert_eq "its own account removed: it goes back to the active account" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...and has no own account" '{}' "$(broker list --json | jq -c .own)"
broker login b >/dev/null 2>&1
broker use b s2 2>/dev/null
rm -rf -- "${BROKER_ACCESS:?}/s2"
broker pass 2>/dev/null
assert_eq "a session whose folder is gone loses its own account" '{}' "$(broker list --json | jq -c .own)"
chmod 0555 "$BROKER_ACCESS"
broker forget s1 >/dev/null 2>&1; rc=$?
chmod 0755 "$BROKER_ACCESS"
assert_eq "forget says so when only the emptied folder cannot be removed (aidc kill then removes it as root)" "3 " "$rc $(ls -A "$BROKER_ACCESS/s1")"
mkdir -p "$BROKER_ACCESS/s1/held"; : > "$BROKER_ACCESS/s1/held/f"; chmod 0555 "$BROKER_ACCESS/s1/held"
broker forget s1 >/dev/null 2>&1; rc=$?
chmod 0755 "$BROKER_ACCESS/s1/held"
assert_eq "...and otherwise when something in it is left" "1" "$rc"

echo "== a usage reading with no reset time does not count for ever"
fresh 41 '{"accounts":[{"name":"a","switch_at":90},{"name":"b","switch_at":90}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null
now=$(date +%s)
jq --argjson t $((now - 345600)) '.accounts.a = ((.accounts.a // {}) + {usage: 100, usage_at_s: $t, usage_source: "limit", limit_kind: "weekly", limited_until_s: ($t + 3600)})' \
    "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
broker pass 2>/dev/null
assert_eq "100% four days ago with no reset time: the account is usable (its week has surely moved)" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...and list does not call it spent" "false" "$(broker list --json | jq -r '.accounts[] | select(.name == "a") | .spent')"
jq --argjson t $((now - 600)) '.accounts.a.usage_at_s = $t' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
broker pass 2>/dev/null
assert_eq "100% ten minutes ago with no reset time: still counted (as a limit with none is, an hour)" "b" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"

echo "== the session's Claude is told which account it is logged in as"
# Claude Code keeps the login's account in .claude.json (oauthAccount) and never rewrites it:
# after a switch /status went on showing the old account's email (seen live 2026-12-14).
fresh 27 '{"accounts":[{"name":"a"},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
printf '{"oauthAccount":{"accountUuid":"uuid-a","emailAddress":"a@example.com"},"numStartups":3}\n' > "$BROKER_HOME/accounts/a/.claude.json"
printf '{"oauthAccount":{"accountUuid":"uuid-b","emailAddress":"b@example.com"}}\n' > "$BROKER_HOME/accounts/b/.claude.json"
broker session s1 2>/dev/null
assert_eq "a session whose Claude has not started (no .claude.json) is given none" "no" "$([ -e "$BROKER_ACCESS/s1/.claude.json" ] && echo yes || echo no)"
printf '{"oauthAccount":{"accountUuid":"uuid-old","emailAddress":"old@example.com"},"projects":{"/w":{"x":1}},"tipsHistory":{"t":2}}\n' > "$BROKER_ACCESS/s1/.claude.json"
chmod 0600 "$BROKER_ACCESS/s1/.claude.json"
broker pass 2>/dev/null
assert_eq "its .claude.json names the account the broker gave it" '["uuid-a","a@example.com"]' \
    "$(jq -c '[.oauthAccount.accountUuid, .oauthAccount.emailAddress]' "$BROKER_ACCESS/s1/.claude.json")"
assert_eq "...every other key kept, and none of the account's own" '[{"/w":{"x":1}},{"t":2},null]' \
    "$(jq -c '[.projects, .tipsHistory, .numStartups]' "$BROKER_ACCESS/s1/.claude.json")"
assert_eq "...the session's own (0600)" "600" "$(stat -c %a "$BROKER_ACCESS/s1/.claude.json")"
printf '{"oauthAccount":{"accountUuid":"uuid-old"},"projects":{"/w":{"x":1}}}\n' > "$BROKER_ACCESS/s1/.claude.json"
out=$(broker pass 2>&1)
assert_has "each write is logged (one every pass would be Claude writing its old account back)" "named a in s1's .claude.json" "$out"
out=$(broker pass 2>&1)
assert_not_has "...and a pass that changes nothing logs none" "named a in s1" "$out"
jq -c '.oauthAccount.displayName = "refreshed by Claude"' "$BROKER_ACCESS/s1/.claude.json" > "$W/c" && cp "$W/c" "$BROKER_ACCESS/s1/.claude.json"
before=$(stat -c %i "$BROKER_ACCESS/s1/.claude.json")
broker pass 2>/dev/null
assert_eq "a file that names the account already is left alone (what Claude added to it stays)" "refreshed by Claude|$before" \
    "$(jq -r '.oauthAccount.displayName' "$BROKER_ACCESS/s1/.claude.json")|$(stat -c %i "$BROKER_ACCESS/s1/.claude.json")"
broker use b >/dev/null 2>&1
assert_eq "a switch names the new account at once" "b@example.com" "$(jq -r '.oauthAccount.emailAddress' "$BROKER_ACCESS/s1/.claude.json")"
printf 'not json' > "$BROKER_ACCESS/s1/.claude.json"
broker use a >/dev/null 2>&1
assert_eq "a .claude.json that is not JSON is never replaced" "not json" "$(cat "$BROKER_ACCESS/s1/.claude.json")"
assert_eq "...and the switch still reaches the session" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
rm -f "$BROKER_HOME/accounts/a/.claude.json"
printf '{"oauthAccount":{"accountUuid":"uuid-b"}}\n' > "$BROKER_ACCESS/s1/.claude.json"
broker pass 2>/dev/null
assert_eq "an account whose login left no .claude.json changes nothing" "uuid-b" "$(jq -r '.oauthAccount.accountUuid' "$BROKER_ACCESS/s1/.claude.json")"
# A prompt-injected session owns this file's name: a link to an account's credentials must never
# be read and written back into the session's folder (the refresh token would reach it).
rm -f "$BROKER_ACCESS/s1/.claude.json"
ln -s "$BROKER_HOME/accounts/a/.credentials.json" "$BROKER_ACCESS/s1/.claude.json"
broker use b >/dev/null 2>&1; broker pass 2>/dev/null
assert_eq "(the session is on b, whose identity the broker holds)" "b|yes" "$(cat "$BROKER_ACCESS/s1/.aidc-account")|$([ -f "$BROKER_HOME/accounts/b/.claude.json" ] && echo yes || echo no)"
assert_eq "a .claude.json that is a link is not followed: it stays the link" "yes" "$([ -L "$BROKER_ACCESS/s1/.claude.json" ] && echo yes || echo no)"
assert_eq "...and no refresh token is anywhere in the session's folder" "" \
    "$(find "$BROKER_ACCESS/s1" -type f -exec grep -l 'rt-' {} + 2>/dev/null)"
rm -f "$BROKER_ACCESS/s1/.claude.json"; mkfifo "$BROKER_ACCESS/s1/.claude.json"
out=$(timeout 20 bash "$AIDC_ROOT/broker/claude-broker.sh" pass 2>&1; echo "rc=$?")
assert_not_has "a .claude.json that is a pipe does not hold the pass up" "rc=124" "$out"
rm -f "$BROKER_ACCESS/s1/.claude.json"
broker session git 2>/dev/null
printf '{"oauthAccount":{"accountUuid":"uuid-old"}}\n' > "$BROKER_ACCESS/git/.claude.json"
broker use b >/dev/null 2>&1
assert_eq "the git agent's .claude.json stays its own file (its Claude runs as another user)" "uuid-old" \
    "$(jq -r '.oauthAccount.accountUuid' "$BROKER_ACCESS/git/.claude.json")"

echo "== a session's folder is the session's: no name in it is trusted between two steps (#106)"
# A prompt-injected session can turn any name in its folder into a link or a pipe at any moment.
# If the broker made its temp file there, the name could become a link to an account's
# credentials before the write, which would then overwrite that login.
fresh 28 '{"accounts":[{"name":"a","switch_at":90},{"name":"b","switch_at":90}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
cat > "$SCRATCH/bin/mktemp" <<'STUB_MKTEMP_r7'
#!/bin/sh
printf '%s\n' "$*" >> "$MKTEMP_LOG"
PATH="$REAL_PATH" exec mktemp "$@"
STUB_MKTEMP_r7
chmod +x "$SCRATCH/bin/mktemp"
export MKTEMP_LOG="$W/mktemp.log" REAL_PATH="$PATH"
: > "$MKTEMP_LOG"
PATH="$SCRATCH/bin:$PATH" broker session s1 2>/dev/null
PATH="$SCRATCH/bin:$PATH" broker pass 2>/dev/null
rm -f "$SCRATCH/bin/mktemp"
assert_eq "(the session got its account)" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_has "(the broker's temp files were seen)" ".aidc-account." "$(cat "$MKTEMP_LOG")"
assert_eq "no temp file is ever made inside a session's folder" "" "$(grep -F "$BROKER_ACCESS/s1/" "$MKTEMP_LOG")"
assert_eq "none is left behind where they are made" "" "$(find "$BROKER_ACCESS/.broker-staging" -type f 2>/dev/null)"
assert_eq "the folder they are made in is no session" "" "$(broker list --json 2>/dev/null | grep -F broker-staging)"
touch -d '20 minutes ago' "$BROKER_ACCESS/.broker-staging/.credentials.json.dead"
broker pass 2>/dev/null
assert_eq "a temp file a killed pass left is removed by a later one" "no" \
    "$([ -e "$BROKER_ACCESS/.broker-staging/.credentials.json.dead" ] && echo yes || echo no)"
# What the session wrote is read by one open that refuses a link: a report or a limit event
# that is a link to a file elsewhere is not the session's, and is not acted on.
jq -n -c --argjson t "$(date +%s)" '{account: "a", seven_day: 100, resets_at: null, at_s: $t, judged: "call_time"}' > "$W/elsewhere-usage.json"
ln -s "$W/elsewhere-usage.json" "$BROKER_ACCESS/s1/.aidc-usage.json"
broker pass 2>/dev/null
assert_eq "a usage report that is a link is not read" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
rm -f "$BROKER_ACCESS/s1/.aidc-usage.json"
sleep 1
printf '{"account":"a","at_s":%s,"kind":"weekly"}\n' "$(date +%s)" > "$W/elsewhere-limit.json"
ln -s "$W/elsewhere-limit.json" "$BROKER_ACCESS/s1/.aidc-limit.json"
broker pass 2>/dev/null
assert_eq "a limit event that is a link is not read" "a" "$(cat "$BROKER_ACCESS/s1/.aidc-account")"
rm -f "$BROKER_ACCESS/s1/.aidc-limit.json"
# A name the broker writes, made a link to an account's login: the rename replaces the link.
rm -f "$BROKER_ACCESS/s1/.aidc-account"
ln -s "$BROKER_HOME/accounts/b/.credentials.json" "$BROKER_ACCESS/s1/.aidc-account"
broker pass 2>/dev/null
assert_eq "a written name that is a link is replaced, not written through" "file|a" \
    "$([ -L "$BROKER_ACCESS/s1/.aidc-account" ] && echo link || echo file)|$(cat "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "...and the account's login it pointed at is untouched" "rt-b" \
    "$(jq -r '.claudeAiOauth.refreshToken' "$BROKER_HOME/accounts/b/.credentials.json")"
# Pipes with no writer, at every name the broker reads there: an open that waited would hold
# the pass (and so every session's credentials) up for ever.
for f in .aidc-usage.json .aidc-limit.json .aidc-account .credentials.json .aidc-notice; do
    rm -f "$BROKER_ACCESS/s1/$f"; mkfifo "$BROKER_ACCESS/s1/$f"
done
out=$(timeout 30 bash "$AIDC_ROOT/broker/claude-broker.sh" pass 2>&1; echo "rc=$?")
assert_not_has "pipes at the names the broker reads do not hold the pass up" "rc=124" "$out"
assert_eq "...and the names it writes are files again, with the session's account" "file|file|a" \
    "$([ -f "$BROKER_ACCESS/s1/.credentials.json" ] && [ ! -p "$BROKER_ACCESS/s1/.credentials.json" ] && echo file)|$([ -p "$BROKER_ACCESS/s1/.aidc-account" ] && echo pipe || echo file)|$(timeout 5 cat "$BROKER_ACCESS/s1/.aidc-account")"
rm -f "$BROKER_ACCESS/s1/.aidc-usage.json" "$BROKER_ACCESS/s1/.aidc-limit.json" "$BROKER_ACCESS/s1/.aidc-notice"
# A file of any size: what the broker reads it holds in memory, so the read stops at a bound
# (4 MiB), and a file cut short there is not acted on.
printf '{"oauthAccount":{"accountUuid":"uuid-b"}}\n' > "$BROKER_HOME/accounts/b/.claude.json"
printf '{"oauthAccount":{"accountUuid":"uuid-other"}}\n' > "$BROKER_ACCESS/s1/.claude.json"
broker use b >/dev/null 2>&1
assert_eq "(a .claude.json of ordinary size is given the session's account)" "uuid-b" \
    "$(jq -r '.oauthAccount.accountUuid' "$BROKER_ACCESS/s1/.claude.json")"
{ printf '{"oauthAccount":{"accountUuid":"uuid-other"},"pad":"'; head -c 5000000 /dev/zero | tr '\0' x; printf '"}\n'; } > "$BROKER_ACCESS/s1/.claude.json"
rm -f "$BROKER_ACCESS/s1/.aidc-account"; truncate -s 8G "$BROKER_ACCESS/s1/.aidc-account"
out=$(timeout 15 bash "$AIDC_ROOT/broker/claude-broker.sh" pass 2>&1; echo "rc=$?")
assert_not_has "a file of 8 GB at a name the broker reads does not hold the pass up" "rc=124" "$out"
assert_eq "...and the session's account is written over it" "b" "$(head -c 100 "$BROKER_ACCESS/s1/.aidc-account")"
assert_eq "a .claude.json past the bound is read no further, and is left as it is" "uuid-other" \
    "$(jq -r '.oauthAccount.accountUuid' "$BROKER_ACCESS/s1/.claude.json")"
rm -f "$BROKER_ACCESS/s1/.claude.json"

echo "=== a hard limit: no session takes the account past it (K8S-30) ==="
NEXTWEEK=$(( $(date +%s) + 86400 ))
on() { cat "$BROKER_ACCESS/$1/.aidc-account"; }
pause_of() { jq -c '[(.why | split(";")[0] | sub(" until .*"; "")), .until_s]' "$BROKER_ACCESS/$1/.aidc-paused" 2>/dev/null || echo none; }
fresh 30 '{"accounts":[{"name":"a","switch_at":90,"stop_at":60},{"name":"b","switch_at":50,"stop_at":80}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1
broker session s1 2>/dev/null; broker session s2 2>/dev/null
usage s1 a 59 "$NEXTWEEK"; broker pass 2>/dev/null
assert_eq "under it, nothing changes" "a none" "$(on s1) $(pause_of s1)"
usage s1 a 60 "$NEXTWEEK"; broker pass 2>/dev/null
assert_eq "at it, the sessions move on, though its threshold is higher" "b none" "$(on s1) $(pause_of s1)"
usage s1 b 55 "$NEXTWEEK"; broker pass 2>/dev/null
assert_eq "past b's threshold with a at its hard limit: b still has room, so they stay, not paused" "b none" "$(on s1) $(pause_of s1)"
out=$(broker use a 2>&1; echo "exit=$?")
assert_has "an account at its hard limit cannot be chosen" "a is at its hard limit (60%): nothing was changed" "$out"
assert_has "..." "exit=1" "$out"
out=$(broker use a s2 2>&1; echo "exit=$?")
assert_has "...nor for one session" "exit=1" "$out"
assert_eq "..." "b" "$(on s2)"
usage s1 b 80 "$NEXTWEEK"; out=$(broker pass 2>&1)
assert_eq "every account at its hard limit: every session pauses, until the week resets" \
    "b [\"paused: b is at its hard limit (80%)\",$NEXTWEEK] [\"paused: b is at its hard limit (80%)\",$NEXTWEEK]" "$(on s1) $(pause_of s1) $(pause_of s2)"
assert_has "...the log says so" "sessions pause on b" "$out"
assert_has "...the status line's notice says it goes on by itself" "it goes on by itself then, or when another account has room" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
assert_has "...and so does the list" "SESSIONS ARE PAUSED" "$(broker list)"
assert_has "...with the limit of each" "switch at 90%  stop at 60%" "$(broker list)"
assert_eq "...and its JSON" '[true,60,"hard_limit"]' "$(broker list --json | jq -c '[.paused, .accounts[0].stop_at, .accounts[0].spent_reason]')"
broker session s3 2>/dev/null
assert_has "a session made meanwhile starts paused" "at its hard limit" "$(pause_of s3)"
jq '.accounts.a.resets_at = 1' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
broker pass 2>/dev/null
assert_eq "another account's week resets: they go on with it" "a none none" "$(on s1) $(pause_of s1) $(pause_of s2)"
usage s1 a 70 "$NEXTWEEK"; broker pass 2>/dev/null
assert_has "(paused again)" "at its hard limit" "$(pause_of s1)"
printf '{"accounts":[{"name":"a","stop_at":85},{"name":"b","stop_at":80}]}' > "$BROKER_CONFIG"; broker pass 2>/dev/null
assert_eq "raising the limit lets them go on" "none" "$(pause_of s1)"

echo "=== a hard limit: an account past its threshold is used when no other has room ==="
fresh 31 '{"accounts":[{"name":"a","stop_at":60},{"name":"b","switch_at":50}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1; broker session s1 2>/dev/null
usage s1 a 10 "$NEXTWEEK"; broker pass 2>/dev/null
jq --argjson r "$NEXTWEEK" --argjson t "$(date +%s)" '.accounts.b = {usage: 70, usage_at_s: $t, resets_at: $r}' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"
usage s1 a 60 "$NEXTWEEK"; broker pass 2>/dev/null
assert_eq "a at its hard limit, b past its threshold with none: they go on with b" "b none" "$(on s1) $(pause_of s1)"
usage s1 b 100 "$NEXTWEEK"; broker pass 2>/dev/null
assert_eq "an account with no hard limit never pauses them (Claude's own limit says so)" "b none" "$(on s1) $(pause_of s1)"

echo "=== a hard limit: wait mode, one session's own account, and a reading with no reset time ==="
fresh 32 '{"switch":"wait","accounts":[{"name":"a","stop_at":60},{"name":"b"}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1; broker session s1 2>/dev/null
usage s1 a 60 "$NEXTWEEK"; broker pass 2>/dev/null
assert_has "wait mode: they pause where they are" "a is at its hard limit" "$(on s1) $(pause_of s1)"
assert_has "...and say how to go on now" "to go on now: aidc claude account use b" "$(cat "$BROKER_ACCESS/s1/.aidc-notice")"
broker use b 2>/dev/null
assert_eq "...which they then do" "b none" "$(on s1) $(pause_of s1)"
fresh 33 '{"accounts":[{"name":"a"},{"name":"b","stop_at":60}]}'
broker login a >/dev/null 2>&1; broker login b >/dev/null 2>&1; broker session s1 2>/dev/null; broker session s2 2>/dev/null
broker use b s2 2>/dev/null
usage s2 b 60; broker pass 2>/dev/null
assert_eq "a session on an account of its own moves on at that account's hard limit" "a a" "$(on s1) $(on s2)"
broker pass 2>/dev/null
fresh 34 '{"accounts":[{"name":"b","stop_at":60}]}'
broker login b >/dev/null 2>&1; broker session s1 2>/dev/null; broker use b s1 2>/dev/null
usage s1 b 60; broker pass 2>/dev/null
assert_has "...and pauses there with no other to move to" "at its hard limit" "$(pause_of s1)"
jq '.accounts.b.usage_at_s -= 3601' "$BROKER_HOME/state.json" > "$W/s" && mv "$W/s" "$BROKER_HOME/state.json"; rm "$BROKER_ACCESS/s1/.aidc-usage.json"
broker pass 2>/dev/null
assert_eq "a reading with no reset time holds for an hour" "none" "$(pause_of s1)"
broker remove b >/dev/null 2>&1

echo "=== where the folder above the sessions' is not the broker's (a cluster's claim), its staging folder is made for it ==="
# A cluster's claim has root's top folder: the broker cannot make its staging folder there, so
# its start makes one for it. Without one the broker must say what is wrong, since no session
# gets a login until it is put right; with one it writes as anywhere else. Root can write
# anywhere, so this is only told apart as another user.
if [ "$(id -u)" -ne 0 ]; then
    fresh 29 '{"accounts":[{"name":"a","switch_at":90}]}'
    broker login a >/dev/null 2>&1
    mkdir "$BROKER_ACCESS/s1"
    chmod 0555 "$BROKER_ACCESS"
    out=$(broker pass 2>&1)
    assert_has "with no staging folder and no way to make one, the broker names it" \
        "cannot make $BROKER_ACCESS/.broker-staging" "$out"
    assert_eq "...and writes nothing into the session's folder" "" "$(ls -A "$BROKER_ACCESS/s1")"
    chmod 0755 "$BROKER_ACCESS"; mkdir -m 0700 "$BROKER_ACCESS/.broker-staging"; chmod 0555 "$BROKER_ACCESS"
    broker pass >/dev/null 2>&1
    assert_eq "with the staging folder made for it, the session gets its login" "a" \
        "$(cat "$BROKER_ACCESS/s1/.aidc-account" 2>/dev/null)"
    assert_eq "...without the refresh token" "false" \
        "$(jq -r '.claudeAiOauth | has("refreshToken")' "$BROKER_ACCESS/s1/.credentials.json" 2>/dev/null)"
    chmod 0755 "$BROKER_ACCESS"
else
    echo "  SKIP (running as root): a folder root cannot write to cannot be made"
fi

echo
echo "claude-broker: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
