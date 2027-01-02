#!/usr/bin/env bash
# Attaching to a session's tmux without throwing anyone out (CLI-31), the one rule both backends
# and the git agent use. Source this file; it does not run.
#
#   aidc_attach_args "$@"        reads the switches: sets ATTACH_MODE (ask, share, watch, take)
#                                and ATTACH_NAME (the one other argument, or "")
#   "${AIDC_ATTACH_CMD[@]}" "$ATTACH_MODE" "<the command a person would run again>" [<tmux> <args>]
#                                what to run in the container, on a terminal, as the session's user
#                                (or with no container: then which tmux it is, and its socket)
#
# The question and the attach are one program in the container, so the answer is about the
# terminals there now and no second trip to a cluster is made.
# shellcheck source=common.sh
declare -F die >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# shellcheck disable=SC2034  # shown by the callers' --help
ATTACH_USAGE='  --share      join the people already there: everyone sees and types in the same window
  --watch      join without typing: your keys go nowhere and your window size changes nothing
  --take-over  disconnect the others, then attach
Without one: attaches when nobody else is connected, and otherwise says who is there and stops.'

# shellcheck disable=SC2034  # ATTACH_MODE and ATTACH_NAME are the caller's
aidc_attach_args() {
    ATTACH_MODE="" ATTACH_NAME=""
    local a mode
    for a in "$@"; do
        mode=""
        case "$a" in
            --share) mode=share ;;
            --watch) mode=watch ;;
            --take-over) mode=take ;;
            -*) die "unknown option: $a (--share, --watch or --take-over)" ;;
            *) [ -z "$ATTACH_NAME" ] || die "aidc attach takes one session (got: ${ATTACH_NAME} $a)"
               ATTACH_NAME="$a" ;;
        esac
        [ -n "$mode" ] || continue
        [ -z "$ATTACH_MODE" ] || [ "$ATTACH_MODE" = "$mode" ] \
            || die "give one of --share, --watch and --take-over"
        ATTACH_MODE="$mode"
    done
    ATTACH_MODE="${ATTACH_MODE:-ask}"
}

# A terminal that only watches is in nobody's way: it does not count, and only --take-over ends
# it. A session that has no tmux yet falls through to tmux's own error.
# shellcheck disable=SC2016  # expanded in the container
_AIDC_ATTACH_SH='
mode=$1 again=$2; shift 2
[ $# -gt 0 ] || set -- tmux
case "$mode" in
    share) exec "$@" attach -t main ;;
    watch) exec "$@" attach -r -f read-only,ignore-size -t main ;;
    take) exec "$@" attach -d -t main ;;
esac
n=0 last=0
for c in $("$@" list-clients -t main -F "#{client_readonly}:#{client_activity}" 2>/dev/null); do
    [ "${c%%:*}" = 0 ] || continue
    n=$((n + 1))
    [ "${c#*:}" -le "$last" ] || last=${c#*:}
done
[ "$n" -gt 0 ] || exec "$@" attach -t main
ago=$(($(date +%s) - last))
if [ "$ago" -lt 60 ]; then ago="less than a minute"
elif [ "$ago" -lt 7200 ]; then ago="$((ago / 60)) min"
else ago="$((ago / 3600)) hours"; fi
if [ "$n" = 1 ]; then who="another terminal is"; else who="$n other terminals are"; fi
printf "[aidc] %s connected (last used %s ago), so nothing was changed. To get in:\n" "$who" "$ago" >&2
printf "  %s --share      join: you both see it and can type\n" "$again" >&2
printf "  %s --watch      only look\n" "$again" >&2
printf "  %s --take-over  disconnect them\n" "$again" >&2
exit 3
'
# shellcheck disable=SC2034  # run by the callers
AIDC_ATTACH_CMD=(sh -c "$_AIDC_ATTACH_SH" aidc-attach)
