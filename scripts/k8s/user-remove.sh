#!/usr/bin/env bash
# aidc user remove <name> [--yes]: remove a user and everything aidc made for them, so nothing
# piles up: their namespace (sessions' leftovers, the git container, the ServiceAccounts and
# Roles), their disk and kept audit trails with the volumes and data behind them (a retaining
# class keeps a volume whose claim is deleted: each is set to Delete first), their
# ClusterRoleBindings and network grants in other namespaces, and, with the last user, the
# shared ClusterRoles and admission policies.
# An admin runs it. It refuses while the user has sessions, and asks first (type the name)
# unless --yes.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"

USER_NAME="" YES=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) exec bash "$AIDC_SCRIPTS/cmd-user.sh" --help ;;
        --yes|-y) YES=1; shift ;;
        -*) die "unknown option: $1 (aidc user remove <name> [--yes])" ;;
        *)
            [ -z "$USER_NAME" ] || die "aidc user remove takes one name (got: ${USER_NAME} $1)"
            USER_NAME="$1"; shift ;;
    esac
done
[ -n "$USER_NAME" ] || die "usage: aidc user remove <name> [--yes]"
k8s_valid_label "$USER_NAME" || die "user name '${USER_NAME}' must be lowercase letters, digits and dashes (a DNS label)"
# shellcheck source=../lib/act-as.sh
. "$AIDC_SCRIPTS/lib/act-as.sh"
k8s_as_admin
k8s_require || exit 1
WAIT="${AIDC_USER_REMOVE_WAIT:-300s}"

ns=$(k8s_user_ns "$USER_NAME")
have_ns=$(k8s_kubectl get namespace "$ns" --ignore-not-found -o name --request-timeout=10s) \
    || die "the cluster did not answer; nothing removed"

# Encrypted storage of their own (SEC-12): its dataset and classes go too.
own_class=$(k8s_kubectl get storageclass "$(k8s_user_storage_class "$USER_NAME")" --ignore-not-found -o 'jsonpath={.metadata.labels.aidc/user}' --request-timeout=10s) \
    || die "the cluster did not answer; nothing removed"
[ "$own_class" = "$USER_NAME" ] || own_class=""

if [ -n "$have_ns" ]; then
    sessions=$(k8s_kubectl -n "$ns" get statefulset -l aidc/session -o jsonpath='{range .items[*]}{.metadata.labels.aidc/session}{" "}{end}' \
        --request-timeout=10s) || die "the cluster did not answer; nothing removed"
    if [ -n "${sessions// /}" ]; then
        die "${USER_NAME} has sessions running (${sessions% }): ${USER_NAME} kills them first (aidc kill <name>); nothing removed"
    fi
fi

# Every volume claimed in the namespace, bound or left released by a claim deleted earlier.
pvs=$(k8s_kubectl get pv -o json --request-timeout=10s) || die "cannot read the cluster's volumes; nothing removed"
pvs=$(printf '%s' "$pvs" | jq -r --arg ns "$ns" '.items[] | select(.spec.claimRef.namespace == $ns)
    | "\(.metadata.name)\t\(.spec.claimRef.name)\t\(.spec.persistentVolumeReclaimPolicy)\t\(.status.phase)"')
crbs=$(k8s_kubectl get clusterrolebinding "$(k8s_user_crb "$USER_NAME")" "$(k8s_mcp_crb "$USER_NAME")" \
    --ignore-not-found -o name --request-timeout=10s) || die "the cluster did not answer; nothing removed"
# The people with a login of their own to this area (aidc user creds --for).
people=$(k8s_kubectl get clusterrolebinding -l "aidc/user=${USER_NAME},aidc/person" \
    -o jsonpath='{range .items[*]}{.metadata.labels.aidc/person}{"\n"}{end}' --request-timeout=10s) \
    || die "the cluster did not answer; nothing removed"
# The other namespaces the user was let give their sessions (aidc user allow-network).
nets=$(k8s_kubectl get rolebinding -A -l "aidc/user=${USER_NAME},aidc/grant=network" \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' --request-timeout=10s) \
    || die "the cluster did not answer; nothing removed"

if [ -z "$have_ns" ] && [ -z "$pvs" ] && [ -z "$crbs" ] && [ -z "$people" ] && [ -z "$nets" ] && [ -z "$own_class" ]; then
    info "nothing of ${USER_NAME} is in the cluster (no ${ns}, no volumes, no bindings)"
    exit 0
fi

{
    printf 'This removes %s for good:\n' "$USER_NAME"
    [ -z "$have_ns" ] || printf '  namespace %s and everything in it (the git container, its logins, credentials)\n' "$ns"
    if [ -n "$pvs" ]; then
        printf '  volumes and their data (each set to Delete first):\n'
        printf '%s\n' "$pvs" | awk -F'\t' '{ printf "    %s (claim %s, %s, %s)\n", $1, $2, $3, $4 }'
    fi
    [ -z "$own_class" ] || printf '  their encrypted storage, its two storage classes and the key aidc may hold\n'
    [ -z "$crbs" ] || printf '%s\n' "$crbs" | sed 's/^/  /'
    [ -z "$people" ] || printf '  the logins of %s\n' "$(printf '%s\n' "$people" | paste -sd, - | sed 's/,/, /g')"
    [ -z "$nets" ] || printf '%s\n' "$nets" | awk -v rb="$(k8s_network_rb "$USER_NAME")" 'NF { print "  rolebinding " rb " in " $1 " (aidc user allow-network)" }'
} >&2
if [ -z "$YES" ]; then
    [ -t 0 ] || die "not a terminal: pass --yes to remove ${USER_NAME} without being asked"
    printf 'Type %s to remove it: ' "$USER_NAME" >&2
    read -r answer || answer=""
    [ "$answer" = "$USER_NAME" ] || die "not removed"
fi

rc=0
# Volumes first: once the namespace is gone a retained volume's data would stay behind.
while IFS=$'\t' read -r pv _ policy _; do
    [ -n "$pv" ] || continue
    [ "$policy" = Delete ] && continue
    k8s_kubectl patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null \
        || { err "cannot set volume ${pv} to Delete: its data would stay; nothing more removed"; exit 1; }
done <<<"$pvs"

if [ -n "$have_ns" ]; then
    info "deleting namespace ${ns}"
    k8s_kubectl delete namespace "$ns" --wait=true --timeout="$WAIT" >&2 \
        || { err "namespace ${ns} is not gone after ${WAIT}: see kubectl get namespace ${ns} -o yaml"; rc=1; }
fi
while IFS=$'\t' read -r pv _; do
    [ -n "$pv" ] || continue
    if k8s_kubectl wait --for=delete "pv/${pv}" --timeout="$WAIT" >/dev/null 2>&1; then
        info "volume ${pv} and its data are deleted"
    else
        err "volume ${pv} is still there after ${WAIT}: its provisioner has not deleted it; see kubectl describe pv ${pv}"
        rc=1
    fi
done <<<"$pvs"

own_left="$own_class"
if [ -n "$own_class" ] && [ "$rc" = 0 ]; then
    # Once the volumes are gone: the pod refuses a dataset that still has one. The classes last, so
    # that running this again finds what is left.
    if k8s_kubectl -n "$(k8s_system_ns)" exec deployment/storage -- /usr/local/bin/aidc-zfs-keys remove "$USER_NAME" </dev/null >&2; then
        k8s_kubectl delete storageclass "$(k8s_user_storage_class "$USER_NAME")" "$(k8s_user_session_class "$USER_NAME")" --ignore-not-found >&2 && own_left="" || rc=1
    else err "${USER_NAME}'s encrypted storage is still there (see above)"; rc=1; fi
fi

k8s_kubectl delete clusterrolebinding "$(k8s_user_crb "$USER_NAME")" "$(k8s_mcp_crb "$USER_NAME")" \
    --ignore-not-found >&2 || rc=1
while read -r p; do
    [ -n "$p" ] || continue
    k8s_kubectl delete clusterrolebinding "$(k8s_person_crb "$USER_NAME" "$p")" --ignore-not-found >&2 || rc=1
    rm -f "$HOME/.config/aidc/users/${USER_NAME}.${p}.kubeconfig"
done <<<"$people"
while read -r n; do
    [ -n "$n" ] || continue
    k8s_kubectl -n "$n" delete rolebinding "$(k8s_network_rb "$USER_NAME")" --ignore-not-found >&2 || rc=1
done <<<"$nets"

# The shared pieces go with the last user of this prefix.
left=$(k8s_kubectl get namespace -l aidc/role=user -o name --request-timeout=10s) || left="?"
case "$left" in
    "")
        info "no users left: removing the shared ClusterRoles and admission policies"
        k8s_kubectl delete clusterrole "$(k8s_user_clusterrole)" "$(k8s_mcp_clusterrole)" "$(k8s_network_clusterrole)" \
            --ignore-not-found >&2 || rc=1
        # shellcheck disable=SC2046  # one policy name per word
        k8s_kubectl delete validatingadmissionpolicybinding,validatingadmissionpolicy "$(k8s_user_volume_policy)" \
            $(k8s_user_object_policies) "$(k8s_storage_guard)" --ignore-not-found >/dev/null 2>&1 || true
        # Running this again needs the storage pod while there is encrypted storage left to delete.
        if [ -z "$own_left" ]; then
            k8s_kubectl -n "$(k8s_system_ns)" delete deployment storage --ignore-not-found >&2 || rc=1
            k8s_kubectl delete clusterrolebinding,clusterrole "${AIDC_K8S_PREFIX}-storage" --ignore-not-found >&2 || rc=1
        fi ;;
    "?") info "could not list the remaining users: the shared ClusterRoles stay" ;;
esac

kc="$HOME/.config/aidc/users/${USER_NAME}.kubeconfig"
if [ -f "$kc" ]; then
    rm -f "$kc" && info "removed ${kc} (its token was already dead with the namespace)"
fi
# What else this machine kept to work as them (CLI-32): their MCP server's token, the settings the
# last command used, and the choice itself, which every later command would fail on.
rm -f "$HOME/.config/aidc/users/${USER_NAME}.mcp-token" "${XDG_STATE_HOME:-$HOME/.local/state}/aidc/users/${USER_NAME}.yaml"
if [ "$(aidc_kept_user)" = "$USER_NAME" ]; then
    rm -f "$(aidc_act_as_file)" && info "commands act as your own user again (they acted as ${USER_NAME})"
fi
[ "$rc" = 0 ] || die "${USER_NAME} is not completely removed (see above); run aidc user remove ${USER_NAME} again"
info "${USER_NAME} is removed"
