#!/usr/bin/env bash
# logins.sh [cluster]: the logins a cluster needs, and how each is, for scripts/login.py (its Row says
# what the columns are). The cluster's own comes first: with none that works nothing else can be
# asked. `cluster`: that one alone. The token itself is never printed.
set -uo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
export AIDC_K8S_LOGIN_QUIET=1   # nothing renews itself, or is said, while it is only looked at
for t in kubectl yq jq; do command -v "$t" >/dev/null 2>&1 || { printf 'cluster\tunknown\t%s is not installed\n' "$t"; exit 0; }; done
said=$(mktemp) && trap 'rm -f "$said"' EXIT || exit 1
trap 'exit 130' INT; trap 'exit 143' TERM
state=ok detail=""
if ! { k8s_load_settings && k8s_login_ok; } 2>"$said"; then
    state=unknown detail=$(sed -n '1s/^\[aidc\] error: //p' "$said")
    if [ -n "${K8S_LOGIN_ENDED:-}" ]; then
        state=refused detail=""
        [ -e "$(k8s_login_file)" ] || state=missing
    fi
fi
file=$(k8s_login_file)
# Another user's is kept apart from this machine's own, which is used while there is none.
if [ -n "${AIDC_ACT_AS:-}" ] && [ "$state" != ok ]; then
    file=$(k8s_user_kubeconfig "$AIDC_ACT_AS")
    # shellcheck disable=SC2034  # lib.sh reads them
    [ -e "$file" ] || [ "$state" = unknown ] || { state=missing detail=""; AIDC_K8S_KUBECONFIG="$file" AIDC_K8S_CONTEXT=""; }
fi
user="${AIDC_ACT_AS:-$AIDC_K8S_USER}" ns=$(k8s_user_ns "${AIDC_ACT_AS:-$AIDC_K8S_USER}")
whose="" from=0 ends=0
if times=$(k8s_token_times "$(k8s_login_token)"); then read -r from ends whose <<<"$times"; fi
if [ "$ends" -gt 0 ]; then
    now=$(date +%s)
    if [ "$ends" -le "$now" ]; then state=ended detail="on $(k8s_when "$ends")"
    elif [ "$state" = ok ]; then
        detail="until $(k8s_when "$ends")"
        ! k8s_login_soon "$from" "$ends" "$now" || state=ends
    fi
fi
if [ "$state" = ok ] || [ "$state" = ends ]; then
    if ! why=$(k8s_kubectl auth whoami --request-timeout=5s 2>&1 >/dev/null); then
        if k8s_login_refused "$why" 2>/dev/null; then state=refused detail=""; else state=unknown detail="it does not answer"; fi
    fi
fi
# The context to keep a new one under: the one aidc uses now, when it is this user's.
ctx="${AIDC_K8S_CONTEXT:-}"
case "$whose" in
    "system:serviceaccount:${ns}:aidc-user"|"system:serviceaccount:${ns}:aidc-user-"*)
        ctx="${ctx:-$(aidc_yq '.["current-context"] // ""' "$file" 2>/dev/null)}" ;;
    *) whose="" ;;
esac
admin=""
[ -z "${K8S_ADMIN_LOGIN:-}" ] || admin=yes
printf 'cluster\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$state" "$detail" "$file" "$user" "$ns" "$ctx" "$whose" "$(k8s_login_renew "$whose")" "$admin"
[ "${1:-}" != cluster ] || exit 0
case "$state" in ok|ends) AIDC_GIT_BACKEND=kubernetes bash "$AIDC_SCRIPTS/git/logins.sh" ;; esac
