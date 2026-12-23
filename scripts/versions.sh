#!/usr/bin/env bash
# The versions part of `aidc status`: aidc's own parts and the sessions, each with the version it
# runs, and what moves the ones that are behind. Reads only. Never fails status: what could not be
# asked is a line saying so.

set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/parts.sh
. "$AIDC_SCRIPTS/lib/parts.sh"

behind=0 note=""
printf '\nVersions (aidc here: %s)\n' "$AIDC_VERSION_TAG"
for b in $(parts_backends); do
    w=$(parts_where "$b")
    if ! rows=$(parts_of "$b" 2>/dev/null); then
        printf '  %-20s %-13s %s\n' "?" "$w" "unknown (${rows:-it could not be asked})"
        continue
    fi
    while IFS='|' read -r _ name v st; do
        [ -n "$name" ] || continue
        case "$st" in current) st="" ;; behind) behind=$((behind + 1)); st="behind" ;; esac
        printf '  %-20s %-13s %-20s %s\n' "$name" "$w" "$v" "$st" | sed 's/ *$//'
    done <<<"$rows"
    [ -z "$rows" ] || note="${note}$(parts_note "$b" 2>/dev/null)"
done
[ -z "$note" ] || printf '%s\n' "$note"
[ "$behind" = 0 ] || printf '%s behind: aidc upgrade <name>, or aidc upgrade --all\n' "$behind"
exit 0
