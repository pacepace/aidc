#!/usr/bin/env bash
# aidc upgrade --all [--yes]: everything of aidc's that runs an older version than the one
# installed here onto it, everywhere it runs (or where --on says), each place asked and told by
# +versions (lib/parts-answer.sh); on another machine, onto the version installed there. aidc's own
# parts first, then the sessions, each by its own upgrade. It lists them and what stops, and asks once. A
# tainted session, or one whose taint cannot be read, is left (SEC-06). One that fails does not
# stop the others; the exit is then 1. aidc itself is never updated here (aidc update).

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/connections.sh
. "$AIDC_SCRIPTS/lib/connections.sh"

usage() {
    cat <<'USAGE'
aidc upgrade --all [--yes]

Moves everything of aidc's that runs an older version onto the one installed here: your git
container, MCP server, Claude account broker, the cluster's Syncthing, and every session, on every
connection (--on <connection> for one). It lists them first and asks. A tainted session is left. On
another machine they move onto the version installed there: aidc update --on <name> first. For a new version build its images first (aidc
rebuild). aidc status shows what is behind.
USAGE
}
YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --all) shift ;;
        --yes) YES=1; shift ;;
        *) die "aidc upgrade --all takes no names (got: $1)" ;;
    esac
done

TODO="" LEFT="" FAILED=0
leave() { LEFT="${LEFT}  $1
"; }
rows=$(aidc_ask_places --quiet 30 +versions list) || true
# Whether each session that is behind is tainted, when one is.
taints=""
! printf '%s\n' "$rows" | grep -E 'run\|session\|[^|]*\|[^|]*\|behind(\||$)' >/dev/null || taints=$(aidc_ask_places --quiet 60 +versions taint) || true
while IFS=$'\t' read -r place row why; do
    w=$(aidc_place_label "$place")
    case "$row" in
        "!") leave "${w}: ${why}"; FAILED=1; continue ;;
        "run|"*) IFS='|' read -r _ kind name v st _ <<<"$row" ;;
        *) continue ;;
    esac
    case "$st" in
        current) continue ;;
        behind) ;;
        *) leave "${name} (${w}): ${st}"; FAILED=1; continue ;;
    esac
    if [ "$kind" = session ]; then
        t=$(printf '%s\n' "$taints" | awk -F'[\t|]' -v p="$place" -v n="$name" '$1 == p && $2 == n { print $3; exit }')
        case "$t" in
            no) ;;
            yes) leave "${name} (${w}): tainted, it gets nothing new (aidc status ${name})"; continue ;;
            *) leave "${name} (${w}): cannot tell whether it is tainted (${t:-no answer})"; FAILED=1; continue ;;
        esac
    fi
    TODO="${TODO}${kind}|${place}|${name}|${v}
"
done <<<"$rows"

left() { [ -z "$LEFT" ] || printf 'Left as they are:\n%s' "$LEFT" >&2; }
if [ -z "$TODO" ]; then
    left
    [ "$FAILED" = 0 ] || exit 1
    info "everything${LEFT:+ else} that runs is on aidc ${AIDC_VERSION_TAG}"
    exit 0
fi
TODO=$(printf '%s' "$TODO" | sort)   # "part" sorts before "session"
# Missing images are said now, before anything restarts.
for place in $(printf '%s\n' "$TODO" | cut -d'|' -f2 | sort -u); do
    these=()
    while IFS='|' read -r kind b name _; do [ "$b" != "$place" ] || these+=("${kind}:${name}"); done <<<"$TODO"
    aidc_on "$place" +versions ready "${these[@]}" </dev/null || die "nothing was changed"
done

printf 'Onto aidc %s:\n' "$AIDC_VERSION_TAG" >&2
while IFS='|' read -r kind b name v; do
    there=$(printf '%s\n' "$rows" | awk -F'[\t|]' -v p="$b" '$1 == p && $2 == "aidc" { print $3; exit }')
    [ "$there" = "$AIDC_VERSION_TAG" ] || v="${v} (onto ${there}, the aidc there)"
    printf '  %-20s %-13s %s\n' "$name" "$(aidc_place_label "$b")" "$v" >&2
done <<<"$TODO"
left
printf 'Each restarts. A session keeps its conversation, but a Claude turn, tests and anything else running in it stop.\n' >&2
if [ "$YES" != 1 ]; then
    printf 'Proceed? [y/N] ' >&2
    read -r answer || answer=""
    case "$answer" in y|Y) ;; *) info "aborted"; exit 0 ;; esac
fi
BAD=""
while IFS='|' read -r kind b name _; do
    w=$(aidc_place_label "$b")
    info "=== ${name} (${w})"
    aidc_on "$b" +versions roll "$kind" "$name" </dev/null || BAD="${BAD} ${name} (${w}),"
done <<<"$TODO"
[ -z "$BAD" ] || die "not upgraded:${BAD%,} (see above); the others are on aidc ${AIDC_VERSION_TAG}"
info "done: what was behind is on aidc ${AIDC_VERSION_TAG}"
[ "$FAILED" = 0 ] || exit 1
