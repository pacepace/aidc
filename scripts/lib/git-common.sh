# shellcheck shell=bash
# The git container's shared pieces on the CLI side, for both backends (docs/design-12-kubernetes.md,
# "Git"): the reserved session name, which backend a command talks to, and the helpers that print
# what the git container says. No docker or kubectl here: each backend's scripts call their own.
#
# Defines no die/err: a sourced library reports its own failures (test-lib-self-contained.sh).

# The git agent's session name, reserved on both backends: the git container is the session
# named git (aidc list|attach|logs|status find it), no session may take the name, and aidc kill
# refuses it. The one definition; the MCP server's GIT_SESSION is held to it by its tests.
# shellcheck disable=SC2034  # read by the scripts that source this
AIDC_GIT_SESSION=git
aidc_is_git_session() { [ "${1:-}" = "$AIDC_GIT_SESSION" ]; }

# aidc_is_part <name>: whether it names one of aidc's own running parts (`aidc upgrade <part>`,
# scripts/part-upgrade.sh). No new session may take one of these names, on either backend.
aidc_is_part() { case "${1:-}" in "$AIDC_GIT_SESSION"|mcp|broker|sync) return 0 ;; esac; return 1; }

# The connections, and which one a command goes to (lib/connections.sh).
# shellcheck source=connections.sh
declare -F aidc_on >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/connections.sh"

# aidc_part_name_taken <name> [<connection>]: whether a session (there, or anywhere) has that name all
# the same (made before the names were kept), so that `aidc upgrade <name>` means it.
aidc_part_name_taken() {
    local c
    ! aidc_is_git_session "$1" || return 1
    for c in ${2:-$(aidc_clusters) local}; do
        if aidc_on "$c" +session-where "$1" >/dev/null; then return 0; fi
    done
    return 1
}

# aidc_default_backend: how the scripts that serve both types call the type of the connection the
# command is on, "docker" or "kubernetes": what the dispatcher settled (AIDC_BACKEND_FLAG), else the
# default connection's. Returns 1, saying why on stderr, when that cannot be told, or is neither: on
# another machine that machine's own aidc runs, never these scripts.
aidc_default_backend() {
    local b="${AIDC_BACKEND_FLAG:-}" name type
    if [ -z "$b" ]; then
        name=$(aidc_default_connection) && type=$(aidc_connection_type "$name") || return 1
        case "$type" in
            local) b=docker ;;
            cluster) b=kubernetes ;;
            *) echo "[aidc] error: ${name} is neither Docker on this machine nor a cluster: say where with --on" >&2; return 1 ;;
        esac
    fi
    printf '%s' "$b"
}

# aidc_rebuild_advice: what to run after the CLI changed version, one line each ("<command>  #
# <why>"): the builder of the default connection, and each cluster's when that is none, then aidc
# upgrade, which goes to wherever each session lives. A default on another machine was not updated, so
# this machine's Docker is named. Returns 1 when the default cannot be told (said on stderr).
aidc_rebuild_advice() {
    local def type on="           " c
    def=$(aidc_default_connection) && type=$(aidc_connection_type "$def") || return 1
    case "${AIDC_BACKEND_FLAG:-}" in docker) type=local ;; kubernetes) type=cluster ;; esac
    if [ "$type" != cluster ]; then
        [ "$type" = local ] || on=" --on local"
        printf '%s\n' "aidc rebuild${on}      # bake the Docker images at the new version"
        for c in $(aidc_clusters); do
            printf '%s\n' "aidc rebuild --on ${c}   # and the cluster's (a cluster user: whether they are there)"
        done
    else
        printf '%s\n' "aidc rebuild                 # the cluster's images at the new version (a cluster user: whether they are there)"
    fi
    printf '%s\n' "aidc upgrade --all           # then everything that runs onto it (it lists them and asks)"
}

# aidc_printable: stdin to stdout without control characters other than tab and newline (an
# escape sequence, a carriage return, a bell). For text a session can write (folder names,
# branch names, origin URLs) on its way to the user's terminal.
aidc_printable() {
    LC_ALL=C tr -d '\000-\010\013-\037\177'
}
# aidc_bytes <size>: a Kubernetes-style size (512Mi, 1.5Gi, 2G, 1500) in bytes; returns 1 when unreadable.
aidc_bytes() {
    printf '%s' "$1" | grep -Ex '[0-9]+(\.[0-9]+)?(Ki|Mi|Gi|Ti|k|K|M|G|T)?' >/dev/null || return 1
    printf '%s\n' "$1" | awk '{
        u = $0; gsub(/[0-9.]/, "", u)
        f[""] = 1; f["Ki"] = 1024; f["Mi"] = 1024^2; f["Gi"] = 1024^3; f["Ti"] = 1024^4
        f["k"] = f["K"] = 1e3; f["M"] = 1e6; f["G"] = 1e9; f["T"] = 1e12
        printf "%.0f\n", ($0 + 0) * f[u] }'
}
# aidc_git_print_protection: `gitctl protection` lines on stdin, for the user. Returns 1 when
# something is missing (force pushes or deletion not blocked, merge commits not allowed).
aidc_git_print_protection() {
    local k v repo="" def="" f="" d="" m="" sq="" rb=""
    while read -r k v; do
        case "$k" in repo) repo="$v" ;; default) def="$v" ;; force-push) f="$v" ;; deletion) d="$v" ;;
            merge-commit) m="$v" ;; squash) sq="$v" ;; rebase) rb="$v" ;; esac
    done
    printf 'GitHub protections of %s (default branch %s):\n' "${repo:-?}" "${def:-?}"
    printf '  force pushes:   %s\n  deletion:       %s\n  merge commits:  %s (squash %s, rebase %s)\n' \
        "${f:-unknown}" "${d:-unknown}" "${m:-unknown}" "${sq:-unknown}" "${rb:-unknown}"
    [ "$f" = blocked ] && [ "$d" = blocked ] && [ "$m" = allowed ]
}
# aidc_git_print_tidy: `gitctl tidy` lines on stdin, for the user: what went, then every leftover.
aidc_git_print_tidy() {
    local k v done_="" left=""
    while read -r k v; do
        case "$k" in
            deleted-remote) done_+=$'\n'"  deleted on GitHub: ${v}" ;;
            deleted-branch) done_+=$'\n'"  deleted branch: ${v}" ;;
            removed-worktree) done_+=$'\n'"  removed worktree: ${v}" ;;
            pruned) done_+=$'\n'"  pruned the record of a deleted worktree: ${v}" ;;
            kept-remote) left+=$'\n'"  merged, but GitHub kept it: ${v}" ;;
            unpushed) left+=$'\n'"  unpushed: ${v#* } (${v%% *} commit(s) on no GitHub branch)" ;;
            unmerged) left+=$'\n'"  pushed, not merged yet: ${v}" ;;
            uncommitted) left+=$'\n'"  merged, but its worktree has uncommitted changes: ${v}" ;;
            checked-out) left+=$'\n'"  merged, but the working copy has it checked out: ${v}" ;;
            detached) left+=$'\n'"  worktree on a detached HEAD: ${v}" ;;
            locked) left+=$'\n'"  locked worktree: ${v}" ;;
            orphaned) left+=$'\n'"  orphaned worktree folder (its record is gone): ${v}" ;;
            cannot-delete) left+=$'\n'"  the git container cannot delete: ${v}" ;;
        esac
    done
    printf 'tidied:%s\n' "${done_:- nothing to delete}"
    printf 'left for you:%s\n' "${left:- nothing}"
}
