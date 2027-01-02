#!/usr/bin/env bash
# aidc list, Kubernetes part: the user's sessions in the configured cluster, with their taint,
# and the git agent (the git container's Claude, an aidc session under a reserved name). Run by
# `aidc list` with Docker's rows in AIDC_LIST_DOCKER_ROWS (cmd-list.sh): one table for both.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
docker_rows="${AIDC_LIST_DOCKER_ROWS:-}"
header() { printf '%-20s %-15s %-10s %-25s %-9s %s\n' "SESSION" "STATUS" "PROFILE" "STARTED" "TAINTED" "WHERE"; }
# Docker's sessions are shown even when the cluster does not answer, or is not asked.
only_docker() { [ -z "$docker_rows" ] || { header; printf '%s\n' "$docker_rows"; }; }
k8s_require || { only_docker; exit 1; }
ns=$(k8s_user_ns "$AIDC_K8S_USER")
errf=$(mktemp) || die "cannot write a temporary file"
trap 'rm -f "$errf"' EXIT
cluster_down() {
    only_docker
    k8s_no_sessions_why "$ns" "$(cat "$errf")"
    exit 1
}
# A cluster that does not answer is not a cluster with no sessions. The fields are kept apart by a
# "|": read takes two tabs for one, and a session that is not ready has no readyReplicas.
rows=$(k8s_kubectl -n "$ns" get statefulset -l app=dev --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.metadata.labels.aidc/session}{"|"}{.status.readyReplicas}{"|"}{.metadata.annotations.aidc/profile}{"|"}{.metadata.creationTimestamp}{"\n"}{end}' 2>"$errf") \
    || cluster_down
git=$(k8s_kubectl -n "$ns" get deployment -l "app=git,aidc/session=${K8S_GIT_SESSION}" --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.status.readyReplicas}{"|"}{.metadata.creationTimestamp}{"\n"}{end}' 2>"$errf") \
    || cluster_down
if [ -z "$rows" ] && [ -z "$git" ] && [ -z "$docker_rows" ]; then
    if [ -n "${AIDC_LIST_DOCKER_ROWS+set}" ]; then
        printf 'No aidc sessions, on this machine or in the cluster.\n'
    else
        printf 'No aidc sessions in the cluster (%s).\n' "$ns"
    fi
    exit 0
fi
header
[ -z "$docker_rows" ] || printf '%s\n' "$docker_rows"
printf '%s\n' "$rows" | while IFS='|' read -r s ready profile started; do
    [ -n "$s" ] || continue
    case "${ready:-0}" in 0|'') st="starting" ;; *) st="running" ;; esac
    printf '%-20s %-15s %-10s %-25s %-9s %s\n' "$s" "$st" "${profile:-?}" "$started" \
        "$(k8s_session_taint "$ns" "$s" | cut -d' ' -f1)" "${AIDC_CONNECTION:-cluster}"
done
# Nothing starts while the user's storage is locked: say so, not only "starting".
case "$(printf '%s\n' "$rows" | cut -d'|' -f2 | sed 's/^$/0/' | sort -u) $(printf '%s' "$git" | cut -d'|' -f1)" in *0*|*" ") k8s_settle_storage "$ns" || true ;; esac
# The git agent: trusted (no proxy, no sandbox, so no taint to read), managed by aidc git start.
if [ -n "$git" ]; then
    IFS='|' read -r ready started <<<"$git"
    case "${ready:-0}" in 0|'') st="starting" ;; *) st="running" ;; esac
    printf '%-20s %-15s %-10s %-25s %-9s %s\n' "$K8S_GIT_SESSION" "$st" "git-agent" "$started" "-" "${AIDC_CONNECTION:-cluster}"
fi
