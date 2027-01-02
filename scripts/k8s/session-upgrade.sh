#!/usr/bin/env bash
# aidc upgrade <name> [--yes] (a Kubernetes session): its proxy and dev pods onto this aidc
# version's images.
#
# As on Docker, the whole session moves (owner ruling 2026-12-03: one command makes a session
# current). The proxy Deployment first: its aidc images (squid, refresher, policy, audit, the
# names forwarder) are pointed at this version and it is rolled and waited for; its state (the
# taint flag, the names it serves) is on the session's state claim, so the new pod keeps it.
# Then the dev pod's StatefulSet is pointed at this version's dev-base image and rolled, so the
# pod is new even when the tag is the same (a forced rebuild keeps the tag; images are pulled
# every time). The proxy's settings are the ones the session was made with: only images move.
# The session home (Claude's conversation and login) and the user's disk are kept, and Claude
# resumes its conversation (--continue). A tainted session is refused: it is looked at, then
# killed, never refreshed. Then testament's newest release goes into the session when the
# config names its repo (lib/testament.sh).

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=net.sh
. "$AIDC_SCRIPTS/k8s/net.sh"
# shellcheck source=../lib/testament.sh
. "$AIDC_SCRIPTS/lib/testament.sh"

usage() {
    cat <<'USAGE'
aidc upgrade <name> [--yes]
aidc upgrade --all [--yes]            everything that is behind (aidc status shows what)
aidc upgrade git|mcp|broker|sync      one of aidc's own parts

Moves the session onto this aidc version's images: its proxy pod first (its state, taint flag
included, is kept), then its dev pod (run `aidc k8s build` first for a new version; `--force`
there for a new Claude Code or testament release under the same version). The session home and
your disk are kept; an in-flight Claude turn is interrupted, and Claude resumes the conversation
(--continue). A tainted session is refused. testament's newest release goes into the session
too, when your config names its repo.
USAGE
}
NAME="" YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --yes) YES=1; shift ;;
        -*) die "unknown flag: $1" ;;
        *) [ -z "$NAME" ] || die "unexpected positional argument: $1"; NAME="$1"; shift ;;
    esac
done
[ -n "$NAME" ] || { usage >&2; exit 2; }
validate_session_name "$NAME"
k8s_require || exit 1
k8s_is_git_session "$NAME" \
    && die "git is your git agent (the git container), not a session: aidc upgrade git is scripts/part-upgrade.sh"
ns=$(k8s_user_ns "$AIDC_K8S_USER")
k8s_require_session "$ns" "$NAME"
k8s_settle_storage "$ns" || die "nothing changed"
# A tainted session gets nothing new (SEC-06): it is looked at, then killed. Not knowing is never
# clean (k8s_session_taint).
taint=$(k8s_session_taint "$ns" "$NAME")
case "$taint" in
    no) ;;
    yes*) die "${NAME} is tainted: it gets nothing new (aidc status ${NAME} says why; aidc kill ${NAME}, then aidc create)" ;;
    *) die "cannot tell whether ${NAME} is tainted (${taint}); nothing changed" ;;
esac
pod="${NAME}-dev-0"
img="${AIDC_K8S_REGISTRY_PULL}/aidc/dev-base:${AIDC_VERSION_TAG}"
# The session's StatefulSet as manifests.sh rendered it: its dev container's image now, and
# every container and init container that runs dev-base (the dev container and those that copy
# from it), so all of them move together, whatever the manifest names them.
sts=$(k8s_get "$ns" statefulset "${NAME}-dev" -o json) \
    || die "cannot read session '${NAME}': the cluster did not answer (${sts})"
[ -n "$sts" ] || die "session '${NAME}' has no dev StatefulSet in ${ns}"
cur=$(printf '%s' "$sts" | jq -r '.spec.template.spec.containers[]? | select(.name == "dev") | .image' 2>/dev/null || true)
# The patch: those containers on the new image and a restartedAt stamp, in one change of the pod
# template (one revision, one new pod; the stamp makes it new under an unchanged tag). The dev
# container also gets AIDC_MESSAGES as a new session would (manifests.sh): Claude starts with the
# hooks and tools for messages when a service is set now.
patch=$(printf '%s' "$sts" | jq -c --arg img "$img" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg messages "$(aidc_messages_env)" '
    def devbase: [.[]? | select((.image // "") | test("/aidc/dev-base:")) | {name: .name, image: $img}];
    {spec: {template: {metadata: {annotations: {"kubectl.kubernetes.io/restartedAt": $at}},
        spec: {containers: (.spec.template.spec.containers | devbase
                    | map(if .name == "dev" then . + {env: [{name: "AIDC_MESSAGES", value: $messages}]} else . end)),
               initContainers: (.spec.template.spec.initContainers | devbase)}}}}
    | if (.spec.template.spec.initContainers | length) == 0 then del(.spec.template.spec.initContainers) else . end') \
    || die "cannot read session '${NAME}': its StatefulSet is not what aidc renders"
printf '%s' "$patch" | jq -e '[.spec.template.spec.containers[].name] | index("dev")' >/dev/null 2>&1 \
    || die "session '${NAME}' has no dev container on aidc's dev-base image: create it again (aidc kill ${NAME}; aidc create ${NAME})"
# The proxy Deployment the same way: every container and init container on one of aidc's proxy
# images moves to this version's tag in its own registry path, with a restartedAt stamp. A proxy
# made before a relayed name went through squid (owner ruling 2026-12-04) gets what that needs
# too, as manifests.sh renders it: the names container's two resolvers, and squid's resolver,
# relays file and the names folder. These are how this version works, not settings the session
# was made with: the resolvers' upstream is the one squid already had (AIDC_DNS_SERVERS, else
# Quad9).
proxy=$(k8s_get "$ns" deployment "${NAME}-proxy" -o json) \
    || die "cannot read ${NAME}'s proxy: the cluster did not answer (${proxy}); nothing changed"
[ -n "$proxy" ] || die "session '${NAME}' has no proxy in ${ns}: create it again (aidc kill ${NAME}; aidc create ${NAME})"
proxy_cur=$(printf '%s' "$proxy" | jq -r '[.spec.template.spec.containers[]? | select((.image // "") | test("/aidc/squid:")) | .image][0] // ""' 2>/dev/null || true)
proxy_dns=$(printf '%s' "$proxy" | jq -r '[.spec.template.spec.containers[]? | select(.name == "squid") | .env[]? | select(.name == "AIDC_DNS_SERVERS") | .value][0] // ""' 2>/dev/null || true)
proxy_cmds=$(k8s_proxy_commands "$NAME") && [ -n "$proxy_cmds" ] \
    || die "cannot work out the commands of ${NAME}'s proxy (jq failed); nothing changed"
proxy_patch=$(printf '%s' "$proxy" | jq -c --arg tag "$AIDC_VERSION_TAG" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson cmds "$proxy_cmds" --argjson senv "[${K8S_SQUID_RELAY_ENV}]" --argjson smount "${K8S_SQUID_NAMES_MOUNT}" \
    --arg up "$(aidc_names_upstream kubernetes "$proxy_dns")" '
    def aidc: [.[]? | select((.image // "") | test("/aidc/(squid|refresher|policy|audit|forwarder):"))
        | {name: .name, image: (.image | sub(":[^:/]+$"; ":" + $tag))}
        + (if $cmds[.name] then {command: $cmds[.name]} else {} end)
        + (if .name == "names" then {env: [{name: "AIDC_NAMES_SESSION", value: "1"}, {name: "AIDC_RESOLVER_UPSTREAM", value: $up}]}
           elif .name == "squid" then {env: $senv, volumeMounts: [$smount]} else {} end)];
    {spec: {template: {metadata: {annotations: {"kubectl.kubernetes.io/restartedAt": $at}},
        spec: {containers: (.spec.template.spec.containers | aidc),
               initContainers: (.spec.template.spec.initContainers | aidc)}}}}
    | if (.spec.template.spec.initContainers | length) == 0 then del(.spec.template.spec.initContainers) else . end') \
    || die "cannot read ${NAME}'s proxy: its Deployment is not what aidc renders"
printf '%s' "$proxy_patch" | jq -e '[.spec.template.spec.containers[].name] | length > 0' >/dev/null 2>&1 \
    || die "${NAME}'s proxy runs none of aidc's proxy images: create the session again (aidc kill ${NAME}; aidc create ${NAME})"

printf '\nThis replaces the proxy and dev pods of %s:\n' "$NAME" >&2
printf '  - the proxy first: the session has no network for the seconds it takes; its state (taint\n' >&2
printf '    flag, the names it serves) is kept, and its settings stay the ones it was made with\n' >&2
printf '  - an in-flight Claude turn is interrupted; Claude resumes the conversation (--continue)\n' >&2
printf '  - processes started in the dev pod and its inner Docker containers stop\n' >&2
printf '  - its inner Docker is made anew: its images and volumes are DELETED (a database kept in one:\n' >&2
printf '    dump it to the repo folder or the session home first)\n' >&2
printf '  - the session home, your disk and the audit trail are kept\n' >&2
printf '  current proxy: %s\n' "${proxy_cur:-unknown}" >&2
printf '  current image: %s\n  new image:     %s (pulled again)\n\n' "${cur:-unknown}" "$img" >&2
if [ "$YES" != 1 ]; then
    printf 'Proceed? [y/N] ' >&2
    REPLY=""
    read -r REPLY || true
    case "$REPLY" in y|Y) ;; *) info "aborted"; exit 0 ;; esac
fi

# Every image the session runs (the proxy's and dev-base, at this version) is pulled by a node
# before anything changes: the proxy is replaced outright (Recreate), so a missing image would
# leave the session with no proxy and no network (as create and every service start ask).
sel=$(k8s_node_selector) || exit 1
k8s_images_check "$ns" "$NAME" "$sel" || die "${NAME} is left as it is"

# The old pod's uid tells the new pod from it (the old one keeps its name and its ready line
# while it terminates): a read that fails stops here, before anything changes.
old=$(k8s_dev_pod_uid "$ns" "$NAME") \
    || die "cannot read ${NAME}'s dev pod in ${ns}: the cluster did not answer (${old}); nothing changed"
info "rolling ${NAME}'s proxy onto aidc ${AIDC_VERSION_TAG}"
k8s_kubectl -n "$ns" patch deployment "${NAME}-proxy" --type=strategic -p "$proxy_patch" </dev/null >/dev/null \
    || die "the cluster did not take the proxy's new images; nothing changed"
k8s_kubectl -n "$ns" rollout status "deployment/${NAME}-proxy" --timeout="${AIDC_K8S_READY_WAIT:-600}s" >/dev/null 2>&1 \
    || die "${NAME}'s proxy did not come back on aidc ${AIDC_VERSION_TAG}; its dev pod is left as it is (see: kubectl -n ${ns} describe pod -l aidc/session=${NAME},app=proxy)"
info "proxy of ${NAME} is on aidc ${AIDC_VERSION_TAG}"
# Its relays the same way: on this version's forwarder, with what reaching them through squid
# needs (net.sh), and their names written as this version's names container reads them.
k8s_relays_refresh "$ns" "$NAME" || die "${NAME}'s proxy is on aidc ${AIDC_VERSION_TAG}, but its relays could not be brought along (above): run aidc upgrade ${NAME} again"
k8s_kubectl -n "$ns" patch statefulset "${NAME}-dev" --type=strategic -p "$patch" </dev/null >/dev/null \
    || die "the cluster did not take the new image; the proxy is on aidc ${AIDC_VERSION_TAG}, the dev pod is left as it is: run aidc upgrade ${NAME} again"
info "rolling ${NAME}'s dev pod onto ${img}"
k8s_wait_dev_ready "$ns" "$NAME" "$old" "${AIDC_K8S_READY_WAIT:-600}" || exit 1
# The pod that said it was ready, read again with its uid: only a new pod's image is an answer.
now=$(k8s_get "$ns" pod "$pod" -o jsonpath='{.metadata.uid}|{.metadata.deletionTimestamp}|{.spec.containers[?(@.name=="dev")].image}') \
    || die "${NAME} came back, but its image cannot be read: the cluster did not answer (${now}); run aidc upgrade ${NAME} again"
IFS='|' read -r uid gone got <<<"$now" || true
{ [ -n "$uid" ] && [ "$uid" != "$old" ] && [ -z "$gone" ]; } \
    || die "${pod} was replaced again before its image could be read; run aidc upgrade ${NAME} again"
[ "$got" = "$img" ] || die "${pod} came back on ${got:-an unknown image}, not ${img}"
info "upgraded ${NAME} to ${img}"

# testament: a file into the dev pod, and a command in it as the session user.
testament_copy() { k8s_kubectl -n "$ns" exec -i "$pod" -c dev -- sh -c 'cat > "$1" && chown 1000:1000 "$1"' sh "$2" < "$1"; }
testament_exec() { k8s_kubectl -n "$ns" exec -i "$pod" -c dev -- sudo -u vscode -H env HOME=/home/vscode "$@"; }
aidc_testament_install testament_copy testament_exec
info "attach with: aidc attach ${NAME}"
