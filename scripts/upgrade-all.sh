#!/usr/bin/env bash
# aidc upgrade --all [--yes]: everything of aidc's that runs an older version than the one
# installed here onto it, on both backends (or the one --backend names): aidc's own parts first,
# then the sessions, each by its own upgrade. It lists them and what stops, and asks once. A
# tainted session, or one whose taint cannot be read, is left (SEC-06). One that fails does not
# stop the others; the exit is then 1. aidc itself is never updated here (aidc update).

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/parts.sh
. "$AIDC_SCRIPTS/lib/parts.sh"

usage() {
    cat <<'USAGE'
aidc upgrade --all [--yes]

Moves everything of aidc's that runs an older version onto the one installed here: your git
container, MCP server, Claude account broker, the cluster's Syncthing, and every session, on this
machine and in your cluster (--backend docker or --backend kubernetes for one). It lists them
first and asks. A tainted session is left. For a new version build its images first (aidc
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

# in_backend <backend> <function> [args]: one of its functions, in a process of its own.
in_backend() {
    local b="$1"
    shift
    (
        case "$b" in
            docker) . "$AIDC_SCRIPTS/docker/parts.sh" ;;
            kubernetes) . "$AIDC_SCRIPTS/k8s/parts.sh"; k8s_require || exit 1 ;;
        esac
        "$@"
    ) </dev/null
}

TODO="" LEFT="" FAILED=0
while IFS= read -r b; do
    [ -n "$b" ] || continue
    w=$(parts_where "$b")
    if ! rows=$(parts_of "$b"); then
        LEFT="${LEFT}  ${w}: ${rows}
"
        FAILED=1
        continue
    fi
    while IFS='|' read -r kind name v st; do
        [ -n "$name" ] || continue
        case "$st" in
            current) continue ;;
            behind) ;;
            *) LEFT="${LEFT}  ${name} (${w}): ${st}
"; FAILED=1; continue ;;
        esac
        if [ "$kind" = session ]; then
            t=$(in_backend "$b" part_taint "$name") || t="unknown"
            case "$t" in
                no) ;;
                yes) LEFT="${LEFT}  ${name} (${w}): tainted, it gets nothing new (aidc status ${name})
"; continue ;;
                *) LEFT="${LEFT}  ${name} (${w}): cannot tell whether it is tainted (${t})
"; FAILED=1; continue ;;
            esac
        fi
        TODO="${TODO}${kind}|${b}|${name}|${v}
"
    done <<<"$rows"
done <<<"$(parts_backends)"

left() { [ -z "$LEFT" ] || printf 'Left as they are:\n%s' "$LEFT" >&2; }
if [ -z "$TODO" ]; then
    left
    [ "$FAILED" = 0 ] || exit 1
    info "everything${LEFT:+ else} that runs is on aidc ${AIDC_VERSION_TAG}"
    exit 0
fi
TODO=$(printf '%s' "$TODO" | sort)   # "part" sorts before "session"
# Missing images are said now, before anything restarts.
for on in docker kubernetes; do
    these=()
    while IFS='|' read -r kind b name _; do [ "$b" != "$on" ] || these+=("${kind}:${name}"); done <<<"$TODO"
    if [ "$on" = kubernetes ] && [ "${#these[@]}" != 0 ]; then
        in_backend "$on" parts_settings_ready "${these[@]}" || die "nothing was changed"
    fi
    [ "${#these[@]}" = 0 ] || in_backend "$on" parts_images_ready "${these[@]}" \
        || die "nothing was changed: build the images first (aidc rebuild --backend ${on})"
done

printf 'Onto aidc %s:\n' "$AIDC_VERSION_TAG" >&2
while IFS='|' read -r kind b name v; do printf '  %-20s %-13s %s\n' "$name" "$(parts_where "$b")" "$v" >&2; done <<<"$TODO"
left
printf 'Each restarts. A session keeps its conversation, but a Claude turn, tests and anything else running in it stop.\n' >&2
if [ "$YES" != 1 ]; then
    printf 'Proceed? [y/N] ' >&2
    read -r answer || answer=""
    case "$answer" in y|Y) ;; *) info "aborted"; exit 0 ;; esac
fi
BAD=""
while IFS='|' read -r kind b name _; do
    w=$(parts_where "$b")
    info "=== ${name} (${w})"
    if [ "$kind" = part ]; then in_backend "$b" part_roll "$name" || BAD="${BAD} ${name} (${w}),"
    else in_backend "$b" session_roll "$name" || BAD="${BAD} ${name} (${w}),"; fi
done <<<"$TODO"
[ -z "$BAD" ] || die "not upgraded:${BAD%,} (see above); the others are on aidc ${AIDC_VERSION_TAG}"
info "done: what was behind is on aidc ${AIDC_VERSION_TAG}"
[ "$FAILED" = 0 ] || exit 1
