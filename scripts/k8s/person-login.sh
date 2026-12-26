#!/usr/bin/env bash
# person-login.sh make|remake|remove <user> <person> | list <user>: the login one person has of their
# own to an aidc user's area (K8S-29), for `aidc user creds` (user-creds.sh), which has checked the
# names and issues the token. All of it takes an admin.
#   make     the ServiceAccount aidc-user-<person> and its rights, once every shared policy covers it;
#            safe to run again
#   remake   the same after deleting the account, which ends every token it had
#   remove   the account and its rights; everyone else's stay

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"

DO="$1" USER_NAME="$2" PERSON="${3:-}"
k8s_require || exit 1
ns=$(k8s_user_ns "$USER_NAME")
sa=$(k8s_person_sa "$PERSON")

# k8s_shared_policies_current: whether the cluster's policies cover every login of a user's area.
# Those applied before people had logins of their own (K8S-29) match aidc-user and aidc-mcp by name,
# so a person's would pass them all. Returns 1 when they do not, 2 when the cluster did not answer.
k8s_shared_policies_current() {
    local have
    # shellcheck disable=SC2046  # one policy name per word
    have=$(k8s_kubectl get validatingadmissionpolicy "$(k8s_user_volume_policy)" $(k8s_user_object_policies) \
        --ignore-not-found -o json --request-timeout=10s) || return 2
    printf '%s' "$have" | jq -es '[.[] | (.items // [.])[] | select(.kind == "ValidatingAdmissionPolicy")]
        | length == 5 and all(.[]; .spec.matchConditions | length == 1 and all(.[]; .expression | contains("endsWith") | not))' >/dev/null
}

list() {
    out=$(k8s_kubectl -n "$ns" get serviceaccount -l aidc/person -o json --request-timeout=10s) \
        || die "could not list the logins of ${USER_NAME}'s area (listing takes an admin)"
    printf '%s' "$out" | jq -r --arg u "$USER_NAME" 'if (.items | length) == 0 then "nobody has a login of their own to \($u)\u0027s area (aidc user creds \($u) --for <person>)"
        else .items | sort_by(.metadata.name)[] | "\(.metadata.labels["aidc/person"])\tsince \(.metadata.creationTimestamp)" end'
}

make() {
    # The policies first: one that does not match this login would narrow nothing it does.
    rc=0; k8s_shared_policies_current || rc=$?
    case "$rc" in
        0) ;;
        1)
            [ -z "$AIDC_K8S_INGRESS_DOMAIN" ] || k8s_valid_domain "$AIDC_K8S_INGRESS_DOMAIN" \
                || die "kubernetes.ingress.domain '${AIDC_K8S_INGRESS_DOMAIN}' is not a domain name; nothing was made"
            info "applying the shared policies: the cluster's do not cover people's own logins yet"
            k8s_render_user_shared | k8s_kubectl apply -f - >&2 || die "could not apply the shared policies (a login for a person takes an admin); nothing was made" ;;
        *) die "cannot read the cluster's admission policies (a login for a person takes an admin); nothing was made" ;;
    esac
    k8s_render_person_access "$USER_NAME" "$PERSON" | k8s_kubectl apply -f - >&2 \
        || die "could not make ${PERSON}'s login in ${ns} (is ${USER_NAME} added? aidc user add ${USER_NAME})"
    # A namespace granted before people had logins of their own names two accounts, not everyone's.
    nets=$(k8s_kubectl get rolebinding -A -l "aidc/user=${USER_NAME},aidc/grant=network" \
        -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' --request-timeout=10s) \
        || die "the cluster did not answer (the namespaces ${USER_NAME} may use); run this again"
    while read -r n; do
        [ -z "$n" ] || k8s_render_network_access "$USER_NAME" "$n" | k8s_kubectl apply -f - >&2 || die "could not let ${PERSON} use ${n}; run this again"
    done <<<"$nets"
}

remove() {
    have=$(k8s_kubectl -n "$ns" get serviceaccount "$sa" --ignore-not-found -o name --request-timeout=10s) \
        || die "the cluster did not answer (or removing takes an admin); nothing removed"
    # Each is asked for even when the account is gone: an earlier removal may have stopped half way.
    # The account first, which ends every token of it.
    k8s_kubectl -n "$ns" delete serviceaccount "$sa" --ignore-not-found --wait=true >&2 \
        && k8s_kubectl -n "$ns" delete rolebinding "$sa" --ignore-not-found >&2 \
        && k8s_kubectl -n "$ns" delete role "$sa" --ignore-not-found >&2 \
        && k8s_kubectl delete clusterrolebinding "$(k8s_person_crb "$USER_NAME" "$PERSON")" --ignore-not-found >&2 \
        || die "${PERSON}'s login to ${USER_NAME}'s area is not completely removed (see above); run this again"
    rm -f "$HOME/.config/aidc/users/${USER_NAME}.${PERSON}.kubeconfig"
    [ -n "$have" ] || die "${PERSON} has no login of their own to ${USER_NAME}'s area (aidc user creds ${USER_NAME} --list)"
    info "${PERSON}'s login to ${USER_NAME}'s area is removed; everyone else's still works"
    info "it does not take back what they could read there: if they were not to be trusted, also replace the MCP server's token (aidc mcp token rotate --user ${USER_NAME}), the shared login if they had it (aidc user creds ${USER_NAME} --revoke), and the GitHub and Claude logins the area holds"
}

case "$DO" in
    list|make|remove) "$DO" ;;
    remake)
        info "revoking every token of ${sa} in ${ns}: replacing the ServiceAccount"
        k8s_kubectl -n "$ns" delete serviceaccount "$sa" --ignore-not-found --wait=true >&2 \
            || die "could not delete ServiceAccount ${sa} in ${ns} (revoking takes an admin)"
        make ;;
    *) die "person-login.sh: unknown: ${DO}" ;;
esac
