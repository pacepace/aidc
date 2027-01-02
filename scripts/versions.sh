#!/usr/bin/env bash
# The versions part of `aidc status`: aidc's own parts and the sessions, each with the version it
# runs, and what moves the ones that are behind, on the connection asked about or on every one. Reads
# only. Never fails status: what could not be asked is a line saying so.

set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/connections.sh
. "$AIDC_SCRIPTS/lib/connections.sh"

behind=0 note=""
line() { printf '  %-20s %-13s %-20s %s\n' "$1" "$(aidc_place_label "$2")" "$3" "$4" | sed 's/ *$//'; }
printf '\nVersions (aidc here: %s)\n' "$AIDC_VERSION_TAG"
rows=$(aidc_ask_places --quiet 30 +versions list) || true
while IFS=$'\t' read -r place row why; do
    case "$row" in
        "") ;;
        "!") line "?" "$place" "unknown (${why})" "" ;;
        "aidc|$AIDC_VERSION_TAG"|"aidc|$AIDC_VERSION_TAG|"*) ;;
        # Another machine has an aidc of its own.
        "aidc|"*) v="${row#*|}"; line aidc "$place" "${v%%|*}" "not the version here: aidc update --on ${place}" ;;
        "note|"*) note="${note}${row#*|}"$'\n' ;;
        "run|"*)
            IFS='|' read -r _ _ name v st _ <<<"$row"
            case "$st" in current) st="" ;; behind) behind=$((behind + 1)) ;; esac
            line "$name" "$place" "$v" "$st" ;;
    esac
done <<<"$rows"
printf '%s' "$note" | sort -u
[ "$behind" = 0 ] || printf '%s behind: aidc upgrade <name>, or aidc upgrade --all\n' "$behind"
exit 0
