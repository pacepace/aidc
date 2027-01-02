#!/usr/bin/env bash
# desc: List active aidc sessions.
#
# Usage: aidc list
#
# Columns: SESSION, STATUS, PROFILE, STARTED, TAINTED

set -euo pipefail

# Tolerate piped consumers (grep -q, head, less) that close stdin early.
# Without this, set -e + pipefail would surface a SIGPIPE-induced 141 as
# a spurious failure.
trap '' PIPE

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"
# shellcheck source=lib/claude-seen.sh
. "$AIDC_SCRIPTS/lib/claude-seen.sh"

require_docker

# We discover sessions by their dev container. Two possibilities:
#   - The labels were applied at create time (aidc.role=dev, aidc.session=X);
#     prefer this when present.
#   - Fall back to name pattern aidc-*-dev for older sessions.
#
# Ask `docker ps` for exactly the columns used. `{{json .}}` includes Size, and
# filling that in makes the daemon sum every container's writable layer on disk:
# about a minute per 70 GB dev container, which pushed `aidc list` past the MCP
# server's 60s timeout.
PS_FORMAT='{{.Names}}\t{{.Status}}'
PRIMARY=$(docker ps -a --filter 'label=aidc.role=dev' --format "$PS_FORMAT" 2>/dev/null || printf '')
if [ -z "$PRIMARY" ]; then
    PRIMARY=$(docker ps -a --filter 'name=^aidc-.*-dev$' --format "$PS_FORMAT" 2>/dev/null || printf '')
fi

# AIDC_LIST_ROWS=1 (docker/sessions.sh): only the rows, their fields kept apart by a "|", in the words
# of the one table list-all.sh prints (STATUS running or stopped); nothing when there are none.
ROWS_ONLY="${AIDC_LIST_ROWS:-}"
if [ -z "$PRIMARY" ]; then
    [ -n "$ROWS_ONLY" ] || printf 'No active aidc sessions.\n'
    exit 0
fi

# From here we're producing tabular output that callers commonly pipe
# through grep / head / awk. Relax -e and pipefail so a consumer closing
# stdin mid-stream doesn't bubble up as a spurious failure.
set +e
set +o pipefail

[ -n "$ROWS_ONLY" ] || printf '%-20s %-15s %-10s %-25s %s\n' "SESSION" "STATUS" "PROFILE" "STARTED" "TAINTED"

# Each line is "<name><TAB><status>". Read line-by-line (bash 3.2 has no mapfile).
while IFS="$(printf '\t')" read -r ct_name status; do
    [ -z "$ct_name" ] && continue
    # Strip aidc- prefix and -dev suffix to recover the session name.
    session=${ct_name#aidc-}
    session=${session%-dev}

    # Read labels and started-at from `docker inspect` rather than relying on
    # the ps format; some platforms don't surface labels in `ps`.
    profile=$(docker inspect "$ct_name" --format '{{ index .Config.Labels "aidc.profile"}}' 2>/dev/null || printf '')
    [ -z "$profile" ] && profile=$(docker inspect "$ct_name" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^AIDC_PROFILE=//p' | head -1)
    [ -z "$profile" ] && profile="?"

    started=$(docker inspect "$ct_name" --format '{{.State.StartedAt}}' 2>/dev/null || printf '?')

    # The taint flag, from the policy sidecar (aidc_session_taint); one that cannot be read is "?".
    tainted="no"
    if aidc_is_git_session "$session"; then
        # The git agent (aidc git start): trusted, no sandbox proxy and no policy sidecar.
        tainted="-"
    else
        case "$(aidc_session_taint "$session")" in
            yes) tainted="YES" ;; no) ;; *) tainted="?" ;;
        esac
    fi

    # Claude with no login answers nothing: that is what its session is, more than running.
    login=""
    case "$status" in Up*) login=$(aidc_claude_login docker exec -u vscode "$ct_name") ;; esac
    if [ -n "$ROWS_ONLY" ]; then
        case "$status" in Up*) status=running ;; Exited*|Created*|Dead*) status=stopped ;; Restarting*) status=restarting ;; Paused*) status=paused ;; esac
        status="${login:-$status}"
        printf '%s|%s|%s|%s|%s\n' "$session" "$status" "$profile" "$started" "$tainted"
    else
        printf '%-20s %-15s %-10s %-25s %s\n' "$session" "${login:-$status}" "$profile" "$started" "$tainted"
    fi
done <<EOF
$PRIMARY
EOF
