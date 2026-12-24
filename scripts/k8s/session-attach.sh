#!/usr/bin/env bash
# aidc attach <name> [--share|--watch|--take-over] (a Kubernetes session): the session's tmux, as
# the session user.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=../lib/attach.sh
. "$AIDC_SCRIPTS/lib/attach.sh"
case "${1:-}" in -h|--help) printf 'aidc attach <name> [--share|--watch|--take-over]\n\nAttaches to the session'"'"'s tmux in the cluster.\n\n%s\n' "$ATTACH_USAGE"; exit 0 ;; esac
aidc_attach_args "$@"
NAME="$ATTACH_NAME"
validate_session_name "$NAME"
k8s_require || exit 1
# The git agent: its own pod and user (aidc git attach is the same).
if k8s_is_git_session "$NAME"; then k8s_git_attach "${AIDC_ATTACH_CMD[@]}" "$ATTACH_MODE" "aidc attach ${NAME}${AIDC_ATTACH_BACKEND:-}"; exit; fi
ns=$(k8s_user_ns "$AIDC_K8S_USER")
pod="${NAME}-dev-0"
k8s_require_session "$ns" "$NAME"
phase=$(k8s_kubectl -n "$ns" get pod "$pod" -o jsonpath='{.status.phase}') \
    || die "cannot read session '${NAME}': the cluster did not answer"
[ "$phase" = "Running" ] || k8s_settle_storage "$ns" || exit 1
[ "$phase" = "Running" ] || die "session '${NAME}' has no running dev pod (it is ${phase:-not there yet})"
# kubectl exec has no --user; sudo -u gives tmux the session user's socket, as `docker exec -u`.
k8s_kubectl -n "$ns" exec -it "$pod" -c dev -- sudo -u vscode -H env TERM="${TERM:-xterm-256color}" "${AIDC_ATTACH_CMD[@]}" "$ATTACH_MODE" "aidc attach ${NAME}${AIDC_ATTACH_BACKEND:-}"
