# shellcheck shell=bash
# The MCP bearer token files: each backend's server has its own (MCP-05, amended 2026-12-04),
# because an orchestrator tells which server a callback came from by its token, and one that
# has both a machine's Docker server and its cluster server refused every reply as matching
# two. The Docker server's is ~/.config/aidc/mcp-token: it checks every request against it
# (scripts/cmd-mcp.sh mounts the folder). The cluster server's is
# ~/.config/aidc/mcp-token-kubernetes: its start puts it in the server's Secret
# (scripts/k8s/mcp.sh). An orchestrator's config reads the one for the server it calls. Both
# backends make, read and rotate theirs here, in the same form.
#
# The file is the one of the backend named by _AIDC_MCP_TOKEN_BACKEND, docker unless the caller
# sets it to kubernetes after sourcing this (an inherited value is never used: it is set here).
#
# Self-contained: defines no die/err, and reports its own failures on stderr with a non-zero
# return (.claude/rules/learnings/shell-libraries.md). Only printf, dd, base64, tr, mktemp, ln,
# mv, chmod and mkdir.

_AIDC_MCP_TOKEN_BACKEND=docker

# aidc_mcp_token_file_of <docker|kubernetes>: that backend's token file's path.
aidc_mcp_token_file_of() {
    case "$1" in
        kubernetes)
            # Another aidc user's (CLI-32) is kept apart: their server's token is not this one's.
            # So is that of a cluster that was added (lib/connections.sh).
            if [ -n "${AIDC_ACT_AS:-}" ]; then printf '%s/users/%s.mcp-token' "${AIDC_CONNECTION_DIR:-${HOME}/.config/aidc}" "$AIDC_ACT_AS"
            elif [ -n "${AIDC_CONNECTION_DIR:-}" ]; then printf '%s/mcp-token' "$AIDC_CONNECTION_DIR"
            else printf '%s' "${HOME}/.config/aidc/mcp-token-kubernetes"; fi ;;
        docker) printf '%s' "${HOME}/.config/aidc/mcp-token" ;;
        *) printf '[aidc] error: no MCP token file for backend %s\n' "'$1'" >&2; return 1 ;;
    esac
}

# aidc_mcp_token_file: this backend's token file's path.
aidc_mcp_token_file() { aidc_mcp_token_file_of "$_AIDC_MCP_TOKEN_BACKEND"; }

# aidc_mcp_token_new: a new token on stdout: 32 random bytes, base64url without padding. Returns
# 1, saying so, when it could not make one of that length (43 characters).
aidc_mcp_token_new() {
    local tok
    tok=$(LC_ALL=C dd if=/dev/urandom bs=32 count=1 2>/dev/null | base64 | tr '+/' '-_' | tr -d '=\n')
    if [ "${#tok}" -lt 40 ]; then
        printf '[aidc] error: cannot make an MCP token (no random bytes from /dev/urandom)\n' >&2
        return 1
    fi
    printf '%s' "$tok"
}

# aidc_mcp_token_file_read [file]: the token in this backend's file (or [file]) on stdout,
# without the white space around it (as the server reads it); "" when there is no file, or an
# empty one. Returns 1, saying why, when the file cannot be read or holds what cannot be a
# token: it goes into the cluster Secret's manifest, so only base64url and base64 characters
# are taken.
aidc_mcp_token_file_read() {
    local f tok
    f="${1:-$(aidc_mcp_token_file)}"
    [ -s "$f" ] || return 0
    tok=$(cat "$f") || { printf '[aidc] error: cannot read %s\n' "$f" >&2; return 1; }
    tok="${tok#"${tok%%[![:space:]]*}"}"
    tok="${tok%"${tok##*[![:space:]]}"}"
    [ -n "$tok" ] || return 0
    case "$tok" in
        *[!A-Za-z0-9_=+/.-]*)
            printf '[aidc] error: %s holds something that is not a token (letters, digits and - _ . + / = only): aidc mcp token rotate makes a new one\n' "$f" >&2
            return 1 ;;
    esac
    printf '%s' "$tok"
}

# _aidc_mcp_token_tmp <token>: a temporary file beside the token file holding <token>, mode 0600
# from the start (made under umask 077), its path on stdout. Returns 1 when it cannot be made.
_aidc_mcp_token_tmp() {
    local f dir tmp
    f=$(aidc_mcp_token_file)
    dir=$(dirname "$f")
    mkdir -p "$dir" || return 1
    tmp=$(umask 077 && mktemp "${dir}/.${f##*/}.XXXXXX") || return 1
    if printf '%s\n' "$1" > "$tmp" && chmod 0600 "$tmp"; then
        printf '%s' "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# aidc_mcp_token_file_create <token>: the first write: <token> to the file when there is none
# (or an empty one), mode 0600 from the start. A link, not a rename, so a file another start
# wrote meanwhile is kept, and its token is the one this backend's server takes (read it back). Returns
# 1, saying so, when nothing could be written.
aidc_mcp_token_file_create() {
    local f tmp
    f=$(aidc_mcp_token_file)
    if tmp=$(_aidc_mcp_token_tmp "$1"); then
        if ln "$tmp" "$f" 2>/dev/null; then
            rm -f "$tmp"; return 0
        fi
        # an empty file is no token: it is replaced; one another start wrote is kept
        if [ -e "$f" ] && [ ! -s "$f" ]; then
            mv -f "$tmp" "$f" && return 0
        elif [ -s "$f" ]; then
            rm -f "$tmp"; return 0
        fi
        rm -f "$tmp"
    fi
    printf '[aidc] error: could not write %s\n' "$f" >&2
    return 1
}

# aidc_mcp_token_file_write <token>: rotate's write: <token> replaces the file's, mode 0600 from
# the start, in one rename (a reader sees the old token or the new, never part of one). Returns
# 1, saying so, when it could not.
aidc_mcp_token_file_write() {
    local f tmp
    f=$(aidc_mcp_token_file)
    if tmp=$(_aidc_mcp_token_tmp "$1"); then
        mv -f "$tmp" "$f" && return 0
        rm -f "$tmp"
    fi
    printf '[aidc] error: could not write %s\n' "$f" >&2
    return 1
}

# aidc_mcp_token_shared_note: says so on stderr, with what to do, when the Docker server's file
# and the cluster server's hold one token (a machine set up before each had its own, or a file
# copied): an orchestrator with both servers cannot tell their callbacks apart. Silent
# otherwise, and when a file cannot be read (its own read says why where it is used).
aidc_mcp_token_shared_note() {
    local d k
    d=$(aidc_mcp_token_file_read "$(aidc_mcp_token_file_of docker)" 2>/dev/null) || return 0
    k=$(aidc_mcp_token_file_read "$(aidc_mcp_token_file_of kubernetes)" 2>/dev/null) || return 0
    [ -n "$d" ] && [ "$d" = "$k" ] || return 0
    printf '[aidc] your Docker and cluster MCP servers have one token (%s and %s hold the same): an orchestrator with both cannot tell their replies apart; aidc mcp token rotate --on local gives the Docker server its own (then put it in the orchestrator'"'"'s entry for that server)\n' \
        "$(aidc_mcp_token_file_of docker)" "$(aidc_mcp_token_file_of kubernetes)" >&2
}
