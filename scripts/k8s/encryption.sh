#!/usr/bin/env bash
# What the cluster can say about whether a user's storage is encrypted
# (docs/design-14-encrypted-storage.md). Reads only.
#
# A storage class shows it (EBS's own encryption) or an admin declares it, with the annotation
# aidc/encrypted: "true" on the class: ZFS volumes inherit it from their dataset, which only the
# node can see. The nodes' own disk, which holds a session's /tmp and what it installs, is
# declared the same way on each node. Only an admin can write either.

# shellcheck source=lib.sh
declare -F k8s_load_settings >/dev/null || . "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/k8s/lib.sh"
# shellcheck source=manifests.sh
declare -F k8s_node_selector >/dev/null || . "${AIDC_SCRIPTS}/k8s/manifests.sh"

K8S_ENC_ANNOTATION="aidc/encrypted"
# shellcheck disable=SC2034  # read by the scripts that source this
K8S_ENC_HOWTO="where a disk is encrypted and its storage class or node does not say so, a cluster admin declares it: kubectl annotate storageclass <class> ${K8S_ENC_ANNOTATION}=true, kubectl annotate node <node> ${K8S_ENC_ANNOTATION}=true"

# _k8s_enc_unread <what> <kubectl's error>: why it could not be read. A right that is missing is
# not a disk that is bare, and nothing an annotation mends.
_k8s_enc_unread() {
    case "$2" in
        *orbidden*) printf 'no right to read %s: an admin runs aidc user add %s again' "$1" "$AIDC_K8S_USER" ;;
        *) printf 'cannot read %s: %s' "$1" "$(printf '%s' "$2" | tail -n1)" ;;
    esac
}

# _k8s_enc_read <kubectl get arguments>: the answer's JSON; return 1 with kubectl's error instead.
# Its warnings stay out of the JSON, and an answer that is not JSON is an error, not an empty list.
_k8s_enc_read() {
    local out errf rc=0
    errf=$(mktemp) || { printf 'cannot make a temporary file'; return 1; }
    out=$(k8s_kubectl get "$@" -o json --request-timeout=10s 2>"$errf" </dev/null) || rc=1
    if [ "$rc" != 0 ]; then out=$(cat "$errf")
    elif ! printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1; then rc=1; out="kubectl's answer is not JSON"
    fi
    rm -f "$errf"
    printf '%s' "$out"
    return "$rc"
}

# k8s_enc_class <class> <created, of a claim there or "">: "<state> <why>".
k8s_enc_class() {
    local j
    j=$(_k8s_enc_read storageclass "$1") || { echo "unknown $(_k8s_enc_unread "storage class $1" "$j")"; return 0; }
    printf '%s' "$j" | jq -r --arg a "$K8S_ENC_ANNOTATION" --arg made "$2" '
        .metadata.name as $n
        | if $made != "" and $made < .metadata.creationTimestamp then
            "unknown made before storage class \($n) as it is now, so the class does not speak for it"
          elif .provisioner == "ebs.csi.aws.com" and ((.parameters // {}) | with_entries(.key |= ascii_downcase) | .encrypted) == "true" then
            "yes EBS encryption (storage class \($n))"
          elif .metadata.annotations[$a] == "true" then
            "yes declared by the cluster admin on storage class \($n)"
          else "unknown storage class \($n) does not say"
          end'
}

# k8s_enc_places <namespace>: "<what>|<state> <why>" (state "note": what stays outside it, said and
# not counted against it) for each place on the cluster that holds, or
# would hold, a repo's content: every claim manifests.sh renders but the registry's (images) and
# the two that hold only logins (git-cred, claude-accounts). test-k8s-repo.sh compares them.
k8s_enc_places() {
    local ns="$1" pvcs what claim class row have made nodes sel
    k8s_settle_storage "$ns" look 2>/dev/null || true   # the claims below say it when nothing answers
    pvcs=$(k8s_get "$ns" pvc -o json) || { echo "your disks|unknown the cluster did not answer (${pvcs})"; return 0; }
    [ -n "$pvcs" ] || pvcs='{"items":[]}'
    while IFS='|' read -r what claim class; do
        row=$(printf '%s' "$pvcs" | jq -r --arg c "$claim" '.items[] | select(.metadata.name == $c) | "\(.spec.storageClassName) \(.metadata.creationTimestamp)"')
        have="${row%% *}"; made="${row#* }"
        [ -n "$row" ] || made=""
        echo "${what}|$(k8s_enc_class "${have:-$class}" "$made")"
    done <<EOF_CLAIMS
your disk (repos, conversations)|disk|${AIDC_K8S_STORAGE_CLASS}
Claude's own files|${K8S_CLAUDE_CONFIG_CLAIM}|${AIDC_K8S_SESSION_STORAGE_CLASS}
the git container's copies|git-run|${AIDC_K8S_SESSION_STORAGE_CLASS}
the git container's home|git-home|${AIDC_K8S_STORAGE_CLASS}
copies of conversations|${K8S_TRANSCRIPTS_CLAIM}|${AIDC_K8S_SESSION_STORAGE_CLASS}
the MCP server's records|${K8S_MCP_STATE_CLAIM}|${AIDC_K8S_STORAGE_CLASS}
the sync database|${K8S_SYNC_CLAIM}|${AIDC_K8S_STORAGE_CLASS}
a new session's home|-|${AIDC_K8S_SESSION_STORAGE_CLASS}
a new session's audit records|-|${AIDC_K8S_STORAGE_CLASS}
EOF_CLAIMS
    # On storage of the user's own, that is where their pods' temporary files are (k8s_scratch).
    [ "${AIDC_K8S_OWN_STORAGE:-}" != true ] \
        || echo "a session's temporary files and inner Docker|$(k8s_enc_class "$AIDC_K8S_SESSION_STORAGE_CLASS" "")"
    # The nodes a session can land on, by the configured selector and the runtime class's.
    sel=$(k8s_node_selector 2>/dev/null) || { echo "the nodes' own disk (/tmp)|unknown cannot tell which nodes sessions land on"; return 0; }
    sel=$(printf '%s' "$sel" | jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
    nodes=$(_k8s_enc_read nodes ${sel:+-l "$sel"}) \
        || { echo "the nodes' own disk (/tmp)|unknown $(_k8s_enc_unread "the nodes" "$nodes")"; return 0; }
    printf '%s' "$nodes" | jq -r --arg a "$K8S_ENC_ANNOTATION" --arg own "${AIDC_K8S_OWN_STORAGE:-}" '
        [.items[] | select(.metadata.annotations[$a] != "true") | .metadata.name] as $bare
        | "the nodes\u0027 own disk\(if $own == "true" then "" else " (/tmp)" end)|" + (if (.items | length) == 0 then "unknown no node matches"
            elif ($bare | length) == 0 then "yes declared by the cluster admin on each node"
            elif $own == "true" then "note has what a session installs or writes outside your folders and /tmp (/usr, /etc, /opt), the addresses it asked for, and what its containers print"
            else "unknown \($bare | join(", ")): not declared" end)'
}

# k8s_enc_refusals <namespace>: the places above not shown to be encrypted, one a line.
k8s_enc_refusals() {
    k8s_enc_places "$1" | awk -F'|' '$2 !~ /^(yes|note) / { sub(/^[a-z]+ /, "", $2); print "  " $1 ": " $2 }'
}

# k8s_enc_check <who asks or ""> <namespace> <git pod> <owner/name or "">: refuse (return 1, having
# said why) when encryption is asked for and not shown. The repo is asked, at GitHub, only when it
# matters: with every place encrypted there is nothing to refuse. No answer is a refusal.
k8s_enc_check() {
    local who="$1" ns="$2" pod="$3" slug="$4" bare ans
    bare=$(k8s_enc_refusals "$ns")
    [ -n "$bare" ] || return 0
    if [ -z "$who" ] && [ -n "$slug" ]; then
        ans=$(k8s_kubectl -n "$ns" exec "$pod" -c git -- gitctl requires-encryption "$slug" </dev/null 2>&1) || true
        case "$ans" in
            no) return 0 ;;
            yes) who="$slug" ;;
            # One that wants its copy of the repo first cannot say for a repo being added.
            *"not a gitctl verb"*|*"is not one of the user's repos"*) err "your git container is older than this aidc and cannot say whether ${slug} requires encrypted storage: run aidc upgrade git, then this again"; return 1 ;;
            *) err "cannot tell whether ${slug} requires encrypted storage: ${ans#gitctl: refused: }"; return 1 ;;
        esac
    fi
    [ -n "$who" ] || return 0
    err "${who} requires encrypted storage (require_encryption), and on the cluster these are not shown to be encrypted:"
    printf '%s\n' "$bare" >&2
    err "$K8S_ENC_HOWTO"
    return 1
}
