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

# aidc_part_name_taken <name>: whether a session has that name all the same (made before the names
# were kept), so that `aidc upgrade <name>` means it. --backend narrows where it looks.
aidc_part_name_taken() {
    ! aidc_is_git_session "$1" || return 1
    case "${AIDC_BACKEND_FLAG:-}" in
        docker) ;;
        *) ! bash "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/k8s/session-where.sh" "$1" >/dev/null || return 0 ;;
    esac
    case "${AIDC_BACKEND_FLAG:-}" in kubernetes|k8s) return 1 ;; esac
    declare -F docker_has_dev_container >/dev/null || . "$AIDC_SCRIPTS/lib/common.sh"
    docker_has_dev_container "$1"
}

# aidc_default_backend: the backend a command uses when no --backend flag says, "docker" or
# "kubernetes". The one rule, for `aidc create`, `aidc git` and `aidc repo` alike (and the MCP
# server's create_backend, held to it by its tests): the --backend flag (the dispatcher passes it
# as AIDC_BACKEND_FLAG), else the first top-level `backend:` line of the global config, else
# docker. A `kubernetes:` block alone changes nothing: a Docker user who ran `aidc k8s check`
# keeps Docker. Returns 1, saying why on stderr, for any other name.
aidc_default_backend() {
    local b="${AIDC_BACKEND_FLAG:-}" cfg="${HOME}/.config/aidc/config.yaml"
    if [ -z "$b" ] && [ -f "$cfg" ]; then
        b=$(sed -n 's/^backend:[[:space:]]*["'"'"']\{0,1\}\([a-z0-9]*\).*/\1/p' "$cfg" 2>/dev/null | head -n1)
    fi
    case "${b:-docker}" in
        docker) printf 'docker' ;;
        kubernetes|k8s) printf 'kubernetes' ;;
        *) printf '[aidc] error: unknown backend: %s; the backends are docker and kubernetes\n' "$b" >&2; return 1 ;;
    esac
}

# aidc_session_backend <name>: the backend that holds session <name>, "docker" or "kubernetes".
# The one rule for a command that names a session (the dispatcher's session verbs, `aidc config
# <session>`): the --backend flag (AIDC_BACKEND_FLAG) decides; else the configured cluster is
# asked first (k8s/session-where.sh: a quiet no when none is configured), and Docker otherwise. A
# cluster that did not answer, or answered with an error rather than yes or no, is said on stderr
# before Docker is tried, so a session in an unreachable cluster is never silently looked for on
# Docker alone. A name that is a session in the cluster and on this machine's Docker both is
# never picked for the user: refused, saying how to name the one meant (--backend). The git agent
# (the reserved name git), which each backend may run, goes to the cluster's as before. Returns
# 1, saying why on stderr, for an unknown --backend name or a name on both.
aidc_session_backend() {
    local name="${1:-}" where rc=0
    case "${AIDC_BACKEND_FLAG:-}" in
        "") ;;
        docker) printf 'docker'; return 0 ;;
        kubernetes|k8s) printf 'kubernetes'; return 0 ;;
        *) printf '[aidc] error: unknown backend: %s; the backends are docker and kubernetes\n' "$AIDC_BACKEND_FLAG" >&2; return 1 ;;
    esac
    where=$(bash "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/k8s/session-where.sh" "$name") || rc=$?
    case "$rc" in
        0)
            # common.sh's Docker helper asks the Docker side; no docker call here.
            declare -F docker_has_dev_container >/dev/null || . "$AIDC_SCRIPTS/lib/common.sh"
            if [ "$name" != "${AIDC_GIT_SESSION:-git}" ] && docker_has_dev_container "$name"; then
                printf "[aidc] error: '%s' is a session both on this machine and in the cluster: say which with --backend docker (this machine) or --backend kubernetes (the cluster)\n" "$name" >&2
                return 1
            fi
            printf 'kubernetes'; return 0 ;;
        2) printf '[aidc] %s\n' "the configured cluster did not answer; trying Docker for '${name}' (--backend kubernetes to insist)" >&2 ;;
        3) printf '[aidc] %s\n' "the configured cluster answered with an error, not whether '${name}' is there (${where}); trying Docker (--backend kubernetes to insist)" >&2 ;;
        4)  # said already, with the fix: Docker is used only for a session that is there
            declare -F docker_has_dev_container >/dev/null || . "$AIDC_SCRIPTS/lib/common.sh"
            docker_has_dev_container "$name" || return 1 ;;
    esac
    printf 'docker'
}

# aidc_rebuild_advice: what to run after the CLI changed version, one line each ("<command>  #
# <why>"): the builder for the user's default backend (aidc_default_backend), both builders when
# Docker is the default and the global config has a `kubernetes:` block too, then aidc upgrade,
# which goes to wherever each session lives. Returns 1 for a backend it cannot name (said on
# stderr by aidc_default_backend).
aidc_rebuild_advice() {
    local def cfg="${HOME}/.config/aidc/config.yaml"
    def=$(aidc_default_backend) || return 1
    if [ "$def" = docker ]; then
        printf '%s\n' "aidc rebuild                 # bake the Docker images at the new version"
        if [ -f "$cfg" ] && grep -q '^kubernetes:' "$cfg"; then
            printf '%s\n' "aidc rebuild --backend kubernetes   # and the cluster's (a cluster user: whether they are there)"
        fi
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
