#!/usr/bin/env bash
# aidc list, Kubernetes part: the user's sessions in the connection's cluster, with their taint,
# and the git agent (the git container's Claude, an aidc session under a reserved name). With
# AIDC_LIST_ROWS=1 (k8s/sessions.sh) only the rows, their fields kept apart by a "|".

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=../lib/claude-seen.sh
. "$AIDC_SCRIPTS/lib/claude-seen.sh"
ROWS_ONLY="${AIDC_LIST_ROWS:-}"
# no_answer: 4 tells who asks several places that the login is what is missing.
no_answer() { [ -z "$ROWS_ONLY" ] || [ -z "${K8S_LOGIN_ENDED:-}" ] || exit 4; exit 1; }
row() {
    if [ -n "$ROWS_ONLY" ]; then printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5"
    else printf '%-20s %-15s %-10s %-25s %-9s %s\n' "$1" "$2" "$3" "$4" "$5" "$6"; fi
}
k8s_require || no_answer
ns=$(k8s_user_ns "$AIDC_K8S_USER")
errf=$(mktemp) || die "cannot write a temporary file"
logins=$(mktemp -d) || die "cannot write a temporary folder"
trap 'rm -rf "$errf" "$logins"' EXIT
cluster_down() {
    K8S_LOGIN_ENDED=""
    k8s_no_sessions_why "$ns" "$(cat "$errf")"
    no_answer
}
# A cluster that does not answer is not a cluster with no sessions. The fields are kept apart by a
# "|": read takes two tabs for one, and a session that is not ready has no readyReplicas.
rows=$(k8s_kubectl -n "$ns" get statefulset -l app=dev --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.metadata.labels.aidc/session}{"|"}{.status.readyReplicas}{"|"}{.metadata.annotations.aidc/profile}{"|"}{.metadata.creationTimestamp}{"\n"}{end}' 2>"$errf") \
    || cluster_down
git=$(k8s_kubectl -n "$ns" get deployment -l "app=git,aidc/session=${K8S_GIT_SESSION}" --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.status.readyReplicas}{"|"}{.metadata.creationTimestamp}{"\n"}{end}' 2>"$errf") \
    || cluster_down
if [ -z "$rows" ] && [ -z "$git" ]; then
    [ -n "$ROWS_ONLY" ] || printf 'No aidc sessions in the cluster (%s).\n' "$ns"
    exit 0
fi
[ -n "$ROWS_ONLY" ] || row SESSION STATUS PROFILE STARTED TAINTED WHERE
# What each Claude shows of its login, all asked at once: each answer crosses the network.
while IFS='|' read -r s ready _; do
    case "${ready:-0}" in 0|'') continue ;; esac
    aidc_claude_login k8s_kubectl -n "$ns" exec "${s}-dev-0" -c dev --request-timeout=10s -- sudo -u vscode -H > "$logins/$s" &
done <<<"$rows"
wait
printf '%s\n' "$rows" | while IFS='|' read -r s ready profile started; do
    [ -n "$s" ] || continue
    case "${ready:-0}" in 0|'') st="starting" ;; *) st="running" ;; esac
    [ ! -s "$logins/$s" ] || st=$(cat "$logins/$s")
    row "$s" "$st" "${profile:-?}" "$started" \
        "$(k8s_session_taint "$ns" "$s" | cut -d' ' -f1)" "${AIDC_CONNECTION:-cluster}"
done
# Nothing starts while the user's storage is locked: say so, not only "starting".
case "$(printf '%s\n' "$rows" | cut -d'|' -f2 | sed 's/^$/0/' | sort -u) $(printf '%s' "$git" | cut -d'|' -f1)" in *0*|*" ") k8s_settle_storage "$ns" || true ;; esac
# The git agent: trusted (no proxy, no sandbox, so no taint to read), managed by aidc git start.
if [ -n "$git" ]; then
    IFS='|' read -r ready started <<<"$git"
    case "${ready:-0}" in 0|'') st="starting" ;; *) st="running" ;; esac
    row "$K8S_GIT_SESSION" "$st" "git-agent" "$started" "-" "${AIDC_CONNECTION:-cluster}"
fi
