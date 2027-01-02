#!/usr/bin/env bash
# list-all.sh [status]: every session on every connection in one table, each row saying where it is.
# One that is away or slow is named and the others are shown; the exit code is then 1. With status,
# a count too, and the versions (versions.sh).

set -uo pipefail
trap '' PIPE
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/connections.sh
. "$AIDC_SCRIPTS/lib/connections.sh"

rc=0 away="" shown=""
places="${AIDC_CONNECTION:-}"
[ -n "$places" ] || places=$(aidc_places) || exit 1
rows=$(aidc_ask_places 30 +sessions) || rc=1
while IFS=$'\t' read -r place row; do
    case "$row" in "") ;; "!"*) away="${away:+${away}, }${place}" ;; *) shown=1 ;; esac
done <<<"$rows"
if [ -n "$shown" ]; then
    table() { printf '%-20s %-15s %-10s %-25s %-9s %s\n' "$@"; }
    table SESSION STATUS PROFILE STARTED TAINTED WHERE
    while IFS=$'\t' read -r place row; do
        case "$row" in ""|"!"*) continue ;; esac
        IFS='|' read -r name status profile started tainted bare _ <<<"$row"
        table "$name" "$status" "$profile" "$started" "$tainted" "$(aidc_place_label "$place")${bare:+ (${bare})}"
    done <<<"$rows"
elif [ -z "$away" ]; then
    printf 'No aidc sessions, on any of: %s\n' "$(printf '%s\n' "$places" | awk '{ printf "%s%s", s, $0; s = ", " }')"
else
    printf 'No aidc sessions where there was an answer.\n'
fi
[ -z "$away" ] || printf 'Not in this, because they did not answer: %s\n' "$away"
[ "${1:-}" = status ] || exit "$rc"

# The git agent (the reserved name git) is shown and not counted.
count="" total=0
while IFS= read -r place; do
    n=$(printf '%s\n' "$rows" | awk -F'\t' -v p="$place" '$1 == p && $2 != "!" && $2 !~ /^git\|/ { n++ } END { print n + 0 }')
    case ", ${away}," in *", ${place},"*) continue ;; esac
    total=$((total + n)) count="${count:+${count}, }${n} $(aidc_place_in "$place")"
done <<<"$places"
[ -n "$away" ] || printf '\nTotal sessions: %s (%s)\n' "$total" "$count"
bash "$AIDC_SCRIPTS/versions.sh"
exit "$rc"
