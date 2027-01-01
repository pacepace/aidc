#!/usr/bin/env bash
# session-where.sh <name>: whether <name> is a session in the configured cluster.
#   exit 0  it is
#   exit 1  it is not, or no cluster is configured (kubectl or yq missing counts as none)
#   exit 2  the cluster could not be asked: an unreachable cluster is not an answer
#   exit 3  the cluster answered, but with an error (Forbidden, say), not with the session or
#           its absence; the error's first line is printed on stdout
#   exit 4  the login to the cluster ended, or the cluster refuses it: said on stderr, with the fix
# A name no session can have (--help, say) is exit 1 without asking: kubectl would refuse the
# selector itself, and that refusal is not the cluster's silence.
# `session-where.sh --configured`: exit 0 when a cluster is configured. Quiet. The dispatcher
# uses it to send a verb that names a session to the backend the session lives on, without
# itself calling kubectl.

set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh" 2>/dev/null || exit 1
command -v kubectl >/dev/null 2>&1 && _aidc_has_yq || exit 1
name="${1:-}"
if [ "$name" = "--configured" ]; then
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] && [ "$(aidc_yq '.kubernetes | type' "$cfg" 2>/dev/null)" = "!!map" ]; exit
fi
export AIDC_K8S_LOGIN_QUIET=1   # one that ends soon is the verb's own to say
k8s_load_settings || { [ -z "${K8S_LOGIN_ENDED:-}" ] || exit 4; exit 2; }
[ "$AIDC_K8S_CONFIGURED" = "true" ] || exit 1
session_name_ok "$name" || exit 1   # lib/common.sh's one rule, through lib.sh
k8s_login_ok || exit 4
errf=$(mktemp) || exit 2
found=$(k8s_kubectl -n "$(k8s_user_ns "$AIDC_K8S_USER")" get deployment,statefulset \
    -l "aidc/session=${name},app in (dev,proxy,git)" -o name --request-timeout=5s 2>"$errf"); rc=$?
err=$(head -n1 "$errf"); rm -f "$errf"
if [ "$rc" -ne 0 ]; then
    ! k8s_login_refused "$err" || exit 4
    case "$err" in "Error from server"*) printf '%s\n' "$err"; exit 3 ;; esac
    exit 2
fi
[ -n "$found" ]
