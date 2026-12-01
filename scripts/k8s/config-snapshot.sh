#!/usr/bin/env bash
# aidc config <name> (a Kubernetes session): the session's frozen config-snapshot.yaml, as
# session-create.sh wrote it into the session's audit-seed ConfigMap (manifests.sh,
# K8S_AUDIT_SEED_FILES), the same file `aidc config <name>` prints for a Docker session.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
case "${1:-}" in -h|--help) printf 'aidc config <name>: the session'"'"'s frozen config-snapshot.yaml\n'; exit 0 ;; esac
NAME="${1:-}"
validate_session_name "$NAME"
k8s_require || exit 1
ns=$(k8s_user_ns "$AIDC_K8S_USER")
if k8s_is_git_session "$NAME"; then
    die "${NAME} is your git agent (the git container), not a session: it has no config snapshot (aidc git status)"
fi
k8s_require_session "$ns" "$NAME"
snap=$(k8s_kubectl -n "$ns" get configmap "${NAME}-audit-seed" --request-timeout=10s \
    -o 'jsonpath={.data.config-snapshot\.yaml}') \
    || die "cannot read session '${NAME}'s config snapshot (configmap ${NAME}-audit-seed in ${ns}): see the error above"
[ -n "$snap" ] || die "could not locate config-snapshot.yaml for session ${NAME} (configmap ${NAME}-audit-seed in ${ns} has none)"
printf '%s\n' "$snap"
