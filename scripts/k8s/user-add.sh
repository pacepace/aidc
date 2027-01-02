#!/usr/bin/env bash
# aidc user add <name> [--encrypted] [--out FILE] [--duration D]: the user's namespace (Pod Security
# "baseline"), disk, credentials (ServiceAccounts, Roles and bindings for the user and their MCP
# server) and a kubeconfig for them. An admin runs it. Idempotent: `kubectl apply` leaves what
# is already right alone, a disk already set up is only checked, and the kubeconfig is issued
# again (a new token; the old one stays valid until it expires).

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"

USER_NAME="" CREDS_ARGS=() WANT_ENC=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) exec bash "$AIDC_SCRIPTS/cmd-user.sh" --help ;;
        --encrypted) WANT_ENC=1; shift ;;
        --out|--duration)
            [ $# -ge 2 ] || die "$1 needs a value"
            CREDS_ARGS+=("$1" "$2"); shift 2 ;;
        -*) die "unknown option: $1 (aidc user add <name> [--encrypted] [--out FILE] [--duration D])" ;;
        *)
            [ -z "$USER_NAME" ] || die "aidc user add takes one name (got: ${USER_NAME} $1)"
            USER_NAME="$1"; shift ;;
    esac
done
[ -n "$USER_NAME" ] || die "usage: aidc user add <name>"
k8s_valid_label "$USER_NAME" || die "user name '${USER_NAME}' must be lowercase letters, digits and dashes (a DNS label)"
k8s_as_admin
k8s_require || exit 1

ns=$(k8s_user_ns "$USER_NAME")
k8s_valid_label "$ns" || die "namespace '${ns}' would be longer than 63 characters"
sel=$(k8s_node_selector)

# The admission policies that narrow what a user's credentials may do need
# ValidatingAdmissionPolicy (Kubernetes 1.30); without it no user is set up (lib.sh,
# K8S_NO_VAP_WHY). Nothing has been made yet.
k8s_has_vap || die "$K8S_NO_VAP_WHY"
# Pages live only under the configured domain; it goes into the shared policy as rendered now.
if [ -z "$AIDC_K8S_INGRESS_DOMAIN" ]; then
    info "no kubernetes.ingress.domain in this config: users may make no pages (aidc create --expose) until it is set and aidc user add runs again"
elif ! k8s_valid_domain "$AIDC_K8S_INGRESS_DOMAIN"; then
    die "kubernetes.ingress.domain '${AIDC_K8S_INGRESS_DOMAIN}' is not a domain name; nothing was made"
fi

# Page names are <session>-<user>.<domain>: a user whose name ends in -<another user's name>
# could make the other's page names (a-bob's session x and bob's session x-a are both x-a-bob),
# so such a name is refused. Traefik names a login Middleware <namespace>-<name>, so a user whose
# name starts with <another user's name>- would make the other's Middleware names ambiguous
# (bob's x-a-login and bob-x's a-login are both <prefix>-u-bob-x-a-login): refused too. The
# admission policies then keep every user to their own.
others=$(k8s_kubectl get namespace -l aidc/role=user -o name --request-timeout=10s) \
    || die "the cluster did not answer (listing the other users); nothing was made"
for o in $others; do
    o="${o#namespace/}"; o="${o#"${AIDC_K8S_PREFIX}-u-"}"
    [ "$o" != "$USER_NAME" ] || continue
    case "$USER_NAME" in *-"$o") die "user name '${USER_NAME}' ends in -${o}, another user's name: their page names would overlap (<session>-${USER_NAME} and <session>-${o}); pick another name" ;; esac
    case "$o" in *-"$USER_NAME") die "user '${o}' ends in -${USER_NAME}: their page names would overlap (<session>-${o} and <session>-${USER_NAME}); pick another name" ;; esac
    case "$USER_NAME" in "$o"-*) die "user name '${USER_NAME}' starts with ${o}-, another user's name: their login Middleware names would overlap (Traefik's ${AIDC_K8S_PREFIX}-u-${o}-<name>); pick another name" ;; esac
    case "$o" in "$USER_NAME"-*) die "user '${o}' starts with ${USER_NAME}-: their login Middleware names would overlap (Traefik's ${AIDC_K8S_PREFIX}-u-${USER_NAME}-<name>); pick another name" ;; esac
done

# Encrypted storage of their own (SEC-12): asked for now, or theirs already (the namespace says so,
# and running this again must not take it away). ENC is what the namespace's label becomes.
ENC=$(k8s_kubectl get namespace "$ns" --ignore-not-found -o 'jsonpath={.metadata.labels.aidc/encrypted}' --request-timeout=10s) \
    || die "the cluster did not answer; nothing was made"
case "$ENC" in true|moving) ;; *) ENC="" ;; esac
DISK_CLASS=$(k8s_get "$ns" pvc disk -o 'jsonpath={.spec.storageClassName}') || die "the cluster did not answer (${DISK_CLASS}); nothing was made"
if [ "$WANT_ENC" = 1 ] || [ -n "$ENC" ]; then
    base=$(k8s_kubectl get storageclass "$AIDC_K8S_STORAGE_CLASS" -o json --request-timeout=10s) \
        || die "cannot read storage class ${AIDC_K8S_STORAGE_CLASS}; nothing was made"
    prov=$(printf '%s' "$base" | jq -r .provisioner); parent=$(printf '%s' "$base" | jq -r '.parameters.poolname // ""')
    [ "$prov" = zfs.csi.openebs.io ] && [ "$(printf '%s' "$base" | jq -r '.parameters.fstype // ""')" = zfs ] && [ -n "$parent" ] \
        || die "--encrypted needs a storage class of the OpenEBS ZFS driver with fstype zfs, and ${AIDC_K8S_STORAGE_CLASS} is ${prov}; nothing was made"
    ENC=true
    if [ -n "$DISK_CLASS" ] && [ "$DISK_CLASS" != "$(k8s_user_storage_class "$USER_NAME")" ]; then ENC=moving; fi
    info "applying the storage pod, which makes and opens encrypted storage on the node (${parent})"
    { k8s_render_storage "$sel" "$parent"; echo ---; k8s_render_storage_guard; } | k8s_kubectl apply -f - >&2
    k8s_kubectl -n "$(k8s_system_ns)" rollout status deployment/storage --timeout=180s >&2 \
        || die "the storage pod did not start (is its image built? aidc k8s build --only storage)"
fi
case "$ENC" in
    true) AIDC_K8S_STORAGE_CLASS=$(k8s_user_storage_class "$USER_NAME") ;;
    moving) AIDC_K8S_STORAGE_CLASS="$DISK_CLASS" ;;
esac

info "applying ${ns} and ${USER_NAME}'s disk (${AIDC_K8S_USER_DISK_SIZE} on ${AIDC_K8S_STORAGE_CLASS})"
k8s_render_user_shared | k8s_kubectl apply -f - >&2
phase=$(k8s_kubectl -n "$ns" get pvc disk -o jsonpath='{.status.phase}' 2>/dev/null || true)
if [ -n "$ENC" ]; then
    k8s_render_user "$USER_NAME" "$sel" "$ENC" | yq ea 'select(.kind != "Pod")' - | k8s_kubectl apply -f - >&2
    k8s_render_storage_access "$USER_NAME" "$parent" "$base" | k8s_kubectl apply -f - >&2
elif [ "$phase" = "Bound" ]; then
    k8s_render_user "$USER_NAME" "$sel" | yq ea 'select(.kind != "Pod")' - | k8s_kubectl apply -f - >&2
    info "${USER_NAME}'s disk is already set up"
else
    k8s_kubectl -n "$ns" delete pod disk-init --ignore-not-found --wait=true >/dev/null 2>&1 || true
    k8s_render_user "$USER_NAME" "$sel" | k8s_kubectl apply -f - >&2
    info "binding the disk"
    if ! k8s_kubectl -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded pod/disk-init --timeout=300s >/dev/null; then
        die "the disk did not bind; see: kubectl -n ${ns} describe pvc disk; kubectl -n ${ns} describe pod disk-init"
    fi
    k8s_kubectl -n "$ns" delete pod disk-init --wait=false >/dev/null 2>&1 || true
fi
[ -n "$ENC" ] || phase=$(k8s_kubectl -n "$ns" get pvc disk -o jsonpath='{.status.phase}' 2>/dev/null || true)
[ "$phase" = "Bound" ] || [ -n "$ENC" ] || die "${USER_NAME}'s disk is ${phase:-missing}, not Bound"

info "applying ${USER_NAME}'s credentials: ServiceAccount ${K8S_USER_SA} (the user) and ${K8S_MCP_SA} (their MCP server), each with its Role in ${ns}"
k8s_render_user_access "$USER_NAME" | k8s_kubectl apply -f - >&2
# The people with logins of their own (K8S-29) keep the same rights as the user.
people=$(k8s_kubectl -n "$ns" get serviceaccount -l aidc/person -o jsonpath='{range .items[*]}{.metadata.labels.aidc/person}{"\n"}{end}') \
    || die "the cluster did not answer (who has a login of their own); run this again"
while read -r p; do
    [ -z "$p" ] || k8s_render_person_access "$USER_NAME" "$p" | k8s_kubectl apply -f - >&2
done <<<"$people"
info "${USER_NAME} is set up in ${ns}. They add their own GitHub login (aidc git login) and Claude accounts."

bash "$AIDC_SCRIPTS/k8s/user-creds.sh" "$USER_NAME" ${CREDS_ARGS[@]+"${CREDS_ARGS[@]}"}
case "$ENC:$phase" in
    moving:*) info "next: ${USER_NAME} runs \`aidc storage setup --cluster\` for their key, then you move what they have onto it (aidc user move ${USER_NAME})" ;;
    true:Bound) ;;
    true:*) info "next: ${USER_NAME} runs \`aidc storage setup --cluster\`, which makes their key and with it their disk" ;;
esac
# Optional: a user who never pushes from the cluster needs no git container.
info "next, for pushes and PRs: ${USER_NAME} runs \`aidc git start\` (with kubernetes.user: ${USER_NAME}), then \`aidc git attach\` to log in"
