#!/usr/bin/env bash
# Whom a session commits as (MCP-51), for both backends' aidc create. Sourced.
# shellcheck source=common.sh
declare -F die >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# aidc_git_identity <--git-name> <--git-email>: sets GIT_ID_NAME and GIT_ID_EMAIL to the two given, else
# to this machine's git config, else to nothing (a machine's name alone or with a control character
# would only break the session's .gitconfig). A given one that git would not take as written stops.
aidc_git_identity() {
    local strip
    GIT_ID_NAME="$1" GIT_ID_EMAIL="$2"
    if [ -n "$1$2" ]; then
        if [ -z "$1" ] || [ -z "$2" ]; then die "--git-name and --git-email go together: whom the session commits as"; fi
        # What git itself drops from the ends of a name: one of nothing else is no name to it.
        strip=$(printf '%s' "$1" | tr -d '[:space:].,:;<>"\\'"'")
        case "$1" in *[[:cntrl:]\<\>]*) strip="" ;; esac
        [ -n "$strip" ] || die "--git-name is not a name git takes"
        case "$2" in *[[:cntrl:][:space:]\<\>]*|*@*@*|@*|*@) die "--git-email is not an email address" ;; *@*) ;; *) die "--git-email is not an email address" ;; esac
        return 0
    fi
    GIT_ID_NAME=$(git config --get user.name 2>/dev/null || true)
    GIT_ID_EMAIL=$(git config --get user.email 2>/dev/null || true)
    case "${GIT_ID_NAME}${GIT_ID_EMAIL}" in *[[:cntrl:]]*) GIT_ID_NAME="" ;; esac
    [ -n "$GIT_ID_NAME" ] && [ -n "$GIT_ID_EMAIL" ] || GIT_ID_NAME="" GIT_ID_EMAIL=""
}
