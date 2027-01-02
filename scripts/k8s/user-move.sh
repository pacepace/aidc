#!/usr/bin/env bash
# aidc user move <name>: an admin moves what an aidc user has on the cluster onto their encrypted
# storage (aidc user add --encrypted, then the user's aidc storage setup --cluster; SEC-12).
#
# Existing data cannot be encrypted in place. With the user's workloads stopped, every volume is
# copied to a new one on their storage and compared, and the new one then takes the old one's claim
# name, so nothing else changes. The old volumes are kept, unencrypted, until --delete-old.
#
# Stopped anywhere, it loses nothing and is run again: what is left to do is read from the cluster.
#   the old volume    label aidc/moved-from=<namespace>, policy Retain, before anything else
#   the copy          claim <claim>-enc
#   compared          annotation aidc/claim on the new volume: the claim that is to have it
# A copy whose claim is still the old one is made again: the user may have worked in between.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"

usage() {
    cat <<'EOT'
aidc user move <name> [--yes]
aidc user move <name> --delete-old [--yes]

Moves what <name> has on the cluster onto their encrypted storage. It stops their sessions, git
container and MCP server while it copies and compares, and starts them again; Claude resumes each
conversation. The images and volumes of a session's own Docker are deleted. The old volumes stay on
the unencrypted disk until --delete-old.
EOT
}
USER_NAME="" YES=0 DELETE_OLD=0
for a in "$@"; do
    case "$a" in
        -h|--help) usage; exit 0 ;;
        --yes) YES=1 ;;
        --delete-old) DELETE_OLD=1 ;;
        -*) die "aidc user move: unknown option ${a}" ;;
        *) [ -z "$USER_NAME" ] || die "one user at a time (got: ${USER_NAME} ${a})"; USER_NAME="$a" ;;
    esac
done
[ -n "$USER_NAME" ] || { usage >&2; exit 2; }
k8s_valid_label "$USER_NAME" || die "user name must be lowercase letters, digits and dashes (got: ${USER_NAME})"
k8s_as_admin
k8s_require || exit 1
# shellcheck disable=SC2034  # read by the libraries
AIDC_K8S_USER="$USER_NAME"
ns=$(k8s_user_ns "$USER_NAME")
KEPT_CLASS=$(k8s_user_storage_class "$USER_NAME") SESSION_CLASS=$(k8s_user_session_class "$USER_NAME")
STOPPED=aidc/stopped-for-move
FROM=aidc/moved-from TO=aidc/moving-to CLAIM=aidc/claim
WAIT="${AIDC_K8S_MOVE_WAIT:-300s}"

confirm() { # <question>
    [ "$YES" = 0 ] || return 0
    [ -t 0 ] || die "nothing done: --yes says yes"
    local a; printf '%s Type yes: ' "$1" >&2; read -r a || a=""; [ "$a" = yes ] || die "nothing done"
}
pv_json() { k8s_kubectl get pv -o json --request-timeout=20s; }
# apply without the cluster's schema, whose download can take a minute while the user waits.
make() { k8s_kubectl -n "$ns" create --validate=false -f - >/dev/null; }

if [ "$DELETE_OLD" = 1 ]; then
    all=$(pv_json) || die "the cluster did not answer; nothing deleted"
    old=$(printf '%s' "$all" | jq -r --arg f "$FROM" --arg ns "$ns" '.items[] | select(.metadata.labels[$f] == $ns)
        | "\(.metadata.name)\t\(.status.phase)\t\(.spec.claimRef.name // "?")\t\(.spec.capacity.storage // "?")"')
    [ -n "$old" ] || { info "no old volumes of ${USER_NAME}'s are left"; exit 0; }
    # One that is still a claim's is the only copy there is.
    bound=$(printf '%s\n' "$old" | awk -F'\t' '$2 == "Bound" { print $3 }')
    [ -z "$bound" ] || die "the move is not finished ($(printf '%s' "$bound" | paste -sd' ' -) still on the old volume): run aidc user move ${USER_NAME} first; nothing deleted"
    printf "%s's old volumes, unencrypted, whose contents were copied and compared:\n" "$USER_NAME" >&2
    printf '%s\n' "$old" | awk -F'\t' '{ printf "  %s (%s)\n", $3, $1 }' >&2
    confirm "Delete them and what they hold?"
    rc=0
    while IFS=$'\t' read -r pv _; do
        k8s_kubectl patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null || rc=1
    done <<<"$old"
    while IFS=$'\t' read -r pv _ claim _; do
        k8s_kubectl wait --for=delete "pv/${pv}" --timeout="$WAIT" >/dev/null 2>&1 || { err "${claim}'s old volume is still there: kubectl describe pv ${pv}"; rc=1; }
    done <<<"$old"
    [ "$rc" = 0 ] || die "not all of them are deleted; run this again"
    info "deleted. What they held stays on that disk, unreadable to anyone but someone holding the disk itself, until it is written over"
    exit 0
fi

enc=$(k8s_kubectl get namespace "$ns" --ignore-not-found -o 'jsonpath={.metadata.labels.aidc/encrypted}' --request-timeout=10s) || die "the cluster did not answer; nothing done"
[ -n "$enc" ] || die "${USER_NAME} has no encrypted storage: aidc user add ${USER_NAME} --encrypted first"
k8s_storage_open "$ns" || die "nothing done: ${USER_NAME} does that first"
for verb in "patch persistentvolumes" "patch namespaces"; do
    # shellcheck disable=SC2086  # a verb and a resource
    k8s_kubectl auth can-i $verb >/dev/null 2>&1 || die "this needs a cluster admin's login (kubernetes.admin_kubeconfig): not allowed to ${verb}"
done
sel=$(k8s_node_selector) || exit 1

# finish <new volume>: gives it the claim it is for. Every step holds when done before.
finish() {
    local pv="$1" claim name have policy
    claim=$(k8s_kubectl get pv "$pv" -o json | jq -r --arg a "$CLAIM" '.metadata.annotations[$a] // ""') || return 1
    name=$(printf '%s' "$claim" | jq -r .metadata.name) && [ -n "$name" ] || return 1
    k8s_kubectl patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null || return 1
    have=$(k8s_get "$ns" pvc "$name" -o 'jsonpath={.spec.volumeName}') || return 1
    if [ "$have" != "$pv" ]; then
        k8s_kubectl -n "$ns" delete pvc "$name" "${name}-enc" --ignore-not-found --wait=true --timeout="$WAIT" >/dev/null || return 1
        # Kept for the claim by its name, so that no other claim is given it meanwhile.
        k8s_kubectl patch pv "$pv" --type=json -p "$(jq -nc --arg ns "$ns" --arg n "$name" '[{op: "replace", path: "/spec/claimRef",
            value: {apiVersion: "v1", kind: "PersistentVolumeClaim", namespace: $ns, name: $n}}]')" >/dev/null || return 1
        printf '%s' "$claim" | jq --arg v "$pv" '.spec.volumeName = $v' | make || return 1
    fi
    k8s_kubectl -n "$ns" wait --for=jsonpath='{.status.phase}'=Bound "pvc/${name}" --timeout="$WAIT" >/dev/null || return 1
    policy=Retain; [ "$(printf '%s' "$claim" | jq -r .spec.storageClassName)" = "$KEPT_CLASS" ] || policy=Delete
    k8s_kubectl patch pv "$pv" --type=merge -p "$(jq -nc --arg p "$policy" --arg t "$TO" --arg a "$CLAIM" \
        '{metadata: {labels: {($t): null}, annotations: {($a): null}}, spec: {persistentVolumeReclaimPolicy: $p}}')" >/dev/null || return 1
}

# new_claim <claim>: the claim its copy is made in, <claim>-enc.
new_claim() { printf '%s' "$1" | jq '.metadata.name += "-enc" | .metadata.labels = {"app.kubernetes.io/managed-by": "aidc"} | .metadata.annotations = {}' | make; }

# grown <volume> <size>: waits until it has at least that. In bytes: the cluster may write the same
# size another way.
grown() {
    local have want n=0
    want=$(aidc_bytes "$2") || return 0   # not read here: the copy looks at the room itself
    while have=$(k8s_kubectl get pv "$1" -o 'jsonpath={.spec.capacity.storage}' 2>/dev/null) || have=""; do
        have=$(aidc_bytes "$have") && [ "$have" -ge "$want" ] && return 0
        n=$((n + 1)); [ "$n" -lt "${AIDC_K8S_MOVE_GROW:-150}" ] || return 1
        sleep "${AIDC_K8S_MOVE_POLL:-2}"
    done
}

# remake <stand-in> <claim>: the claim a stand-in was kept for, which then goes.
remake() {
    local name; name=$(printf '%s' "$2" | jq -r .metadata.name)
    [ -n "$(k8s_get "$ns" pvc "$name" -o name)" ] || printf '%s' "$2" | make || return 1
    k8s_kubectl -n "$ns" delete pvc "$1" --ignore-not-found --wait=true --timeout="$WAIT" >/dev/null
}

# survey: CLAIMS, the user's claims that are not on their own storage: "name<tab>volume<tab>phase<tab>new class".
# A class that deletes its volumes with their claims is one for what goes with a session.
survey() {
    local pvcs classes
    pvcs=$(k8s_kubectl -n "$ns" get pvc -o json --request-timeout=20s) && classes=$(k8s_kubectl get storageclass -o json --request-timeout=20s) \
        && PVCS="$pvcs" || die "the cluster did not answer; run this again"
    CLAIMS=$(jq -rn --argjson p "$pvcs" --argjson c "$classes" --arg k "$KEPT_CLASS" --arg s "$SESSION_CLASS" '
        ($c.items | map({key: .metadata.name, value: (.reclaimPolicy // "Delete")}) | from_entries) as $policy
        | $p.items[] | select(.spec.storageClassName != $k and .spec.storageClassName != $s)
        | [.metadata.name, (.spec.volumeName // "-"), .status.phase, (if $policy[.spec.storageClassName] == "Delete" then $s else $k end)] | @tsv')
}
survey
all=$(pv_json) || die "the cluster did not answer; nothing done"
half=$(printf '%s' "$all" | jq -r --arg t "$TO" --arg ns "$ns" '.items[] | select(.metadata.labels[$t] == $ns) | .metadata.name')
standins=$(printf '%s' "$PVCS" | jq -c --arg a "$CLAIM" '.items[] | select(.metadata.annotations[$a]?) | {n: .metadata.name, w: .metadata.annotations[$a]}')

if [ -z "$CLAIMS$half$standins" ]; then
    info "everything of ${USER_NAME}'s is already on their encrypted storage"
    # Unless a move stopped before its last steps, there is nothing left to do.
    if [ "$enc" = true ]; then k8s_start_workloads "$ns" "$STOPPED"; exit 0; fi
else
    if [ -n "$CLAIMS" ]; then
        printf "These volumes of %s's are copied onto their encrypted storage:\n" "$USER_NAME" >&2
        printf '%s\n' "$CLAIMS" | cut -f1 | sed 's/^/  /' >&2
    fi
    running=$(_k8s_workloads "$ns" | jq -r '[.items[] | select((.spec.replicas // 1) > 0) | .metadata.name] | join(" ")') || die "the cluster did not answer; nothing done"
    printf 'Stopped until it is done, some minutes: %s\n' "${running:-nothing is running}" >&2
    printf '%s\n' "$K8S_INNER_DOCKER_GOES" >&2
    confirm "Work Claude is in the middle of is cut off. Move them now?"
fi

moving=$(printf '%s\n' "$CLAIMS" | awk -F'\t' '$3 == "Bound"')
if [ -n "$CLAIMS" ]; then
    # Before anything stops: the old volumes outlive their claims from here on, whatever happens.
    while IFS=$'\t' read -r name pv _; do
        [ -n "$name" ] || continue
        k8s_kubectl patch pv "$pv" --type=merge -p "{\"metadata\":{\"labels\":{\"${FROM}\":\"${ns}\"}},\"spec\":{\"persistentVolumeReclaimPolicy\":\"Retain\"}}" >/dev/null \
            || die "could not make sure that ${name}'s volume is kept; nothing done"
    done <<<"$moving"
fi

STAGE=copy
exec 4>&2
# shellcheck disable=SC2329  # run by the trap
ended() {
    local rc=$?
    trap - EXIT
    exec 2>&4   # interrupted in a call whose messages go nowhere, this one's must not
    [ "$rc" != 0 ] || return 0
    if [ "$STAGE" = copy ]; then
        k8s_kubectl -n "$ns" delete pod storage-move --ignore-not-found --wait=false >/dev/null 2>&1 || true
        k8s_start_workloads "$ns" "$STOPPED" || true
        err "not moved: everything is as it was and started again; aidc user move ${USER_NAME} begins again"
    else err "the move is not finished and ${USER_NAME}'s work stays stopped; nothing is lost: run aidc user move ${USER_NAME} again"; fi
    exit "$rc"
}
[ -z "$half" ] || STAGE=swap
trap ended EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
info "stopping what uses them"
k8s_stop_workloads "$ns" "$STOPPED"
k8s_kubectl -n "$ns" delete pod storage-move --ignore-not-found --wait=true >/dev/null 2>&1 || true
left=$(k8s_kubectl -n "$ns" get pods -o json --request-timeout=20s | jq -r '[.items[] | select(.status.phase != "Succeeded" and .status.phase != "Failed") | .metadata.name] | join(" ")') \
    || die "the cluster did not answer"
[ -z "$left" ] || die "these did not stop: ${left}"

# A move that stopped half way: a volume whose claim is gone or its own is finished; one whose claim
# is still the old volume's is copied again below.
for pv in $half; do
    name=$(printf '%s' "$all" | jq -r --arg v "$pv" --arg a "$CLAIM" '.items[] | select(.metadata.name == $v) | .metadata.annotations[$a] // "" | fromjson | .metadata.name')
    if printf '%s\n' "$moving" | cut -f1 | grep -xF -- "$name" >/dev/null; then
        k8s_kubectl patch pv "$pv" --type=merge -p "{\"metadata\":{\"labels\":{\"${TO}\":null},\"annotations\":{\"${CLAIM}\":null}}}" >/dev/null || die "the cluster did not take it"
    else finish "$pv" || die "could not give ${name} its new volume"; fi
done

while read -r p; do
    [ -n "$p" ] || continue
    name=$(printf '%s' "$p" | jq -r '.w | fromjson | .metadata.name')
    # Its old claim still there: made again below.
    printf '%s\n' "$CLAIMS" | cut -f1 | grep -xF -- "$name" >/dev/null || remake "$(printf '%s' "$p" | jq -r .n)" "$(printf '%s' "$p" | jq -r .w)" || die "could not make ${name} again on the new storage"
done <<<"$standins"

if [ -n "$CLAIMS" ]; then
    # The new claims, and one pod with every pair: it binds them where the old ones are.
    pairs="[]" i=0
    while IFS=$'\t' read -r name _ phase class; do
        [ -n "$name" ] || continue
        want=$(printf '%s' "$PVCS" | jq -c --arg n "$name" --arg c "$class" '.items[] | select(.metadata.name == $n)
            | {apiVersion: "v1", kind: "PersistentVolumeClaim", metadata: {name: $n, labels: (.metadata.labels // {}),
                annotations: ((.metadata.annotations // {}) | with_entries(select(.key | test("^(pv\\.kubernetes\\.io|volume\\.(beta\\.)?kubernetes\\.io|kubectl\\.kubernetes\\.io)/") | not)))},
               spec: {storageClassName: $c, accessModes: .spec.accessModes, resources: .spec.resources}}')
        if [ "$phase" != Bound ]; then
            # Never used, so it holds nothing: only its class changes. A stand-in keeps what it is to
            # be, so that stopping between the two does not lose it.
            [ -n "$(k8s_get "$ns" pvc "${name}-enc" -o name)" ] \
                || printf '%s' "$want" | jq --arg a "$CLAIM" '. as $w | .metadata.name += "-enc" | .metadata.labels = {"app.kubernetes.io/managed-by": "aidc"} | .metadata.annotations = {($a): ($w | tojson)}' | make \
                || die "could not make ${name} again on the new storage"
            k8s_kubectl -n "$ns" delete pvc "$name" --wait=true --timeout="$WAIT" >/dev/null || die "could not make ${name} again on the new storage"
            remake "${name}-enc" "$want" || die "could not make ${name} again on the new storage"
            continue
        fi
        if [ -z "$(k8s_get "$ns" pvc "${name}-enc" -o name)" ]; then
            new_claim "$want" || die "could not make the new volume for ${name}"
        else
            # Left by a move that stopped: the old one may have been given more room since.
            size=$(printf '%s' "$want" | jq -r '.spec.resources.requests.storage')
            have=$(k8s_get "$ns" pvc "${name}-enc" -o 'jsonpath={.status.phase}|{.spec.resources.requests.storage}|{.spec.volumeName}') || die "the cluster did not answer"
            IFS='|' read -r phase have pv <<<"$have"
            if [ "$have" = "$size" ]; then :
            elif [ "$phase" != Bound ]; then
                # Never bound, so it holds nothing, and the cluster resizes only one that is.
                k8s_kubectl -n "$ns" delete pvc "${name}-enc" --wait=true --timeout="$WAIT" >/dev/null && new_claim "$want" || die "could not make the new volume for ${name}"
            elif hb=$(aidc_bytes "$have") && wb=$(aidc_bytes "$size") && [ "$hb" -gt "$wb" ]; then :   # larger, by hand: it fits
            else
                k8s_kubectl -n "$ns" patch pvc "${name}-enc" --type=merge -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"${size}\"}}}}" >/dev/null \
                    || die "could not give the new volume for ${name} the ${size} of the old one"
                # Not mounted before it has the room, or the copy finds it small still.
                grown "$pv" "$size" || die "the new volume for ${name} did not grow to ${size}"
            fi
        fi
        pairs=$(printf '%s' "$pairs" | jq -c --arg n "$name" --arg i "$i" --argjson w "$want" '. + [{name: $n, i: $i, want: $w}]')
        i=$((i + 1))
    done <<<"$CLAIMS"
    if [ "$pairs" != "[]" ]; then
        jq -n --argjson p "$pairs" --argjson sel "$sel" --argjson tol "$AIDC_K8S_TOLERATIONS" --arg img "${AIDC_K8S_REGISTRY_PULL}/aidc/storage:${AIDC_VERSION_TAG}" '
            {apiVersion: "v1", kind: "Pod", metadata: {name: "storage-move", labels: {"app.kubernetes.io/managed-by": "aidc", app: "storage-move"}},
             spec: {restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false, nodeSelector: $sel, tolerations: $tol,
                containers: [{name: "copy", image: $img, imagePullPolicy: "Always", command: ["/usr/local/bin/aidc-copy-claims", "/m"],
                    volumeMounts: ($p | map({name: "old-\(.i)", mountPath: "/m/old/\(.name)", readOnly: true}, {name: "new-\(.i)", mountPath: "/m/new/\(.name)"}))}],
                volumes: ($p | map({name: "old-\(.i)", persistentVolumeClaim: {claimName: .name}}, {name: "new-\(.i)", persistentVolumeClaim: {claimName: "\(.name)-enc"}}))}}' \
            | make || die "could not start the copy"
        info "copying and comparing"
        phase=""
        while :; do
            phase=$(k8s_get "$ns" pod storage-move -o 'jsonpath={.status.phase}') || phase=""
            case "$phase" in Succeeded|Failed) break ;; esac
            waited=$((${waited:-0} + 1))
            # Not started after ten minutes, it will not; once it runs it takes what the data takes.
            [ "$phase" = Running ] || [ "$waited" -lt "${AIDC_K8S_MOVE_START:-300}" ] || die "the copy did not start: kubectl -n ${ns} describe pod storage-move"
            sleep "${AIDC_K8S_MOVE_POLL:-2}"
        done
        k8s_kubectl -n "$ns" logs storage-move >&2 || true
        [ "$phase" = Succeeded ] || die "the copy failed (above)"
        k8s_kubectl -n "$ns" delete pod storage-move --wait=true >/dev/null || die "could not remove the copying pod"

        # From here the copies are what counts: each new volume is told whose it is, then swapped in.
        STAGE=swap
        news=""
        while read -r p; do
            name=$(printf '%s' "$p" | jq -r .name)
            pv=$(k8s_get "$ns" pvc "${name}-enc" -o 'jsonpath={.spec.volumeName}') && [ -n "$pv" ] || die "cannot read ${name}'s new volume"
            k8s_kubectl patch pv "$pv" --type=merge -p "$(jq -nc --arg t "$TO" --arg ns "$ns" --arg a "$CLAIM" --argjson p "$p" \
                '{metadata: {labels: {($t): $ns}, annotations: {($a): ($p.want | tojson)}}, spec: {persistentVolumeReclaimPolicy: "Retain"}}')" >/dev/null || die "the cluster did not take it"
            news="${news} ${pv}"
        done <<<"$(printf '%s' "$pairs" | jq -c '.[]')"
        for pv in $news; do finish "$pv" || die "could not swap a volume (${pv})"; done
    fi
    survey
    [ -z "$CLAIMS" ] || die "made meanwhile, and not moved yet: $(printf '%s\n' "$CLAIMS" | cut -f1 | paste -sd' ' -)"
fi
STAGE=swap

# Their pods made before have their temporary files on the node's disk: they get what new ones have.
# shellcheck disable=SC2034  # read by k8s_scratch
AIDC_K8S_OWN_STORAGE=true AIDC_K8S_STORAGE_CLASS="$KEPT_CLASS" AIDC_K8S_SESSION_STORAGE_CLASS="$SESSION_CLASS"
load=$(_k8s_workloads "$ns") || die "the cluster did not answer"
while IFS=$'\t' read -r kind name main img; do
    [ -n "$kind" ] || continue
    k8s_scratch "$main" "$img"
    k8s_kubectl -n "$ns" patch "$kind" "$name" --type=strategic -p "$SCRATCH_PATCH" >/dev/null || die "could not put ${name}'s temporary files on the new storage"
done <<<"$(printf '%s' "$load" | jq -r '.items[] | . as $w | .spec.template.spec | select(any(.volumes[]?; .name == "scratch") | not)
    | .containers[] | select(.name == "dev" or .name == "git") | [($w.kind | ascii_downcase), $w.metadata.name, .name, .image] | @tsv')"
while read -r p; do
    [ -n "$p" ] || continue
    k8s_kubectl -n "$ns" patch deployment "$(printf '%s' "$p" | jq -r .n)" --type=strategic -p "$(printf '%s' "$p" | jq -c .p)" >/dev/null || die "could not put a service's temporary files in memory"
done <<<"$(printf '%s' "$load" | jq -c '.items[] | select(.kind == "Deployment" and (.metadata.labels.app // "") != "proxy")
    | {n: .metadata.name, v: [.spec.template.spec.volumes[]? | select((.name == "tmp" or .name == "home") and .emptyDir and .emptyDir.medium != "Memory") | {name, emptyDir: {medium: "Memory"}}]}
    | select(.v != []) | {n, p: {spec: {template: {spec: {volumes: .v}}}}}')"
# From now on the cluster refuses a claim of theirs anywhere else.
k8s_kubectl label namespace "$ns" aidc/encrypted=true --overwrite >/dev/null || die "could not mark ${ns} as encrypted"
k8s_start_workloads "$ns" "$STOPPED" || die "all is moved; not everything could be started: run this again"
trap - EXIT
info "${USER_NAME}'s storage on the cluster is encrypted, and what was stopped is starting (aidc list)"
old=$(pv_json | jq -r --arg f "$FROM" --arg ns "$ns" '[.items[] | select(.metadata.labels[$f] == $ns)] | length') || old=""
[ "$old" = 0 ] || info "their ${old:+${old} }old volumes are still there, unencrypted: once all is well, aidc user move ${USER_NAME} --delete-old"
