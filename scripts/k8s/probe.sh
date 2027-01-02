#!/usr/bin/env bash
# probe.sh: whether this cluster answers, and takes this machine's login, a line (aidc connection list).
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
export AIDC_K8S_LOGIN_QUIET=1
for t in kubectl yq jq; do command -v "$t" >/dev/null 2>&1 || { echo "cannot be asked: ${t} is not installed"; exit 0; }; done
unset AIDC_ACT_AS   # the cluster itself, as this machine's own user
k8s_load_settings 2>/dev/null || { echo "cannot be asked: its settings cannot be read"; exit 0; }
said=$(k8s_login_ok 2>&1) || { printf '%s\n' "$said" | sed -n '1s/^\[aidc\] error: //p'; exit 0; }
if said=$(k8s_kubectl auth whoami --request-timeout=5s 2>&1 >/dev/null); then echo "answers"
elif said=$(k8s_login_refused "$said" 2>&1); then printf '%s\n' "$said" | sed -n '1s/^\[aidc\] error: //p'
else echo "does not answer"; fi
