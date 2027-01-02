#!/usr/bin/env bash
# aidc git start: the configured user's git container (its home claim, egress policy and
# Deployment) in their namespace. Idempotent: `kubectl apply` leaves what is already right
# alone, and the home claim, which holds the user's secrets, is never recreated.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=manifests.sh
. "$AIDC_SCRIPTS/k8s/manifests.sh"
# shellcheck source=broker.sh
. "$AIDC_SCRIPTS/k8s/broker.sh"

case "${1:-}" in
    -h|--help) exec bash "$AIDC_SCRIPTS/cmd-git.sh" --help ;;
esac
[ $# -eq 0 ] || die "aidc git start takes no arguments (got: $*); the user is kubernetes.user"
k8s_require || exit 1
# The git user's home is /home/git; a user named git would have their disk mounted over it.
[ "$AIDC_K8S_USER" != "git" ] || die "kubernetes.user 'git' clashes with the git container's own home (/home/git)"

ns=$(k8s_user_ns "$AIDC_K8S_USER")
# First: an encrypted user's disk is made by their own aidc storage setup --cluster.
k8s_settle_storage "$ns" || exit 1
# The disk comes from `aidc user add`; a cluster that does not answer is not "no disk" (k8s_get
# keeps kubectl's messages out of the phase, too).
phase=$(k8s_get "$ns" pvc disk -o jsonpath='{.status.phase}') \
    || die "cannot read ${AIDC_K8S_USER}'s disk in ${ns}: the cluster did not answer: ${phase}"
[ "$phase" = "Bound" ] || die "${AIDC_K8S_USER} has no disk in ${ns}${phase:+ (it is ${phase})}: run \`aidc user add ${AIDC_K8S_USER}\` first"

k8s_settings_ready "$ns" "aidc git start" || exit 1
sel=$(k8s_node_selector) || exit 1
# The list of added repos the pod mounts (lib.sh, k8s_git_repos_*): made empty when there is none,
# never rewritten here (it is aidc repo add|remove's).
k8s_git_repos_read "$ns" || exit 1
if [ -z "$K8S_GIT_REPOS_RV" ]; then
    k8s_git_repos_write "$ns" "" || die "could not make the list of added repos in ${ns}"
fi
info "applying ${AIDC_K8S_USER}'s git container in ${ns}"
# The agent's transcripts and hook events reach the user's MCP server through the mirror claim.
k8s_ensure_transcripts "$ns" || exit 1
# Its Claude config dir is its folder of claude-config, where the account broker writes its
# credentials (made now when a broker runs, so the agent's Claude starts logged in).
k8s_claude_session_ready "$ns" "$K8S_GIT_SESSION" || exit 1
# Never moved onto an image the cluster cannot pull: a running git container would stop serving.
k8s_images_check "$ns" "$K8S_GIT_SESSION" "$sel" gitctl || die "your git container is left as it is"
# git-home's size: the larger of the default and what it is now (a claim is never shrunk). A
# smaller one grows to the default where its storage class allows it, else stays, said once.
have=$(k8s_get "$ns" pvc git-home -o 'jsonpath={.spec.resources.requests.storage}') \
    || die "cannot read your git container's home in ${ns}: the cluster did not answer (${have})"
K8S_GIT_HOME_SIZE="$K8S_GIT_HOME_DEFAULT"
if [ -n "$have" ] && [ "$(k8s_get "$ns" pvc git-home -o 'jsonpath={.status.phase}')" = Pending ]; then
    K8S_GIT_HOME_SIZE="$have"   # not bound yet: the cluster resizes only one that is; a later start does
elif [ -n "$have" ] && hb=$(aidc_bytes "$have") && db=$(aidc_bytes "$K8S_GIT_HOME_DEFAULT"); then
    if [ "$hb" -ge "$db" ]; then
        K8S_GIT_HOME_SIZE="$have"
    elif [ "$(k8s_kubectl get storageclass "$AIDC_K8S_STORAGE_CLASS" -o 'jsonpath={.allowVolumeExpansion}' 2>/dev/null)" = true ]; then
        info "your git container's home grows from ${have} to ${K8S_GIT_HOME_DEFAULT} (its Claude Code keeps its last versions there)"
    else
        K8S_GIT_HOME_SIZE="$have"
        info "warning: your git container's home is ${have}, and its storage class (${AIDC_K8S_STORAGE_CLASS}) cannot grow it to ${K8S_GIT_HOME_DEFAULT}: Claude Code's updates may fill it"
    fi
fi
export K8S_GIT_HOME_SIZE
while IFS= read -r note; do [ -z "$note" ] || info "note: ${note}"; done < <(aidc_git_synced_notes)
# What the settings in force give a repo and these would take away is said, never silent: they may
# have been applied from another machine, whose config has it.
in_force=$(k8s_get "$ns" configmap git-settings -o 'jsonpath={.data.settings}') \
    || die "cannot read the git settings in force in ${ns}, so not whether this start would take a repo's away: the cluster did not answer (${in_force}); nothing changed"
while IFS= read -r note; do [ -z "$note" ] || info "WARNING: ${note}"; done \
    < <(aidc_git_settings_lost "$in_force" "$(printf 'admin_merge=%s\nrepo_modes=%s' "$AIDC_K8S_GIT_ADMIN_MERGE" "$AIDC_K8S_GIT_REPO_MODES")")
applied=$(k8s_render_git "$sel" | k8s_kubectl apply -f -) || die "could not apply the git container"
printf '%s\n' "$applied" >&2
# The image tag is aidc's version, so `aidc k8s build --force` replaces the image under the same
# tag and an unchanged Deployment would keep running the old one. Setup restarts it then: the
# pod pulls the image again (imagePullPolicy Always). Always, not only when the registry's
# digest differs: the registry is reachable from the cluster, not from here, and setup is run
# rarely and on purpose. A request running then is reported to its session as interrupted.
if printf '%s\n' "$applied" | grep '^deployment.apps/git unchanged' >/dev/null; then
    info "restarting it, so it runs the image now in the registry"
    k8s_kubectl -n "$ns" rollout restart deployment/git >&2 || die "could not restart the git container"
fi
info "waiting for it to be ready"
if ! k8s_kubectl -n "$ns" rollout status deployment/git --timeout=300s >&2; then
    die "the git container did not become ready; see: kubectl -n ${ns} describe pod -l app=git (is aidc/gitctl built? aidc k8s build --only gitctl)"
fi
# The request folder sessions hand pull requests to, made (or checked) on the user's disk by a
# one-shot root pod, as the repo folders are, and given to the git container.
req=$(k8s_git_requests_path)
k8s_repo_dir_step "$ns" "$req" requests "$sel" >/dev/null \
    || die "the git container runs, but its request folder ${req} could not be made; run aidc git start again"
# Every session's token, so the git container keys their git modes on them, and the records of
# sessions that are gone are pruned. Only from a list the cluster gave.
k8s_git_target
if sessions=$(gb_sessions); then
    printf '%s\n' "$sessions" | gb_exec_req_in git-requests sync 2>&1 | aidc_printable >&2 \
        || info "warning: the git container did not take the sessions' tokens; their requests wait for your approval"
else
    info "warning: the cluster did not list the sessions; their git modes are left as they were"
fi
# The next step only when there is one: `gitctl status` says whether GitHub accepts the login
# (yes, no, or unknown when GitHub could not confirm it), as aidc git status asks.
case "$(gb_exec sh -c 'gitctl status 2>/dev/null' 2>/dev/null)" in
    yes) info "the git container is ready (git mode: ${AIDC_K8S_GIT_MODE}), logged in to GitHub." ;;
    no) info "the git container is ready (git mode: ${AIDC_K8S_GIT_MODE}). Next: \`aidc login ${AIDC_CONNECTION:-cluster}\` (a code for GitHub, which you approve in your browser)." ;;
    *) info "the git container is ready (git mode: ${AIDC_K8S_GIT_MODE}); whether GitHub accepts its login is not known now (aidc git status asks again; aidc login ${AIDC_CONNECTION:-cluster} if it is not)." ;;
esac
