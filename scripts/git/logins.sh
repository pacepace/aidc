#!/usr/bin/env bash
# logins.sh: the GitHub login of the connection's git container and the logins of its Claude accounts,
# for aidc login: "<what><tab><state><tab><detail>" a line; nothing for what is not used here.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=backend.sh
. "$AIDC_SCRIPTS/git/backend.sh"
GB_UP=0
gb_require 2>/dev/null
gb_status_head >/dev/null 2>&1
if [ "$GB_UP" = 1 ]; then
    case "$(gb_exec gitctl status 2>/dev/null)" in
        yes) printf 'github\tok\t\n' ;;
        no) printf 'github\tmissing\t\n' ;;
        *) printf 'github\tunknown\tGitHub did not confirm it\n' ;;
    esac
fi
dir=docker; [ "$AIDC_GIT_BACKEND" = docker ] || dir=k8s
bash "$AIDC_SCRIPTS/${dir}/claude.sh" account list --json 2>/dev/null </dev/null | jq -r '.accounts[]?
    | ["claude:\(.name)"] + (if .login_ended or .spent_reason == "login_ended" then ["ended", ""]
        elif .login_ends_soon then ["ends", "ends \(.login_ends_at)"] else ["ok", ""] end) | @tsv' 2>/dev/null || true
