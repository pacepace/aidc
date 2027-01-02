#!/usr/bin/env bash
# Unit tests for Kubernetes sessions: k8s_render_session, `aidc create/kill --on cluster`
# (scripts/k8s/session-*.sh) and the dispatcher's --on switch.
#
# The rendered lockdown is the sandbox: a dev pod that could open anything but its own proxy,
# resolve names, reach the API or another session, or run privileged would escape it. kubectl
# is a PATH stub; HOME holds the config. Needs yq; skips without it.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-session-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"

if ! command -v yq >/dev/null 2>&1; then
    echo "SKIP: yq not installed"
    exit 0
fi

assert_eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc (want '$want', got '$got')"; FAIL=$((FAIL + 1))
    fi
}
assert_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: $desc (no '$needle' in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
    esac
}
assert_not_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  FAIL: $desc ('$needle' present in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

# kubectl stub: logs calls; apply appends stdin to $K_APPLIED, as a document of its own.
#   get pvc disk            Bound unless K_NO_DISK=1
#   get deployment <s>-proxy  exists when K_EXISTS=1
#   get service ... clusterIP 10.45.9.9
#   logs ... -c dev           the ready marker
#   get deployment,statefulset -l   a row when K_EXISTS=1
#   get pvc -l                the session's home and audit claims
#   get deployment,statefulset -l   honours the selector's `app in (...)` clause, as the API does:
#                             K_RELAY_LEFT=1 adds a relay Deployment (app=egress) of demo
#   get ingressclass          its spec.controller: K_IC (default Traefik's)
cat > "$SCRATCH/bin/kubectl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$K_LOG"
# pick: print the rows ("<app> <kind/name>" on stdin) whose app the -l selector's
# `app in (...)` clause admits; every row when it has none.
pick() {
    apps=$(printf '%s\n' "$ARGS" | sed -n 's/.*,app in (\([^)]*\)).*/\1/p' | tr ',' ' ')
    while read -r a n; do
        [ -n "$n" ] || continue
        if [ -z "$apps" ]; then echo "$n"; else case " $apps " in *" $a "*) echo "$n" ;; esac; fi
    done
}
ARGS="$*"
case "$*" in
    # Another aidc user's settings (CLI-32): $K_SETTINGS, as YAML.
    *"get configmap aidc-settings"*) [ -z "${K_SETTINGS:-}" ] || jq -n -c --arg c "$K_SETTINGS" '{metadata:{resourceVersion:"1"},data:{"config.yaml":$c}}' ;;
    # The list of added repos (lib.sh, k8s_git_repos_read): $K_REPOS, one owner/name a line.
    *"get configmap git-repos"*) [ -n "${K_REPOS:-}" ] && jq -n -c --arg r "$K_REPOS" '{"metadata":{"resourceVersion":"1"},"data":{"repos":$r}}'; exit 0 ;;
    # The user's MCP server's Deployment (k8s_deployment_state): not there unless
    # K_MCP_RUNNING=1; K_MCP_READ_FAIL=1: no answer.
    *"get deployment aidc-mcp "*) [ "${K_MCP_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_MCP_RUNNING:-}" = 1 ] && printf 'aidc-mcp|1' ;;
    # The image check's pod (lib.sh, k8s_images_check): every image pulled (its container ran
    # and exited), unless K_IMAGES=missing (squid's tag is not in the registry) or pending
    # (nothing pulled yet: still ContainerCreating).
    *"get pod -l aidc/session=demo,app=image-check -o json"*)
        case "${K_IMAGES:-ok}" in
            missing) printf '%s' '{"items":[{"metadata":{},"status":{"containerStatuses":[
                {"name":"forwarder","state":{"terminated":{"exitCode":0}}},
                {"name":"squid","state":{"waiting":{"reason":"ErrImagePull","message":"rpc error: code = NotFound desc = failed to pull and unpack image \"localhost:5000/aidc/squid:v9\": not found"}}},
                {"name":"dev-base","state":{"waiting":{"reason":"ContainerCreating"}}}]}}]}' ;;
            pending) printf '%s' '{"items":[{"metadata":{},"status":{"containerStatuses":[
                {"name":"forwarder","state":{"waiting":{"reason":"ContainerCreating"}}}]}}]}' ;;
            *) printf '{"items":[{"metadata":{},"status":{"containerStatuses":['
               sep=""; for r in forwarder squid refresher policy audit dev-base; do
                   printf '%s{"name":"%s","state":{"waiting":{"reason":"CrashLoopBackOff"}}}' "$sep" "$r"; sep=,; done
               printf ']}}]}' ;;
        esac ;;
    *"get ingressclass"*) printf '%s' "${K_IC:-traefik.io/ingress-controller}" ;;
    *"get storageclass"*) [ "${K_DECLARED:-}" = 1 ] && a='{"aidc/encrypted":"true"}' || a='{}'
        printf '{"metadata":{"name":"c","creationTimestamp":"2020-01-01T00:00:00Z","annotations":%s},"provisioner":"p"}' "$a" ;;
    *"get nodes"*) [ "${K_DECLARED:-}" = 1 ] && a='{"aidc/encrypted":"true"}' || a='{}'
        printf '{"items":[{"metadata":{"name":"n1","annotations":%s}}]}' "$a" ;;
    *"get runtimeclass"*"-o json"*) echo '{"scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    # Each apply its own YAML document, as each is its own request to the API server.
    *"apply -f -"*|*"create -f -"*) doc=$(cat)
        case "${K_NO_PODS:-}:$doc" in 1:*claude-forget*) echo "Forbidden: cannot create pods" >&2; exit 1 ;; esac
        if [ "${K_TRANSCRIPTS_APPLY_FAIL:-}" = 1 ] && printf '%s\n' "$doc" | grep -x '  name: transcripts' >/dev/null; then
            echo 'Error from server (Forbidden): persistentvolumeclaims is forbidden' >&2; exit 1
        fi
        printf -- '---\n%s\n' "$doc" >> "$K_APPLIED" ;;
    *"get pvc disk"*) [ "${K_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ -n "${K_DISK_PHASE:-}" ] && { printf '%s' "$K_DISK_PHASE"; exit 0; }
        [ "${K_NO_DISK:-}" = 1 ] || printf 'Bound' ;;
    *"get deployment,statefulset -l aidc/session=git"*) [ "${K_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_GIT:-}" = 1 ] && echo "git deployment.apps/git" | pick ;;
    *"get deployment,statefulset -l"*) [ "${K_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_FORBIDDEN:-}" = 1 ] && { echo 'Error from server (Forbidden): deployments.apps is forbidden: User "alice" cannot list resource "deployments"' >&2; exit 1; }
        case "$*" in *"aidc/session=-"*) echo 'error: unable to parse requirement: invalid label value' >&2; exit 1 ;; esac
        { [ "${K_EXISTS:-}" = 1 ] && echo "proxy deployment.apps/demo-proxy"
          [ "${K_RELAY_LEFT:-}" = 1 ] && echo "egress deployment.apps/demo-egress-db-lan-example-org"; } | pick ;;
    *"get deployment -l app=git,aidc/session=git"*) [ "${K_GIT:-}" = 1 ] && printf '%s|2026-11-24T03:00:00Z\n' "${K_READY-1}" ;;
    # The API server this kubeconfig names (K_API_SERVER, for the create that maps this machine).
    *"config view --minify -o jsonpath={.clusters[0].cluster.server}"*) printf '%s' "${K_API_SERVER:-}" ;;
    # The session's relays (aidc upgrade brings them along): none; K_RELAYS_FAIL=1: no answer.
    *"get deployment -l aidc/session=demo,app=egress -o json"*)
        [ "${K_RELAYS_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }; echo '{"items":[]}' ;;
    *"get pod -l app=git"*) echo '{"items":[{"metadata":{"name":"git-7d9f-abc"}}]}' ;;
    # What the git container finds at a path (lib.sh, k8s_repo_state): $K_REPO_STATE.
    *"exec git-7d9f-abc -c git -- gitctl requires-encryption"*) echo "${K_ENC:-no}" ;;
    *"exec git-7d9f-abc -c git -- sh -c"*) echo "state=${K_REPO_STATE:-empty}" ;;
    *"AIDC_TAINT_RESPONSE"*) printf '%s' "${K_RESPONSE:-freeze}" ;;
    # The user's MCP server's Service: K_NO_MCP_SVC=1 until something applies it (then it has
    # an address); K_MCP_SVC_FAIL=1: no answer.
    *"get service aidc-mcp"*) [ "${K_MCP_SVC_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        if [ "${K_NO_MCP_SVC:-}" != 1 ] || grep -q 'name: aidc-mcp$' "$K_APPLIED" 2>/dev/null; then printf '10.43.7.7'; fi ;;
    # The session's proxy Deployment as JSON (aidc upgrade): its aidc images on v0.0.1, beside
    # one that is not aidc's. K_PROXY_READ_FAIL=1: no answer; K_NO_PROXY=1: none; K_PROXY_FOREIGN=1:
    # one on none of aidc's images. K_PROXY_PATCH_FAIL / K_DEV_PATCH_FAIL: a patch refused.
    *"get deployment demo-proxy -o json"*)
        [ "${K_PROXY_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_EXISTS:-}" = 1 ] || exit 0
        [ "${K_NO_PROXY:-}" = 1 ] && exit 0
        [ "${K_PROXY_FOREIGN:-}" = 1 ] && { echo '{"spec":{"template":{"spec":{"containers":[{"name":"squid","image":"docker.io/ubuntu/squid:6"}]}}}}'; exit 0; }
        echo '{"spec":{"template":{"spec":{"initContainers":[{"name":"claude-dirs","image":"localhost:5000/aidc/audit:v0.0.1","command":["sh","-c","old"]},{"name":"claude-projects","image":"localhost:5000/aidc/audit:v0.0.1","command":["sh","-c","old"]},{"name":"seed-audit","image":"localhost:5000/aidc/audit:v0.0.1","command":["sh","-c","old"]},{"name":"seed-squid-etc","image":"localhost:5000/aidc/squid:v0.0.1","command":["perl","-e","old"]}],"containers":[{"name":"squid","image":"localhost:5000/aidc/squid:v0.0.1"},{"name":"names","image":"localhost:5000/aidc/forwarder:v0.0.1"},{"name":"refresher","image":"localhost:5000/aidc/refresher:v0.0.1"},{"name":"policy","image":"localhost:5000/aidc/policy:v0.0.1"},{"name":"audit","image":"localhost:5000/aidc/audit:v0.0.1"},{"name":"other","image":"docker.io/library/busybox:1.36"}]}}}}' ;;
    *"patch deployment demo-proxy"*) [ "${K_PROXY_PATCH_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; } ;;
    *"patch statefulset demo-dev"*) [ "${K_DEV_PATCH_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_NEVER_BACK:-}" = 1 ] || printf 'new' > "$K_UID_FILE" ;;
    *"rollout status deployment/demo-proxy"*) [ "${K_PROXY_ROLL_FAIL:-}" = 1 ] && { echo 'timed out' >&2; exit 1; } ;;
    *"get deployment "*"-proxy"*) [ "${K_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_EXISTS:-}" = 1 ] && echo "deployment.apps/demo-proxy" ;;
    *"get service"*"clusterIP"*) printf '10.45.9.9' ;;
    *"logs "*"-c dev"*) echo '[aidc-user-main] ready (tmux running, sleeping forever)' ;;
    *"get pvc transcripts"*) [ "${K_TRANSCRIPTS_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_NO_TRANSCRIPTS:-}" = 1 ] || echo "persistentvolumeclaim/transcripts" ;;
    *"get pvc claude-config"*) [ "${K_NO_CLAUDE_CONFIG:-}" = 1 ] || echo "persistentvolumeclaim/claude-config" ;;
    *"get deployment claude-broker"*) [ "${K_BROKER:-}" = 1 ] && printf 'claude-broker|1' ;;
    *"exec deployment/claude-broker -c broker -- claude-broker"*) [ -z "${K_BROKER_EXEC_FAIL:-}" ] || exit "$K_BROKER_EXEC_FAIL" ;;
    *"get pvc demo-home demo-state"*) # K_LEFTOVER: 1, left as it is; going, being deleted; file, so for as many reads as K_LEFTOVER_READS has lines
        case "${K_LEFTOVER:-}" in
            1) echo "demo-home " ;;
            going) echo "demo-home 2026-12-26T04:05:39Z" ;;
            file) if [ -s "$K_LEFTOVER_READS" ]; then sed -i 1d "$K_LEFTOVER_READS"; printf 'demo-home 2026-12-26T04:05:39Z\ndemo-state 2026-12-26T04:05:39Z\n'; fi ;;
        esac ;;
    *"get pvc -l"*"aidc/kept=audit"*) [ "${K_TWO_AUDITS:-}" = 1 ] && echo "persistentvolumeclaim/demo-audit-20261123040000"
        echo "persistentvolumeclaim/demo-audit-20261124050000" ;;
    *"get statefulset demo-dev -o jsonpath={.metadata.annotations.aidc/audit}"*) printf '%s' "${K_OWN_AUDIT:-}" ;;
    *"get statefulset demo-dev -o json"*) [ "${K_EXISTS:-}" = 1 ] || exit 1
        if [ "${K_SIZED:-}" = 1 ]; then
            echo '{"metadata":{"annotations":{"aidc/repo":"/home/alice/code/proj"}},"spec":{"template":{"spec":{"containers":[{"name":"dev","resources":{"requests":{"cpu":"4","memory":"12Gi"},"limits":{"cpu":"16","memory":"32Gi"}}}]}}}}'
        else
            echo '{"metadata":{"annotations":{"aidc/repo":"/home/alice/code/proj","aidc/profile":"multi","aidc/audit":"demo-audit-20261124050000"}},"spec":{"template":{"spec":{"initContainers":[{"name":"seed-home","image":"localhost:5000/aidc/dev-base:v0.0.1"},{"name":"repo-dir","image":"localhost:5000/aidc/dev-base:v0.0.1"},{"name":"wait-proxy","image":"localhost:5000/aidc/squid:v0.0.1"}],"containers":[{"name":"dev","image":"localhost:5000/aidc/dev-base:v0.0.1"},{"name":"mirror","image":"localhost:5000/aidc/mirror:v0.0.1"}]}}}}'
        fi ;;
    *"get statefulset -l app=dev"*) [ "${K_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_EXISTS:-}" = 1 ] && printf 'demo|%s|multi|2026-11-24T04:00:00Z\n' "${K_READY-1}" ;;
    *"get pod demo-dev-0 -o jsonpath={.metadata.uid}"*)
        # The dev pod: uid "old" until the pod is deleted or rolled, then "new" (K_UID_FILE).
        # K_UID_FAIL=1: the cluster does not answer the first (old uid) read. K_NEW_DELETING=1:
        # the new pod is being deleted. K_IMAGE_READ_FAIL=1: the read of the new pod's image fails;
        # K_IMAGE_READ_DELETING=1: by then the pod is being deleted.
        case "$*" in *"{.metadata.uid}|{.metadata.deletionTimestamp}|{.spec.containers"*)
            [ "${K_IMAGE_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
            del=""; [ "${K_IMAGE_READ_DELETING:-}" = 1 ] && del=2026-11-24T10:00:00Z
            printf '%s|%s|%s' "$(cat "$K_UID_FILE" 2>/dev/null || printf old)" "$del" \
                "${K_POD_IMAGE:-localhost:5000/aidc/dev-base:$(head -n1 "$AIDC_ROOT_FOR_STUB/VERSION")}"; exit 0 ;; esac
        uid=$(cat "$K_UID_FILE" 2>/dev/null || printf 'old')
        [ "${K_UID_FAIL:-}" = 1 ] && [ "$uid" = old ] && { echo 'Unable to connect to the server: i/o timeout' >&2; exit 1; }
        case "$*" in *deletionTimestamp*)
            del=""; [ "${K_NEW_DELETING:-}" = 1 ] && del=2026-11-24T10:00:00Z
            printf '%s|%s' "$uid" "$del" ;;
        *) printf '%s' "$uid" ;; esac ;;
    *"delete pod demo-dev-0"*) [ "${K_NEVER_BACK:-}" = 1 ] || printf 'new' > "$K_UID_FILE" ;;
    *"exec pod/demo-proxy-abc -c refresher -- /usr/local/bin/refresh.sh"*) echo "refreshed: 9 entries from urlhaus=4 hagezi=5 additions=0 (took 1s)" ;;
    *"exec -i demo-dev-0 -c dev -- sudo -u vscode -H env HOME=/home/vscode sh -c"*) : ;;
    *"exec demo-dev-0 -c dev --request-timeout=10s -- sudo -u vscode -H sh -c"*"capture-pane"*) [ -z "${K_SCREEN:-}" ] || { echo 1; cat "$K_SCREEN"; } ;;
    # the session's names: read to the end, as the real one does, or whoever writes them fails
    *"exec -i "*" -c names -- sh -c"*) cat > /dev/null ;;
    *"get pod demo-dev-0 -o jsonpath={.status.phase}"*) printf 'Running' ;;
    *"get pod -l"*"app=proxy"*) echo "pod/demo-proxy-abc" ;;
    *"exec pod/demo-proxy-abc -c policy -- sh -c"*"/var/state/frozen"*)
        [ "${K_POLICY_DOWN:-}" = 1 ] && { echo 'error: container not found' >&2; exit 1; }
        if [ "${K_FROZEN:-}" = 1 ]; then echo 'yes {"frozen_at":"2026-11-26T09:00:05Z","by":"aidc-mcp"}'
        elif [ "${K_FREEZE_STALLED:-}" = 1 ]; then echo 'stalled {"step":"read_response","error":"forbidden"}'
        else echo no; fi ;;
    *"exec pod/demo-proxy-abc -c policy -- sh -c"*)
        [ "${K_POLICY_DOWN:-}" = 1 ] && { echo 'error: container not found' >&2; exit 1; }
        if [ "${K_TAINTED:-}" = 1 ]; then echo 'yes {"trigger":"malware_domains"}'; else echo no; fi ;;
    *"exec pod/demo-proxy-abc -c audit -- /usr/local/bin/finalize.sh"*) : ;;
    *"exec pod/demo-proxy-abc -c audit -- sh -c du -sk /var/aidc/audit"*) printf '2048\nyes\n' ;;
    *"get networkpolicy default-deny"*) [ "${K_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_NO_DENY:-}" = 1 ] || echo "networkpolicy.networking.k8s.io/default-deny" ;;
    *"get pods -l"*) [ "${K_STATUS_READS_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        printf '  NAME   READY   STATUS\n  demo-dev-0   true   Running\n' ;;
    *"get networkpolicy -o name"*) [ "${K_STATUS_READS_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        printf 'networkpolicy.networking.k8s.io/default-deny\nnetworkpolicy.networking.k8s.io/demo-dev-only-to-its-proxy\nnetworkpolicy.networking.k8s.io/demo-proxy-public-only\n' ;;
    *"create configmap"*)
        for a in "$@"; do case "$a" in --from-file=*claude-state-seed.json) cp "${a#--from-file=}" "$K_STATE_SEED" ;; esac; done
        for a in "$@"; do case "$a" in --from-file=*) printf '%s ' "${a##*/}" ;; esac; done > "${K_STATE_SEED}.keys"
        printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: demo-audit-seed, namespace: aidc-u-alice}\ndata: {meta.json: "{}"}\n' ;;
esac
exit 0
STUB
chmod +x "$SCRATCH/bin/kubectl"

export K_UID_FILE="$SCRATCH/dev-uid" AIDC_ROOT_FOR_STUB="$AIDC_ROOT" AIDC_K8S_READY_WAIT=4
export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_LOG="$SCRATCH/kubectl.log" \
    K_APPLIED="$SCRATCH/applied.yaml" K_STATE_SEED="$SCRATCH/state-seed.json"
# The scratch folders sit inside the aidc repo: git must not take them for it (a create inside a
# local working copy of a GitHub repo starts in that repo).
export GIT_CEILING_DIRECTORIES="$AIDC_ROOT"
# repo-add stands in for scripts/k8s/repo-add.sh (its own tests: test-k8s-repo.sh): its argv to
# $SCRATCH/repo-add.log; it fails when $K_REPO_ADD_FAIL is set
# (with that exit code: 3 is a repo refused for its encryption).
cat > "$SCRATCH/repo-add" <<'STUB_REPO_ADD_x183'
#!/bin/sh
printf '%s\n' "$*" >> "$REPO_ADD_LOG"
[ -z "${K_REPO_ADD_FAIL:-}" ] || { echo "[aidc] error: no running git container" >&2; exit "$K_REPO_ADD_FAIL"; }
exit 0
STUB_REPO_ADD_x183
# Not executable on purpose: aidc runs its scripts with bash, as it must run repo-add.sh (the
# repo does not keep exec bits).
export AIDC_K8S_REPO_ADD="$SCRATCH/repo-add" REPO_ADD_LOG="$SCRATCH/repo-add.log"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
cat > "$HOME/.config/aidc/config.yaml" <<'EOF'
kubernetes:
  context: lab
  user: alice
  storage_class: shared-disk
  session_storage_class: scratch
  memory_limit: 64Gi
  tolerations:
    - {key: role, operator: Equal, value: dev, effect: NoSchedule}
EOF
mkdir -p "$HOME/code/proj"
# CLI_ROOT: the copy of aidc to run, when it is not this tree.
run() { : > "$K_APPLIED"; : > "$K_LOG"; (cd "$HOME/code/proj" && "${CLI_ROOT:-$AIDC_ROOT}/scripts/aidc" "$@" 2>&1 </dev/null); echo "exit=$?"; }
q() { yq -N ea "$1" -o=json -I=0 "$K_APPLIED"; }

echo "=== aidc create --on cluster ==="
out=$(run create demo --on cluster)
assert_has "a session is created and reported ready" "session demo is ready" "$out"
# A mount naming a volume the pod does not declare makes the API server reject the whole pod,
# so every session create would fail.
assert_eq "every volume mount in every rendered pod names a volume the pod declares" "" \
    "$(yq -N ea 'select(.kind == "Deployment" or .kind == "Pod" or .kind == "StatefulSet") | (.spec.template.spec // .spec) as $p | ([($p.containers[], $p.initContainers[]?) | .volumeMounts[]?.name] - [$p.volumes[]?.name]) | .[]' "$K_APPLIED" | sort -u | paste -sd' ' -)"
assert_has "exit 0" "exit=0" "$out"
assert_has "the repo under this machine's home maps to /home/<user> on the disk" \
    "repo /home/alice/code/proj" "$out"
assert_eq "everything goes in the user's namespace" "aidc-u-alice" \
    "$(q '.metadata.namespace' | sort -u | tr -d '"')"
assert_eq "every object carries the session label" "demo" \
    "$(q '.metadata.labels["aidc/session"]' | sort -u | tr -d '"')"
assert_eq "...and no claim of the user's (transcripts, claude-config) is applied over" "" \
    "$(q 'select(.kind == "PersistentVolumeClaim" and (.metadata.name == "transcripts" or .metadata.name == "claude-config")) | .metadata.name')"

dev() { q "select(.kind == \"StatefulSet\") | $1" | tail -1; }
assert_eq "the dev pod runs under the runtime class, in a user namespace, with no API token" \
    '["sysbox-runc",false,false]' \
    "$(dev '.spec.template.spec | [.runtimeClassName, .hostUsers, .automountServiceAccountToken]')"
assert_eq "the dev pod has no cluster DNS: its one nameserver is its own proxy pod's names responder" '["None",["10.45.9.9"]]' \
    "$(dev '.spec.template.spec | [.dnsPolicy, .dnsConfig.nameservers]')"
assert_has "the proxy settings carry its address, so inner containers can use them without DNS" \
    '{"name":"HTTPS_PROXY","value":"http://10.45.9.9:3128"}' "$(dev '.spec.template.spec.containers[0].env')"
assert_eq "every aidc image is pulled every time (a forced rebuild keeps its version tag)" "[]" \
    "$(q '[.. | select(has("image")) | select(.image | test("/aidc/")) | select(.imagePullPolicy != "Always")]' | sort -u | tail -1)"
assert_eq "the dev pod reaches its proxy by a fixed address, not by DNS" \
    '[{"ip":"10.45.9.9","hostnames":["aidc-proxy"]}]' "$(dev '.spec.template.spec.hostAliases')"
assert_eq "no container in the dev pod is privileged" "[]" \
    "$(dev '[.spec.template.spec.containers[] | select(.securityContext.privileged == true)]')"
assert_eq "session size: 2 CPU / 8Gi guaranteed, the configured ceiling" \
    '{"requests":{"cpu":"2","memory":"8Gi"},"limits":{"cpu":"16","memory":"64Gi"}}' \
    "$(dev '.spec.template.spec.containers[0].resources')"
assert_eq "the user's disk is mounted at /home/<user>, the home on its own volume, only the session's own folders of the transcript mirror and of claude-config (its Claude config dir), and the user's one Claude history over its projects/" \
    '[{"name":"disk","mountPath":"/home/alice"},{"name":"home","mountPath":"/home/vscode"},{"name":"transcripts","mountPath":"/var/aidc/transcript-out","subPath":"demo"},{"name":"claude-config","mountPath":"/home/vscode/.claude","subPath":"demo"},{"name":"disk","mountPath":"/home/vscode/.claude/projects","subPath":".claude/projects"},{"name":"disk","mountPath":"/home/alice/.claude-shared","subPath":".claude-shared","readOnly":true}]' \
    "$(dev '.spec.template.spec.containers[0].volumeMounts')"
assert_eq "the user's shared Claude files (from their machines) are read-only over the disk: no session writes what a Claude on a machine loads" \
    '{"name":"disk","mountPath":"/home/alice/.claude-shared","subPath":".claude-shared","readOnly":true}' \
    "$(dev '.spec.template.spec.containers[0].volumeMounts[] | select(.mountPath == "/home/alice/.claude-shared")')"
assert_eq "claude-config is the user's claim" \
    '{"name":"claude-config","persistentVolumeClaim":{"claimName":"claude-config"}}' \
    "$(dev '.spec.template.spec.volumes[] | select(.name == "claude-config")')"
assert_eq "no container or step of the dev pod mounts another session's Claude config dir, or the whole claim" "[]" \
    "$(dev '[(.spec.template.spec.containers[], .spec.template.spec.initContainers[]) | .volumeMounts[] | select(.name == "claude-config" and (.subPath // "") != "demo")]')"
assert_eq "the Claude config dir is filled once, as the session user, from its home's (read-only) or the image's" \
    '[{"runAsUser":1000,"runAsGroup":1000},[{"name":"home","mountPath":"/seed","readOnly":true},{"name":"claude-config","mountPath":"/claude-config-own","subPath":"demo"},{"name":"disk","mountPath":"/shared-claude","subPath":".claude-shared","readOnly":true},{"name":"claude-state-seed","mountPath":"/claude-state-seed","readOnly":true}]]' \
    "$(dev '.spec.template.spec.initContainers[] | select(.name == "claude-seed") | [.securityContext, .volumeMounts]')"
assert_has "...its projects/ left out (the disk's is mounted over it)" "--exclude=./projects" \
    "$(dev '.spec.template.spec.initContainers[] | select(.name == "claude-seed") | .command[2]')"
assert_has "...the user's synced Claude files linked in every start (K8S-18), a file of its own kept" \
    'for n in CLAUDE.md rules skills agents commands output-styles hooks keybindings.json statusline-command.sh; do if [ -L \"$d/$n\" ] || [ ! -e \"$d/$n\" ]; then ln -sfn \"$s/$n\" \"$d/$n\"' \
    "$(dev '.spec.template.spec.initContainers[] | select(.name == "claude-seed") | .command[2]')"
assert_has "...a new session's settings.json from the template a laptop pushed, once" \
    'cp /shared-claude/settings.template.json' "$(dev '.spec.template.spec.initContainers[] | select(.name == "claude-seed") | .command[2]')"
# A new session's Claude showed the theme picker, the security notes, the folder-trust prompt
# (live, 2026-11-27): the cluster path never seeded its ~/.claude.json, as Docker does.
assert_has "...its first .claude.json from the state seed, only while it has none" \
    'if [ ! -e \"$d/.claude.json\" ] && [ -s /claude-state-seed/claude-state-seed.json ]; then (umask 077 && cp /claude-state-seed/claude-state-seed.json \"$d/.claude.json\"); fi' \
    "$(dev '.spec.template.spec.initContainers[] | select(.name == "claude-seed") | .command[2]')"
assert_eq "...from the session's audit-seed ConfigMap, optional (a session made before it has no such key)" \
    '{"name":"claude-state-seed","configMap":{"name":"demo-audit-seed","optional":true,"items":[{"key":"claude-state-seed.json","path":"claude-state-seed.json"}]}}' \
    "$(dev '.spec.template.spec.volumes[] | select(.name == "claude-state-seed")')"
assert_eq "with no ~/.claude.json on this machine the seed marks onboarding done and trusts the start folder" \
    '{"hasCompletedOnboarding":true,"projects":{"/home/alice/code/proj":{"hasTrustDialogAccepted":true}}}' \
    "$(jq -c . "$K_STATE_SEED")"
# This machine's home is not /home/alice (a Mac's /Users/alice, here the scratch home), so its
# ~/.claude.json names the project by this machine's path: the seed picks the entry by that
# path and carries it to the cluster's (/home/alice/...), where the session's Claude looks.
jq -n -c --arg p "$HOME/code/proj" '{"theme":"light","numStartups":40,"oauthAccount":{"emailAddress":"a@example.com"},"primaryApiKey":"k","mcpServers":{"x":{}},
    "projects":{($p):{"allowedTools":["Bash"],"history":["secret"]},($p + "/sub"):{"ignorePatterns":["x"]},
                ($p + "2"):{"allowedTools":["Edit"]},"/home/alice/code/proj":{"allowedTools":["Write"]},"/elsewhere":{"hasTrustDialogAccepted":true}}}' > "$HOME/.claude.json"
out=$(run create demo --on cluster)
assert_has "...with one, the seed is Docker's filtered copy (no account, key, servers, other projects, history), this project's entry moved from this machine's path to the cluster's" \
    '{"theme":"light","numStartups":40,"projects":{"/home/alice/code/proj":{"allowedTools":["Bash"],"hasTrustDialogAccepted":true},"/home/alice/code/proj/sub":{"ignorePatterns":["x"]}},"hasCompletedOnboarding":true}' \
    "$(jq -c . "$K_STATE_SEED")"
assert_has "...and says so" "state: seeded from this machine's ~/.claude.json" "$out"
# Reached through a symlink: Claude keyed the project by the resolved path (process.cwd()), so
# the entry is found there, and by the logical path too; the resolved one wins where both are.
ln -s "$HOME/code/proj" "$HOME/code/via-link"
jq -n -c --arg r "$HOME/code/proj" --arg l "$HOME/code/via-link" '{"projects":{
    ($r):{"allowedTools":["Bash"]},($l):{"allowedTools":["Edit"]},($l + "/sub"):{"ignorePatterns":["x"]}}}' > "$HOME/.claude.json"
# (its own applied manifests, kubectl log and seed file: the checks below read the first create's)
out=$(export K_APPLIED="$SCRATCH/applied-link.yaml" K_LOG="$SCRATCH/kubectl-link.log" K_STATE_SEED="$SCRATCH/state-seed-link.json"
    : > "$K_APPLIED"; : > "$K_LOG"; cd "$HOME/code/via-link" && "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_eq "a repo reached through a symlink: its entry is found by the resolved path, and the logical one's too (the resolved wins)" \
    '{"/home/alice/code/via-link":{"allowedTools":["Bash"],"hasTrustDialogAccepted":true},"/home/alice/code/via-link/sub":{"ignorePatterns":["x"]}}' \
    "$(jq -c .projects "$SCRATCH/state-seed-link.json")"
rm -f "$HOME/.claude.json" "$HOME/code/via-link"
assert_has "the session's name in its conversations' leases, and the shared Claude folder" \
    '{"name":"AIDC_LEASE_MACHINE","value":"cluster/demo"},{"name":"AIDC_SHARED_CLAUDE","value":"/home/alice/.claude-shared"}' \
    "$(dev '.spec.template.spec.containers[0].env')"
proxyq() { yq -N ea "[select(.kind == \"Deployment\" and .metadata.name == \"demo-proxy\")] | .[-1] | $1" -o=json -I=0 "$K_APPLIED"; }
assert_eq "the proxy pod's first steps make the session's Claude config dir (root: the session user's, private) and the disk's history folder (as the session user), before any pod mounts a part of them" \
    '[["claude-dirs","d=/claude-config/demo && mkdir -p \"$d\" && chown 1000:1000 \"$d\" && chmod 0700 \"$d\"","root"],["claude-projects","umask 002 && mkdir -p \"/disk/.claude/projects\" \"/disk/.claude-shared\"",{"runAsUser":1000,"runAsGroup":1000}]]' \
    "$(proxyq '[.spec.template.spec.initContainers[] | select(.name == "claude-dirs" or .name == "claude-projects") | [.name, .command[2], (.securityContext // "root")]]')"
assert_eq "...ahead of the rest" '["claude-dirs","claude-projects"]' "$(proxyq '[.spec.template.spec.initContainers[0:2][].name]')"
# One key list (manifests.sh's K8S_AUDIT_SEED_FILES): the ConfigMap's keys, the volume's items and
# the seed-audit step's copies agree.
assert_eq "the audit-seed ConfigMap holds the audit record's first files and the Claude state seed" \
    'meta.json config-snapshot.yaml claude-state-seed.json ' "$(cat "${K_STATE_SEED}.keys")"
assert_has "...and the seed-audit step copies those first files" "for f in meta.json config-snapshot.yaml; do" \
    "$(proxyq '.spec.template.spec.initContainers[] | select(.name == "seed-audit") | .command[2]')"
assert_eq "the proxy pod's seed-audit step sees the audit record's two first files only, never the Claude state seed beside them" \
    '{"name":"audit-seed","configMap":{"name":"demo-audit-seed","items":[{"key":"meta.json","path":"meta.json"},{"key":"config-snapshot.yaml","path":"config-snapshot.yaml"}]}}' \
    "$(proxyq '.spec.template.spec.volumes[] | select(.name == "audit-seed")')"
assert_has "the audit sidecar takes the session's own conversations from its mirror folder (the shared history holds other sessions')" \
    '{"name":"AIDC_AUDIT_CLAUDE_PROJECTS","value":"/var/aidc/session-transcripts"}' \
    "$(proxyq '.spec.template.spec.containers[] | select(.name == "audit") | .env')"
assert_eq "no running container of the proxy pod mounts the user's disk" "[]" \
    "$(proxyq '[.spec.template.spec.containers[] | .volumeMounts[] | select(.name == "disk")]')"
assert_has "no account broker: create says the session logs in itself" "so demo logs in itself (aidc attach demo, then /login)" "$out"
assert_eq "the transcript mirror is the user's claim, the same one every session mounts" \
    '{"name":"transcripts","persistentVolumeClaim":{"claimName":"transcripts"}}' \
    "$(dev '.spec.template.spec.volumes[] | select(.name == "transcripts")')"
assert_eq "before Claude starts, a root step readies the session's folder: made, the session user's, private, its old hook events gone" \
    '{"name":"mirror-dir","command":["sh","-c","d=/mirror/demo && mkdir -p \"$d\" && rm -rf -- \"$d/hook-events\" && chown 1000:1000 \"$d\" && chmod 0700 \"$d\""],"volumeMounts":[{"name":"transcripts","mountPath":"/mirror"}]}' \
    "$(dev '.spec.template.spec.initContainers[] | select(.name == "mirror-dir") | {"name": .name, "command": .command, "volumeMounts": .volumeMounts}')"
assert_eq "no other container of the dev pod mounts the whole mirror" "[]" \
    "$(dev '[.spec.template.spec.containers[] | .volumeMounts[] | select(.name == "transcripts" and (.subPath // "") != "demo")]')"
assert_eq "the proxy pod mounts the mirror only in its audit sidecar: the session's own folder, read-only (its own conversations, for the audit trail)" \
    '[{"name":"transcripts","mountPath":"/var/aidc/session-transcripts","subPath":"demo","readOnly":true}]' \
    "$(proxyq '[(.spec.template.spec.containers[], .spec.template.spec.initContainers[]) | .volumeMounts[] | select(.name == "transcripts")]')"
assert_eq "a mirror claim that is there is not applied again" "" \
    "$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "transcripts") | .metadata.name')"
pvc() { q "select(.kind == \"PersistentVolumeClaim\" and .metadata.name == \"$1\") | .spec.storageClassName" | tail -1; }
assert_eq "the home volume is on the session storage class (deleted with the session)" '"scratch"' "$(pvc demo-home)"
assert_eq "the taint flag's volume outlives the proxy pod, on the session class" '"scratch"' "$(pvc demo-state)"
assert_eq "the proxy pod keeps the taint flag on that volume, not in pod scratch space" \
    '{"name":"state","persistentVolumeClaim":{"claimName":"demo-state"}}' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "state")' | tail -1)"
assert_has "the audit sidecar reads the session home (shell history, Claude transcripts)" \
    '{"name":"home","mountPath":"/var/aidc/dev-home","readOnly":true}' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "audit") | .volumeMounts' | tail -1)"
assert_has "the audit record starts with meta.json and the config snapshot" "seed-audit" \
    "$(q 'select(.kind == "Deployment") | [.spec.template.spec.initContainers[].name]' | tail -1)"
audit_claim=$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.labels["aidc/kept"] == "audit") | .metadata.name' | tail -1 | tr -d '"')
case "$audit_claim" in
    demo-audit-[0-9]*) echo "  PASS: the audit claim is named for its creation time ($audit_claim)"; PASS=$((PASS + 1)) ;;
    *) echo "  FAIL: the audit claim is named for its creation time (got '$audit_claim')"; FAIL=$((FAIL + 1)) ;;
esac
assert_has "the session's squid refuses private destinations itself, as its NetworkPolicy does" \
    '{"name":"AIDC_PUBLIC_ONLY","value":"1"}' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "squid") | .env' | tail -1)"
assert_has "and resolves through squid.conf's Quad9 pair (no DNS override, which public-only refuses)" \
    '{"name":"AIDC_DNS_SERVERS","value":""}' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "squid") | .env' | tail -1)"
assert_eq "the proxy pod has resource requests (not first in line for eviction)" '{"cpu":"100m","memory":"256Mi"}' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "squid") | .resources.requests' | tail -1)"
assert_has "the inner Docker uses overlay2 (Sysbox gives it a real /var/lib/docker)" \
    '{"name":"AIDC_DOCKER_STORAGE_DRIVER","value":"overlay2"}' "$(dev '.spec.template.spec.containers[0].env')"
assert_has "the session's gh stand-in is told the git container's request folder" \
    '{"name":"AIDC_GIT_REQUESTS","value":"/home/alice/.aidc/git-requests"}' "$(dev '.spec.template.spec.containers[0].env')"
assert_has "and the session knows it is on Kubernetes (group-writable files, for the git container's tidy)" \
    '{"name":"AIDC_BACKEND","value":"kubernetes"}' "$(dev '.spec.template.spec.containers[0].env')"
assert_has "a new session home starts as a copy of the image's (Claude Code lives there), owned by the session user" \
    "cp -a /home/vscode/. /seed/; chown 1000:1000 /seed" "$(dev '[.spec.template.spec.initContainers[] | select(.name == "seed-home") | .command]')"
assert_eq "the repo folder is made as the session user, group-writable (umask 002)" '[{"runAsUser":1000,"runAsGroup":1000},["sh","-c","umask 002 && mkdir -p \"$1\"","sh","/home/alice/code/proj"]]' \
    "$(dev '.spec.template.spec.initContainers[] | select(.name == "repo-dir") | [.securityContext, .command]')"

np() { q "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$1\") | .spec" | tail -1; }
assert_eq "the dev pod may reach only its own session's proxy: squid on 3128, its names responder on 53" \
    '{"podSelector":{"matchLabels":{"aidc/session":"demo","app":"dev"}},"policyTypes":["Ingress","Egress"],"egress":[{"to":[{"podSelector":{"matchLabels":{"aidc/session":"demo","app":"proxy"}}}],"ports":[{"protocol":"TCP","port":3128},{"protocol":"UDP","port":53},{"protocol":"TCP","port":53}]}]}' \
    "$(np demo-dev-only-to-its-proxy)"
assert_eq "the proxy takes connections only from its own dev pod (squid and the names responder)" \
    '[{"from":[{"podSelector":{"matchLabels":{"aidc/session":"demo","app":"dev"}}}],"ports":[{"protocol":"TCP","port":3128},{"protocol":"UDP","port":53},{"protocol":"TCP","port":53}]}]' \
    "$(np demo-proxy-public-only | yq -p=json -o=json -I=0 '.ingress')"
assert_eq "the proxy reaches public addresses only (no cluster, node, LAN or VPN range)" \
    '["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","100.64.0.0/10","127.0.0.0/8"]' \
    "$(np demo-proxy-public-only | yq -p=json -o=json -I=0 '.egress[] | select(.to[0].ipBlock.cidr == "0.0.0.0/0") | .to[0].ipBlock.except')"
assert_eq "...and its only other ways out are Quad9's DNS and the MCP server's taint port" \
    '[[53,53],[7879]]' \
    "$(np demo-proxy-public-only | jq -c '[.egress[] | select(.to[0].ipBlock.cidr != "0.0.0.0/0") | [.ports[].port]]')"
assert_eq "the proxy's DNS is Quad9 only" '["9.9.9.9/32","149.112.112.112/32"]' \
    "$(np demo-proxy-public-only | yq -p=json -o=json -I=0 '[.egress[0].to[].ipBlock.cidr]')"
assert_eq "the proxy pod resolves through Quad9, the only DNS its policy allows (the refresher needs it for the blocklist feeds)" \
    '["None",["9.9.9.9","149.112.112.112"]]' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec | [.dnsPolicy, .dnsConfig.nameservers]' | tail -1)"
assert_eq "the audit volume is on the user's (retained) storage class" '"shared-disk"' "$(pvc "$audit_claim")"
assert_has "the proxy pod seeds squid's folder before squid starts" "seed-squid-etc" \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.initContainers[].name' | tail -1)"
# The seed runs again over the same folder when the pod restarts in place (a node reboot);
# run the rendered command for real, its two folders moved under the scratch directory.
seed_prog=$(q 'select(.kind == "Deployment") | .spec.template.spec.initContainers[] | select(.name == "seed-squid-etc") | .command[3]' \
    | tail -1 | jq -r . | sed -e "s#/etc/squid/#$SCRATCH/squid-etc/#g" -e "s#/seed/#$SCRATCH/squid-seed/#g")
mkdir -p "$SCRATCH/squid-etc" "$SCRATCH/squid-seed"
for f in squid.conf blocklist.txt state-actor-tlds.txt; do echo "image $f" > "$SCRATCH/squid-etc/$f"; done
perl -MFile::Copy -e "$seed_prog"; rc=$?
assert_eq "the seed fills an empty folder: squid's three files and conf.d" "0 image blocklist.txt d" \
    "$rc $(cat "$SCRATCH/squid-seed/blocklist.txt") $([ -d "$SCRATCH/squid-seed/conf.d" ] && echo d)"
echo "refreshed" > "$SCRATCH/squid-seed/blocklist.txt"; chmod 0444 "$SCRATCH/squid-seed/blocklist.txt"
echo "rebuilt squid.conf" > "$SCRATCH/squid-etc/squid.conf"
perl -MFile::Copy -e "$seed_prog" 2>&1; rc=$?
assert_eq "run again after a restart, it keeps the refresher's blocklist (which it may not overwrite) and copies the image's squid.conf again" \
    "0 refreshed rebuilt squid.conf" "$rc $(cat "$SCRATCH/squid-seed/blocklist.txt") $(cat "$SCRATCH/squid-seed/squid.conf")"
assert_has "images come from the cluster's registry at this version" "localhost:5000/aidc/dev-base:" \
    "$(dev '.spec.template.spec.containers[0].image')"

echo "=== session size at create (K8S-19) ==="
res() { dev '.spec.template.spec.containers[] | select(.name == "dev") | .resources'; }
out=$(run create demo --on cluster --cpu 4 --memory 12Gi)
assert_eq "--cpu and --memory set what the session is guaranteed; the limits stay the configured ones" \
    '{"requests":{"cpu":"4","memory":"12Gi"},"limits":{"cpu":"16","memory":"64Gi"}}' "$(res)"
assert_has "create says the size" "size: 4 CPU / 12Gi guaranteed, up to 16 / 64Gi" "$out"
run create demo --on cluster --cpu=500m --memory=512Mi --cpu-limit=2 --memory-limit=1Gi >/dev/null
assert_eq "every flag, in its --flag=value form too" \
    '{"requests":{"cpu":"500m","memory":"512Mi"},"limits":{"cpu":"2","memory":"1Gi"}}' "$(res)"
out=$(run create demo --on cluster --cpu 24)
assert_eq "a request above the configured limit raises the limit to it" \
    '{"requests":{"cpu":"24","memory":"8Gi"},"limits":{"cpu":"24","memory":"64Gi"}}' "$(res)"
assert_has "and says so" "--cpu 24 is above the configured limit 16: the limit is 24 too" "$out"
out=$(run create demo --on cluster --memory 2Gi --memory-limit 1Gi)
assert_has "a request above a limit given with it is refused" "the memory request (2Gi) is above its limit (1Gi)" "$out"
assert_eq "and nothing is applied" "" "$(cat "$K_APPLIED")"
for bad in "--cpu two" "--cpu 0" "--memory 8gb" "--memory -1" "--cpu-limit 1.23456" "--memory"; do
    # shellcheck disable=SC2086  # the flag and its value, split on purpose
    out=$(run create demo --on cluster $bad)
    assert_has "'$bad' is refused before anything is made" "exit=1" "$out"
    assert_eq "  (nothing applied for '$bad')" "" "$(cat "$K_APPLIED")"
done
# Kubernetes' quantity grammar: decimal kilo is a lower-case k; K is not a quantity at all.
# shellcheck disable=SC2016  # expanded by the inner shell
mem() { AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; k8s_memory_bytes "$1"' _ "$1" 2>/dev/null || echo refused; }
assert_eq "512k is 512000 bytes, as Kubernetes reads it" 512000 "$(mem 512k)"
assert_eq "512K is refused (the API server would refuse it partway through a create)" refused "$(mem 512K)"
assert_eq "binary and decimal suffixes up to E and Ei" "1073741824 8000000000 1125899906842624 1000000000000000000" \
    "$(mem 1Gi) $(mem 8G) $(mem 1Pi) $(mem 1E)"
assert_eq "the milli suffix is refused for memory (512m is half a byte, a typo for 512Mi)" refused "$(mem 512m)"
out=$(run create demo --on cluster --memory 512K)
assert_has "--memory 512K is refused before anything is made" "exit=1" "$out"
assert_eq "  (nothing applied)" "" "$(cat "$K_APPLIED")"
out=$(run create demo --on cluster --cpu 2.5)
assert_eq "a fractional CPU count is taken as Kubernetes writes it" '"2.5"' "$(dev '.spec.template.spec.containers[] | select(.name == "dev") | .resources.requests.cpu')"
printf '  cpu: lots\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run create demo --on cluster)
assert_has "a bad size in the config is refused by name too" "cpu request lots is not a quantity" "$out"
sed -i '/^  cpu: lots$/d' "$HOME/.config/aidc/config.yaml"
out=$(K_EXISTS=1 K_SIZED=1 run status demo)
assert_has "status shows the session's size" "size:     4 CPU / 12Gi guaranteed, up to 16 / 32Gi" "$out"

printf 'claude_mode: safe\ntaint_response: notify\n' >> "$HOME/.config/aidc/config.yaml"
run create demo --on cluster >/dev/null
assert_has "the user's config reaches the session (claude_mode)" '{"name":"AIDC_CLAUDE_MODE","value":"safe"}' \
    "$(dev '.spec.template.spec.containers[0].env')"
assert_has "and the policy sidecar (taint_response)" '{"name":"AIDC_TAINT_RESPONSE","value":"notify"}' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "policy") | .env' | tail -1)"
sed -i '/^claude_mode: safe$/d; /^taint_response: notify$/d' "$HOME/.config/aidc/config.yaml"

echo "=== a page with --login: the login is checked, not assumed ==="
# curl stub: every page answers K_CURL without a login.
cat > "$SCRATCH/bin/curl" <<'STUB'
#!/bin/sh
printf '%s' "${K_CURL:-401}"
STUB
chmod +x "$SCRATCH/bin/curl"
cp "$HOME/.config/aidc/config.yaml" "$SCRATCH/config.plain"
printf '  ingress: {domain: pages.example.org, class: web}\n' >> "$HOME/.config/aidc/config.yaml"
out=$(K_CURL=401 run create demo --on cluster --expose 8080 --login)
assert_has "a page that answers 401 without the login is kept, and its login printed" "login for these pages (shown once" "$out"
assert_has "  (the controller read from IngressClass web: Traefik's Middleware)" "kind: Middleware" "$(cat "$K_APPLIED")"
assert_has "  the login is made with create, before the pages are applied" "create -f -|apply -f -" \
    "$(grep -oE '(create|apply) -f -' "$K_LOG" | tail -2 | paste -sd'|' -)"
assert_not_has "  nothing removed" "delete ingress" "$(cat "$K_LOG")"
assert_has "  create succeeds" "exit=0" "$out"
out=$(K_CURL=200 AIDC_K8S_LOGIN_PROBE_WAIT=1 run create demo --on cluster --expose 8080 --login)
assert_has "a page that answers 200 without the login is said, by name and status" \
    "https://demo-alice.pages.example.org/ answered 200 without the login, not 401" "$out"
assert_has "  removed again" "delete ingress -l aidc/session=demo,app=expose" "$(cat "$K_LOG")"
assert_has "  with its login" "delete secret demo-login --ignore-not-found --wait=false" "$(cat "$K_LOG")"
assert_has "  said loudly" "the pages were REMOVED" "$out"
assert_not_has "  its login is never printed (it guards nothing)" "login for these pages" "$out"
assert_not_has "  nor the page offered" "page: https://" "$out"
assert_has "  and create fails" "exit=1" "$out"
assert_has "  though the session itself runs" "session demo runs, but WITHOUT its pages" "$out"
cp "$SCRATCH/config.plain" "$HOME/.config/aidc/config.yaml"

echo "=== the taint webhook (W-M4): the policy sidecar may poke the user's MCP server ==="
out=$(run create demo --on cluster)
pp() { q 'select(.kind == "NetworkPolicy" and .metadata.name == "demo-proxy-public-only") | .spec.egress' | tail -1; }
assert_eq "the proxy pod may reach the MCP server's taint port, by its pods or its Service address, and no other port of it" \
    '{"to":[{"podSelector":{"matchLabels":{"app":"aidc-mcp"}}},{"ipBlock":{"cidr":"10.43.7.7/32"}}],"ports":[{"protocol":"TCP","port":7879}]}' \
    "$(pp | jq -c '.[] | select(.ports[0].port == 7879)')"
assert_eq "...and no other rule names the server" "1" "$(pp | jq '[.[] | select(tostring | test("aidc-mcp|10.43.7.7"))] | length')"
assert_eq "the policy sidecar is told the webhook, by address (the proxy pod has no cluster DNS)" \
    '"http://10.43.7.7:7879/taint"' \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "policy") | .env[] | select(.name == "AIDC_TAINT_WEBHOOK") | .value' | tail -1)"
assert_eq "no other container of the proxy pod is" "" \
    "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name != "policy") | .env[]? | select(.name == "AIDC_TAINT_WEBHOOK") | .name')"
out=$(K_NO_MCP_SVC=1 run create demo --on cluster)
assert_has "exit 0" "exit=0" "$out"
assert_eq "with no MCP server yet, its Service is made first, so the address is stable from now on" \
    '{"name":"aidc-mcp","ports":[7878,7879]}' \
    "$(q 'select(.kind == "Service" and .metadata.name == "aidc-mcp") | {"name": .metadata.name, "ports": [.spec.ports[].port]}' | head -1)"
out=$(K_MCP_SVC_FAIL=1 run create demo --on cluster)
assert_has "a cluster that does not say where the server is stops create" "cannot read your MCP server's Service" "$out"
assert_eq "...before anything of the session is made" "" \
    "$(q 'select((.kind == "StatefulSet" or .kind == "Deployment") and .metadata.labels.app != "image-check") | .metadata.name')"

echo "=== the transcript mirror claim, made by the first create that needs it ==="
out=$(K_NO_TRANSCRIPTS=1 run create demo --on cluster)
assert_has "exit 0" "exit=0" "$out"
assert_eq "the user's mirror claim is made, on the session class" '"scratch"' "$(pvc transcripts)"
assert_eq "it is the user's, not the session's: aidc kill, which deletes by the session label, keeps it" \
    '{"app.kubernetes.io/managed-by":"aidc","aidc/user":"alice"}' \
    "$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "transcripts") | .metadata.labels')"
assert_eq "it is made before the session's pods that mount it" "transcripts" \
    "$(q 'select((.kind == "PersistentVolumeClaim" or .kind == "StatefulSet" or .kind == "Deployment") and .metadata.labels.app != "image-check") | .metadata.name' | head -1 | tr -d '"')"
out=$(K_NO_TRANSCRIPTS=1 K_TRANSCRIPTS_READ_FAIL=1 run create demo --on cluster)
assert_has "a cluster that does not say whether the claim is there stops create" \
    "cannot read the transcript mirror claim in aidc-u-alice: the cluster did not answer" "$out"
assert_eq "and nothing of the session is made" "" \
    "$(q 'select((.kind == "StatefulSet" or .kind == "Deployment") and .metadata.labels.app != "image-check") | .metadata.name')"

out=$(K_NO_TRANSCRIPTS=1 K_TRANSCRIPTS_APPLY_FAIL=1 run create demo --on cluster)
assert_has "a mirror claim the cluster does not take stops create" \
    "could not make the transcript mirror claim in aidc-u-alice" "$out"
assert_eq "...before anything of the session is made" "" \
    "$(q 'select((.kind == "StatefulSet" or .kind == "Deployment") and .metadata.labels.app != "image-check") | .metadata.name')"

echo "=== Claude: the user's claude-config claim, and the account broker at create ==="
out=$(K_NO_CLAUDE_CONFIG=1 run create demo --on cluster)
assert_has "exit 0" "exit=0" "$out"
assert_eq "the user's claude-config claim is made when missing, on the session class" '"scratch"' "$(pvc claude-config)"
assert_eq "it is the user's, not the session's (kill's label delete keeps it)" \
    '{"app.kubernetes.io/managed-by":"aidc","aidc/user":"alice"}' \
    "$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "claude-config") | .metadata.labels' | head -1)"
out=$(K_BROKER=1 run create demo --on cluster)
log=$(cat "$K_LOG")
assert_has "with a broker running, create has it write the session's credentials" \
    "exec deployment/claude-broker -c broker -- claude-broker session demo" "$log"
ready_line=$(grep -n 'claude-broker session demo' "$K_LOG" | head -n1 | cut -d: -f1)
sts_line=$(grep -n 'apply -f -' "$K_LOG" | tail -n1 | cut -d: -f1)
assert_eq "...before the dev pod (its Claude starts logged in)" "yes" "$([ "${ready_line:-99}" -lt "${sts_line:-0}" ] && echo yes)"
assert_has "...and says so" "demo uses your account broker's active account" "$out"
out=$(K_BROKER=1 K_BROKER_EXEC_FAIL=1 run create demo --on cluster)
assert_has "a broker that does not answer does not stop create" "session demo is ready" "$out"
assert_has "...it is said" "did not answer for demo" "$out"

echo "=== the long-lived token, the stopgap with no broker (aidc claude-token) ==="
printf 'sk-ant-oat01-testtoken\n' > "$HOME/.config/aidc/claude-oauth-token"
out=$(run create demo --on cluster)
assert_has "with no broker, the token this machine holds is the session's" "demo uses your long-lived token" "$out"
assert_eq "it is the session's own Secret, made from stdin (never on a command line)" \
    '["demo-claude-token","demo","sk-ant-oat01-testtoken"]' \
    "$(q 'select(.kind == "Secret") | [.metadata.name, .metadata.labels["aidc/session"], .stringData.token]')"
assert_not_has "...the token is on no command line" "sk-ant-oat01" "$(cat "$K_LOG")"
assert_has "the dev container takes it as CLAUDE_CODE_OAUTH_TOKEN from that Secret" \
    '{"name":"CLAUDE_CODE_OAUTH_TOKEN","valueFrom":{"secretKeyRef":{"name":"demo-claude-token","key":"token"}}}' \
    "$(dev '.spec.template.spec.containers[0].env')"
out=$(K_BROKER=1 run create demo --on cluster)
assert_eq "with a broker running, no token is handed on (it would override the broker's credentials)" "" \
    "$(q 'select(.kind == "Secret") | .metadata.name')"
assert_not_has "...nor in the dev pod" "CLAUDE_CODE_OAUTH_TOKEN" "$(dev '.spec.template.spec.containers[0].env')"
out=$(AIDC_MCP_BACKEND=kubernetes run create demo --on cluster)
assert_eq "the user's MCP server's create never hands one on" "" "$(q 'select(.kind == "Secret") | .metadata.name')"
# Another aidc user's session (CLI-32) is worked in by others: nothing of this person's own Claude.
printf '{"oauthAccount":{"emailAddress":"me"},"theme":"mine-only","projects":{}}\n' > "$HOME/.claude.json"
out=$(run create demo --on cluster)
assert_has "this machine's Claude state reaches this user's own session" "mine-only" "$(cat "$K_STATE_SEED")"
rm -f "$K_STATE_SEED"
out=$(K_SETTINGS='claude_mode: plan' run create demo --user team)
assert_has "another user's session is made in their area" "creating session demo in aidc-u-team" "$out"
assert_has "...with their settings" "claude_mode=plan" "$out"
assert_not_has "...without this machine's Claude token" "sk-ant-oat01" "$(cat "$K_APPLIED")"
assert_eq "...no token Secret at all" "" "$(q 'select(.kind == "Secret") | .metadata.name')"
assert_eq "...nor this machine's Claude state: only that onboarding is done and the folder trusted" "hasCompletedOnboarding projects" \
    "$(jq -r 'keys | join(" ")' "$K_STATE_SEED")"
out=$(K_SETTINGS='claude_mode: plan' run create demo --user team --conversation latest)
assert_has "...and it takes up no conversation of this person's" "one of your own conversations" "$out"
assert_eq "...nothing is made" "" "$(cat "$K_APPLIED")"
rm -f "$HOME/.claude.json"
printf 'not-a-token\n' > "$HOME/.config/aidc/claude-oauth-token"
out=$(run create demo --on cluster)
assert_has "a file that holds no token is said, and the session logs in itself" "does not hold a token" "$out"
rm -f "$HOME/.config/aidc/claude-oauth-token"
out=$(run create demo --on cluster)
assert_not_has "with no token, no Secret" "Secret" "$(cat "$K_APPLIED")"
out=$(K_EXISTS=1 run kill demo --on cluster)
assert_has "kill removes the session's token Secret by name" "delete secret demo-claude-token --ignore-not-found" "$(cat "$K_LOG")"

echo "=== create refusals ==="
out=$(K_NO_DENY=1 run create demo --on cluster)
assert_has "a namespace without its default-deny is refused, with the fix" "run \`aidc user add alice\` again" "$out"
out=$(run create 9lives --on cluster)
assert_has "a name a Kubernetes Service cannot take is refused" "starts with a letter" "$out"
assert_eq "and nothing was applied for it" "" "$(cat "$K_APPLIED")"
out=$(K_NO_DISK=1 run create demo --on cluster)
assert_has "no user disk: says to run aidc user add" "run \`aidc user add alice\` first" "$out"
out=$(K_DISK_PHASE=Pending run create demo --on cluster)
assert_has "a disk that is not bound yet is said as such, not as missing" "your disk in aidc-u-alice is Pending" "$out"
out=$(K_READ_FAIL=1 run create demo --on cluster)
assert_has "a cluster that does not answer the disk read is said so, never 'no disk'" "cannot read your disk in aidc-u-alice: the cluster did not answer" "$out"
assert_not_has "and not taken for a missing disk" "aidc user add" "$out"
assert_has "and create stops" "exit=1" "$out"
assert_eq "applying nothing" "" "$(cat "$K_APPLIED")"
# The disk read answers, the next ones do not: each read is checked on its own.
cat > "$SCRATCH/bin/kubectl-wrap" <<'WRAP'
#!/bin/sh
case "$*" in *"get pvc disk"*) printf 'Bound'; exit 0 ;; esac
case "$*" in *"get ${K_FAIL_WHAT:-none} "*) echo 'Unable to connect to the server' >&2; exit 1 ;; esac
exec "$(dirname "$0")/kubectl.real" "$@"
WRAP
mv "$SCRATCH/bin/kubectl" "$SCRATCH/bin/kubectl.real"; mv "$SCRATCH/bin/kubectl-wrap" "$SCRATCH/bin/kubectl"; chmod +x "$SCRATCH/bin/kubectl"
out=$(K_FAIL_WHAT="networkpolicy default-deny" run create demo --on cluster)
assert_has "a failed default-deny read is 'did not answer', never 'has no default-deny'" "cannot read the default-deny NetworkPolicy in aidc-u-alice: the cluster did not answer" "$out"
assert_not_has "(not the missing-policy advice)" "has no default-deny" "$out"
out=$(K_FAIL_WHAT="service demo-proxy" run create demo --on cluster)
assert_has "a failed read of the proxy's address is 'did not answer', never 'has no address'" \
    "cannot read the proxy Service's address in aidc-u-alice: the cluster did not answer (Unable to connect to the server)" "$out"
assert_not_has "(not the no-address message)" "has no address" "$out"
out=$(K_FAIL_WHAT="deployment demo-proxy" run create demo --on cluster)
assert_has "a failed read of the session is 'did not answer', and creates nothing" "cannot read session 'demo' in aidc-u-alice: the cluster did not answer" "$out"
assert_eq "nothing applied" "" "$(cat "$K_APPLIED")"
mv "$SCRATCH/bin/kubectl.real" "$SCRATCH/bin/kubectl"
out=$(K_EXISTS=1 run create demo --on cluster)
assert_has "an existing session is refused" "session 'demo' already exists" "$out"
# Claims of a session of the same name, still being deleted after a kill: the new session's
# claims would bind to nothing new and its pods would wait for claims that go away (seen live).
out=$(K_LEFTOVER=1 run create demo --on cluster)
assert_has "a create while an earlier session's claims are still there is refused, saying why" \
    "the claims of an earlier session 'demo' are still there" "$out"
assert_eq "  and applies nothing" "" "$(cat "$K_APPLIED")"
assert_not_has "  without waiting for claims nobody is deleting" "waiting for the storage" "$out"
out=$(K_LEFTOVER=going AIDC_K8S_CLAIMS_WAIT=2 run create demo --on cluster)
assert_has "claims being deleted are waited for, and refused when they stay" "the claims of an earlier session 'demo' are still there" "$out"
assert_has "  saying it waits" "waiting for the storage of the earlier session 'demo' to be deleted" "$out"
assert_eq "  and nothing is applied" "" "$(cat "$K_APPLIED")"
printf '1\n1\n' > "$SCRATCH/leftover-reads"
out=$(K_LEFTOVER=file K_LEFTOVER_READS="$SCRATCH/leftover-reads" run create demo --on cluster)
assert_has "...and once they are gone the session is made" "session demo is ready" "$out"
out=$(: > "$K_APPLIED"; cd / && "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_has "a create run outside the home directory is refused (the session starts at the same place on the disk)" \
    "run aidc create from under your home directory" "$out"
assert_eq "and applies nothing" "" "$(cat "$K_APPLIED")"
out=$(run create demo --on cluster --workspace /tmp)
assert_has "--workspace is refused with the reason (the session sees the whole disk)" \
    "--workspace is not used on a cluster: the session sees your whole disk" "$out"
assert_has "...pointing at --repo, the way to name the repo to work in" "with --repo <owner/name or your local copy>" "$out"
assert_has "...and create stops" "exit=1" "$out"
assert_eq "...applying nothing" "" "$(cat "$K_APPLIED")"
for args in "--egress direct" "--egress=proxied"; do
    # shellcheck disable=SC2086  # the flag and its value
    out=$(run create demo --on cluster $args)
    assert_has "${args} is refused with the reason (the NetworkPolicy lockdown is always on)" \
        "--egress is Docker's: a cluster session's NetworkPolicy lockdown is always on" "$out"
    assert_has "...and create stops" "exit=1" "$out"
    assert_eq "...applying nothing" "" "$(cat "$K_APPLIED")"
done
out=$(run create demo --on cluster --no-such-flag)
assert_has "a genuinely unknown flag is refused as unknown, by name" "unknown flag: --no-such-flag" "$out"
assert_not_has "...not as something to come" "yet" "$out"
assert_eq "...applying nothing" "" "$(cat "$K_APPLIED")"
out=$(run create demo --on cluster --egress-tcp db.example:5432)
assert_not_has "--egress-tcp is not taken for --egress" "--egress is Docker's" "$out"
# For one create: self.example.org is this machine (127.0.1.1 in /etc/hosts), and this machine
# sends from 10.0.23.7 (getent and ip stubs, ahead of the rest of PATH for that run only).
mkdir -p "$SCRATCH/lo-bin"
printf '#!/bin/sh\n[ "$2" = self.example.org ] && { echo "127.0.1.1 STREAM self.example.org"; exit 0; }\nPATH=$(printf "%%s" "$PATH" | sed "s|[^:]*lo-bin:||"); exec getent "$@"\n' > "$SCRATCH/lo-bin/getent"
printf '#!/bin/sh\ncase "$*" in "-4 route get "*) echo "$4 via 10.0.23.1 dev eth0 src 10.0.23.7 uid 1000" ;; "-4 -o addr show") echo "2: eth0    inet 10.0.23.7/24 brd 10.0.23.255 scope global eth0" ;; esac\n' > "$SCRATCH/lo-bin/ip"
chmod +x "$SCRATCH/lo-bin/getent" "$SCRATCH/lo-bin/ip"
stub_uname_linux "$SCRATCH/lo-bin"
out=$(PATH="$SCRATCH/lo-bin:$PATH" K_API_SERVER=https://192.0.2.20:6443 run create demo --on cluster --egress-tcp self.example.org:443)
assert_has "a declared relay to a name for this machine (loopback in /etc/hosts): made, not refused" "session demo is ready" "$out"
assert_has "...to the address the cluster reaches this machine at" "TCP:10.0.23.7:443" "$(cat "$K_APPLIED")"
assert_not_has "...never loopback" "TCP:127.0.1.1" "$(cat "$K_APPLIED")"

echo "=== create at parity with Docker: repo config trust, resume ==="
REPO_CFG="$HOME/code/proj/.aidc/config.yaml"
mkdir -p "$HOME/code/proj/.aidc"
printf 'dns_servers:\n  - 10.0.0.53\nclaude_resume: false\n' > "$REPO_CFG"
resume_env() { q 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "AIDC_CLAUDE_RESUME") | .value' | tail -1 | tr -d '"'; }
out=$(run create demo --on cluster)
assert_has "a repo config's widening setting is listed and not applied without --trust-repo-config" \
    "dns_servers: 10.0.0.53" "$out"
assert_eq "...so squid keeps Quad9" "0" "$(grep -c '10.0.0.53' "$K_APPLIED")"
assert_eq "a repo's claude_resume: (a safe key) applies, as on Docker" "false" "$(resume_env)"
messages_env() { q 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "AIDC_MESSAGES") | .value' | tail -1 | tr -d '"'; }
assert_eq "no messaging service set: Claude gets no tools for it" "" "$(messages_env)"
assert_not_has "...and no word of it" "messages:" "$out"
mkdir -p "$HOME/.config/aidc/synced"; printf 'url: https://messages.test\n' > "$HOME/.config/aidc/synced/messages.yaml"
out=$(run create demo --on cluster)
assert_eq "one set: it gets them" "1" "$(messages_env)"
assert_has "...and not signed in to it, the session is made, saying so" "messages: none in demo yet: this machine is not signed in to messages: aidc login messages" "$out"
assert_has "......ready" "session demo is ready" "$out"
rm "$HOME/.config/aidc/synced/messages.yaml"
out=$(run create demo --on cluster --trust-repo-config)
assert_not_has "--trust-repo-config is taken on the cluster" "not supported on a cluster" "$out"
assert_has "...and the create completes" "session demo is ready" "$out"
assert_not_has "...with nothing set aside" "NOT applied" "$out"
assert_eq "...and the repo's dns_servers: applied (squid resolves through it)" '["10.0.0.53"]' \
    "$(q 'select(.kind == "Deployment" and .metadata.labels.app == "proxy") | .spec.template.spec.dnsConfig.nameservers' | tail -1)"
out=$(run create demo --on cluster --resume)
assert_has "--resume is taken and said" "claude resume: true (from the command line)" "$out"
assert_eq "...and overrides claude_resume: false" "true" "$(resume_env)"
rm -f "$REPO_CFG"
out=$(run create demo --on cluster --no-resume)
assert_eq "--no-resume overrides the default (true)" "false" "$(resume_env)"
out=$(run create demo --on cluster)
assert_eq "with neither, the default stays: resume" "true" "$(resume_env)"
conv_env() { q 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "AIDC_CLAUDE_CONVERSATION") | .value' | tail -1 | tr -d '"'; }
assert_eq "...and no conversation is named" "" "$(conv_env)"
: > "$K_APPLIED"
out=$(run create demo --on cluster --conversation latest)
assert_has "--conversation latest with none on this machine: refused" "no conversation of this repo" "$out"
assert_eq "...before anything is made" "" "$(cat "$K_APPLIED")"
start_path=$(run create demo --on cluster >/dev/null; q 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "AIDC_REPO_PATH") | .value' | tail -1 | tr -d '"')
CONV_DIR="$HOME/.claude/projects/$(printf '%s' "$start_path" | LC_ALL=C sed 's/[^a-zA-Z0-9]/-/g')"
mkdir -p "$CONV_DIR"; printf '{"type":"user"}\n' > "$CONV_DIR/c-1.jsonl"
out=$(run create demo --on cluster --conversation latest)
assert_eq "--conversation latest: this machine's newest of the repo, with its size" "c-1:16" "$(conv_env)"
out=$(run create demo --on cluster --conversation latest --no-resume)
assert_has "--conversation with --no-resume: refused" "say opposite things" "$out"
rm -rf "$CONV_DIR"

echo "=== create at parity: --repo, or the working copy it is run in, as on Docker ==="
started_in() { q 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "AIDC_REPO_PATH") | .value' | tr -d '"'; }
: > "$REPO_ADD_LOG"
out=$(run create demo --on cluster)
assert_eq "run in a plain folder: no repo is cloned" "" "$(cat "$REPO_ADD_LOG")"
assert_eq "...and the session starts at that folder's place on the disk, as before" /home/alice/code/proj "$(started_in)"
: > "$REPO_ADD_LOG"
out=$(run create demo --on cluster --repo owner/app)
assert_eq "--repo owner/name: the git container clones it to /home/<user>/<name> first" \
    "owner/app --path /home/alice/app" "$(cat "$REPO_ADD_LOG")"
assert_eq "...and the session starts in it" /home/alice/app "$(started_in)"
assert_eq "...with no folder made on this machine for it" "" "$(ls -d "$HOME/app" 2>/dev/null)"
assert_has "...ending with the one command to get in" "attach: aidc attach demo" "$out"
assert_has "...saying where" "repo: owner/app at /home/alice/app on your disk" "$out"
: > "$REPO_ADD_LOG"
out=$(run create demo --on cluster --repo https://github.com/owner/app.git)
assert_eq "--repo as a GitHub URL: the same" "owner/app --path /home/alice/app" "$(cat "$REPO_ADD_LOG")"
WC="$HOME/src/tool"
mkdir -p "$WC/sub" && git -C "$WC" init -q && git -C "$WC" remote add origin git@github.com:o/tool.git
: > "$REPO_ADD_LOG"
out=$(run create demo --on cluster --repo "$WC")
assert_eq "--repo a local working copy: its GitHub repo, at the same path under home" \
    "o/tool --path /home/alice/src/tool" "$(cat "$REPO_ADD_LOG")"
assert_eq "...and the session starts there" /home/alice/src/tool "$(started_in)"
: > "$REPO_ADD_LOG"
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$WC/sub" && "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_eq "run inside a local working copy, no --repo: that repo is taken" \
    "o/tool --path /home/alice/src/tool" "$(cat "$REPO_ADD_LOG")"
assert_eq "...the session starting in the same folder of the clone" /home/alice/src/tool/sub "$(started_in)"
assert_eq "...with nothing made on this machine for it" "sub" "$(ls "$WC")"
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$WC/sub" && K_REPO_ADD_FAIL=1 "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_has "run inside a working copy whose clone cannot be made (no git container, say): the create goes on" "exit=0" "$out"
assert_has "...warning why, and how to get the repo later" "WARNING: could not put o/tool on your disk (above); the session starts at this folder's place on the disk instead" "$out"
assert_eq "...the session at that folder's place on the disk, as before --repo existed" /home/alice/src/tool/sub "$(started_in)"
CONV_DIR="$HOME/.claude/projects/-home-alice-src-tool-sub"
mkdir -p "$CONV_DIR"; printf '{"type":"user"}\n' > "$CONV_DIR/c-1.jsonl"
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$WC/sub" && K_REPO_ADD_FAIL=1 "$AIDC_ROOT/scripts/aidc" create demo --on cluster --conversation c-1 2>&1 </dev/null; echo "exit=$?")
assert_has "...but not with --conversation: a conversation about files that are not there is refused" "--conversation is that repo's; nothing of the session was made" "$out"
assert_eq "...nothing of the session made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
rm -rf "$CONV_DIR"
mkdir -p "$WC/we\"ird"
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$WC/we\"ird" && K_REPO_ADD_FAIL=1 "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_has "a fallback start folder with a quote in its name is refused like any other" "may not contain quotes, backslashes or newlines" "$out"
assert_eq "...nothing of the session made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
rmdir "$WC/we\"ird"
ln -s "$WC/sub" "$HOME/sub-link"
: > "$REPO_ADD_LOG"
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$HOME/sub-link" && "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_eq "run from a folder of the working copy reached through a symlink: still that folder of the clone" \
    /home/alice/src/tool/sub "$(started_in)"
rm -f "$HOME/sub-link"
git -C "$WC" remote set-url origin https://gitlab.example.com/o/tool.git
: > "$REPO_ADD_LOG"
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$WC/sub" && "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_has "run inside a working copy that is not from GitHub, no --repo: said why its repo is not used" \
    "this folder's repo is not used:" "$out"
assert_eq "...nothing cloned, the session at the folder's place as before" "|/home/alice/src/tool/sub" "$(cat "$REPO_ADD_LOG")|$(started_in)"
: > "$REPO_ADD_LOG"
out=$(run create demo --on cluster --repo "$WC")
assert_has "a working copy from somewhere other than GitHub is refused, saying why" "not GitHub: the cluster gets a repo from GitHub" "$out"
assert_eq "...nothing cloned" "" "$(cat "$REPO_ADD_LOG")"
assert_eq "...nothing of the session made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
out=$(run create demo --on cluster --repo not/a/repo/at/all)
assert_has "--repo that is neither a working copy nor a GitHub repo is refused" "neither a local working copy nor a GitHub repo" "$out"
: > "$REPO_ADD_LOG"
out=$(K_IMAGES=missing run create demo --on cluster --repo owner/app)
assert_has "a --repo create that is refused for its images..." "images are not in the cluster's registry" "$out"
assert_eq "...never clones first" "" "$(cat "$REPO_ADD_LOG")"
: > "$REPO_ADD_LOG"
out=$(AIDC_MCP_BACKEND=kubernetes K_REPOS="owner/app" K_REPO_STATE="repo https://github.com/owner/app" run create demo --on cluster --repo owner/app)
assert_eq "made by the MCP server (no rights to clone): a repo on the disk is used as it is" "" "$(cat "$REPO_ADD_LOG")"
assert_eq "...the session starting in it" /home/alice/app "$(started_in)"
out=$(AIDC_MCP_BACKEND=kubernetes K_ENC=yes K_REPOS="owner/app" K_REPO_STATE="repo https://github.com/owner/app" run create demo --on cluster --repo owner/app)
assert_has "...one that requires encryption is refused where the cluster does not show it" "owner/app requires encrypted storage" "$out"
assert_eq "...nothing of the session made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
out=$(AIDC_MCP_BACKEND=kubernetes K_ENC=yes K_DECLARED=1 K_REPOS="owner/app" K_REPO_STATE="repo https://github.com/owner/app" run create demo --on cluster --repo owner/app)
assert_eq "...and made where an admin declared the storage encrypted" /home/alice/app "$(started_in)"
git -C "$WC" remote set-url origin https://github.com/o/tool.git
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$WC/sub" && K_REPO_ADD_FAIL=3 "$AIDC_ROOT/scripts/aidc" create demo --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_has "a folder's own repo refused for its encryption: no session at the folder's place instead" "nothing of the session was made" "$out"
assert_eq "...none made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
cp "$HOME/.config/aidc/config.yaml" "$SCRATCH/cfg.enc"; echo 'require_encryption: true' >> "$HOME/.config/aidc/config.yaml"
out=$(run create demo --on cluster)
assert_has "the user's config asks for every session" "requires encrypted storage" "$out"
assert_eq "...none made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
mv "$SCRATCH/cfg.enc" "$HOME/.config/aidc/config.yaml"
out=$(AIDC_MCP_BACKEND=kubernetes K_REPOS="other/repo" run create demo --on cluster --repo owner/app)
assert_has "...one not on the disk is refused, saying how to add it" "owner/app is not at /home/alice/app on your disk: add it once from your machine" "$out"
out=$(AIDC_MCP_BACKEND=kubernetes K_REPOS="owner/app" K_REPO_STATE="empty" run create demo --on cluster --repo owner/app)
assert_has "...one on the list but cloned somewhere else (repo add --path) is refused, not started in an empty folder" \
    "owner/app is not at /home/alice/app on your disk" "$out"
assert_eq "...nothing of the session made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
out=$(AIDC_MCP_BACKEND=kubernetes K_REPOS="owner/app" K_REPO_STATE="unknown (the git container did not answer: x)" run create demo --on cluster --repo owner/app)
assert_has "...the git container not answering is said as that" "could not ask the git container what is at /home/alice/app" "$out"
assert_not_has "...not as a repo to add (it may well be there)" "add it once" "$out"
assert_eq "...nothing of the session made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
assert_eq "...nothing of the session made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
# The server in the cluster has only the CLI its image carries, not this tree: the four commands it
# runs, from that copy (issue 136: create died on a file the image did not have).
staged=$(bash -c '. "$1/scripts/lib/common.sh" && aidc_build_context aidc/mcp:t "$1/mcp" && printf "%s|%s" "$AIDC_BUILD_CONTEXT" "$AIDC_BUILD_STAGE"' _ "$AIDC_ROOT")
mv "${staged%|*}/aidc" "$SCRATCH/image-aidc"; rm -rf "${staged#*|}"
out=$(CLI_ROOT="$SCRATCH/image-aidc" AIDC_MCP_BACKEND=kubernetes K_REPOS="owner/app" K_REPO_STATE="repo https://github.com/owner/app" run create demo --profile multi --repo owner/app --on cluster)
assert_has "the CLI in the mcp image creates a session" "session demo is ready" "$out"
assert_eq "...in its repo" /home/alice/app "$(started_in)"
for v in "status demo" list "kill demo"; do
    # shellcheck disable=SC2086  # a verb and its session
    out=$(CLI_ROOT="$SCRATCH/image-aidc" AIDC_MCP_BACKEND=kubernetes K_EXISTS=1 run $v --on cluster)
    assert_has "...and runs aidc ${v}" "exit=0" "$out"
done
out=$(K_REPO_ADD_FAIL=1 run create demo --on cluster --repo owner/app)
assert_has "a clone that fails stops the create" "could not put owner/app on your disk" "$out"
assert_eq "...before anything of the session is made" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
rm -rf "$HOME/src"

echo "=== create at parity: this version's images, checked before anything is applied ==="
# Stopped while the check waits, its Deployment goes with it (lib.sh, k8s_images_check's own trap).
: > "$K_APPLIED"; : > "$K_LOG"
# In its own process group, signalled as a whole, as a terminal's Ctrl-C or hang-up does.
(cd "$HOME/code/proj" && K_IMAGES=pending AIDC_K8S_IMAGE_CHECK_WAIT=300 exec setsid "$AIDC_ROOT/scripts/aidc" create demo --on cluster > "$SCRATCH/stop.out" 2>&1 </dev/null) &
stop_pid=$!
for _ in $(seq 1 100); do grep -q 'name: demo-image-check' "$K_APPLIED" 2>/dev/null && break; sleep 0.2; done
sleep 0.5
# bash runs its trap once the command in the foreground (the check's sleep between looks) returns,
# so wait for it.
kill -TERM -- "-$stop_pid" 2>/dev/null
for _ in $(seq 1 100); do grep -q 'delete deployment demo-image-check --ignore-not-found --wait=false' "$K_LOG" && break; sleep 0.2; done
wait "$stop_pid" 2>/dev/null
assert_has "a create stopped while the image check waits removes the check" \
    "delete deployment demo-image-check --ignore-not-found --wait=false" "$(cat "$K_LOG")"
assert_eq "...and makes nothing of the session" "" "$(q 'select(.kind == "StatefulSet") | .metadata.name')"
VER=$(head -n1 "$AIDC_ROOT/VERSION")
out=$(run create demo --on cluster)
assert_eq "the first thing applied is the image check" "demo-image-check" \
    "$(q '.metadata.name' | head -1 | tr -d '"')"
assert_eq "...one container per image a session runs, each at this version, pulled as the session's are" \
    "localhost:5000/aidc/forwarder:${VER} Always,localhost:5000/aidc/squid:${VER} Always,localhost:5000/aidc/refresher:${VER} Always,localhost:5000/aidc/policy:${VER} Always,localhost:5000/aidc/audit:${VER} Always,localhost:5000/aidc/dev-base:${VER} Always" \
    "$(q 'select(.metadata.name == "demo-image-check") | .spec.template.spec.containers[] | .image + " " + .imagePullPolicy' | tr -d '"' | paste -sd, -)"
assert_eq "...on the nodes sessions land on (the runtime class's selector, the config's tolerations)" 'n1 role' \
    "$(q 'select(.metadata.name == "demo-image-check") | .spec.template.spec | .nodeSelector["kubernetes.io/hostname"] + " " + .tolerations[0].key' | tr -d '"')"
assert_eq "...the session's images are the ones checked" "" \
    "$(q 'select(.kind == "StatefulSet" or (.kind == "Deployment" and .metadata.labels.app != "image-check")) | .spec.template.spec | (.containers[], .initContainers[]?) | .image' | tr -d '"' | grep '/aidc/' | sed 's#.*/aidc/##; s#:.*##' | sort -u | grep -vxE 'forwarder|squid|refresher|policy|audit|dev-base')"
assert_has "...and removed once it answered" "delete deployment demo-image-check" "$(cat "$K_LOG")"
assert_eq "...a check an interrupted create left goes first, so it cannot answer for this one" \
    "delete deployment demo-image-check --ignore-not-found" \
    "$(grep -m1 -oE 'delete deployment demo-image-check --ignore-not-found|apply -f -' "$K_LOG")"
assert_has "...saying the images are there" "images: aidc ${VER}'s are in the cluster's registry" "$out"
out=$(K_IMAGES=missing run create demo --on cluster)
assert_has "an image the cluster cannot pull stops create" "exit=1" "$out"
assert_has "...naming it and why" "cannot pull localhost:5000/aidc/squid:${VER}: rpc error" "$out"
assert_has "...and the fix" "run aidc k8s build" "$out"
assert_eq "...having applied nothing but the check" "demo-image-check" "$(q '.metadata.name' | tr -d '"' | paste -sd, -)"
assert_has "...which is removed" "delete deployment demo-image-check" "$(cat "$K_LOG")"
out=$(K_IMAGES=pending AIDC_K8S_IMAGE_CHECK_WAIT=2 run create demo --on cluster)
assert_has "no answer in time is said, not taken for missing" "images: no answer within 2s for forwarder squid refresher policy audit dev-base" "$out"
assert_has "...and the create goes on" "session demo is ready" "$out"

echo "=== create at parity: freeze needs the user's MCP server; Docker-only settings ==="
out=$(run create demo --on cluster)
assert_has "freeze (the default) with no MCP server running: one warning, naming the start" \
    "WARNING: taint_response is freeze, but your MCP server is not running: a tainted session is not frozen until it is (aidc mcp start --on cluster)" "$out"
assert_has "...and the create goes on" "session demo is ready" "$out"
out=$(K_MCP_RUNNING=1 run create demo --on cluster)
assert_not_has "a running MCP server: no warning" "WARNING: taint_response is freeze" "$out"
out=$(K_MCP_READ_FAIL=1 run create demo --on cluster)
assert_has "a cluster that does not say: the warning says so, never 'not running'" \
    "whether your MCP server runs is unknown (the cluster did not answer" "$out"
# SEC-11: a config value cannot add an object to what is applied.
printf 'claude_mode: "plan\\"}\\n---\\nkind: ClusterRoleBinding\\n#"\n' > "$REPO_CFG"
: > "$K_APPLIED"; out=$(run create demo --on cluster)
assert_has "a repo's claude_mode with lines of its own: refused" "claude_mode holds a value it cannot have" "$out"
assert_eq "...and nothing is applied" "" "$(cat "$K_APPLIED")"
rm -f "$REPO_CFG"
out=$(run create demo --on cluster --profile $'go"}\n---\nkind: X')
assert_has "a --profile that is none is refused, as on Docker" "invalid profile" "$out"
out=$(K_SETTINGS=$'claude_mode: plan\nnotify_webhook: "https://x\\"}\\n---\\nkind: ClusterRoleBinding"\nprofile: "go\\nkind: X"' run create demo --user team)
assert_has "settings kept on the cluster: the create goes on" "session demo is ready" "$out"
assert_not_has "...without the object their webhook carries" "ClusterRoleBinding" "$(cat "$K_APPLIED")"
assert_not_has "...or their profile" "kind: X" "$(cat "$K_APPLIED")"
printf 'taint_response: freez\n' > "$REPO_CFG"
: > "$K_APPLIED"; out=$(run create demo --on cluster --trust-repo-config)
assert_has "a misspelt taint_response is refused, as on Docker" "invalid taint_response 'freez'" "$out"
assert_eq "...and nothing is applied" "" "$(cat "$K_APPLIED")"
printf 'taint_response: log\n' > "$REPO_CFG"
out=$(run create demo --on cluster --trust-repo-config)
assert_not_has "taint_response log: no warning" "WARNING: taint_response" "$out"
rm -f "$REPO_CFG"
out=$(AIDC_MCP_BACKEND=kubernetes run create demo --on cluster)
assert_not_has "the MCP server creating the session is not warned it is not running" "WARNING: taint_response" "$out"
assert_not_has "no share_* in any config: nothing said of them" "not used on a cluster" "$out"
cp "$HOME/.config/aidc/config.yaml" "$SCRATCH/config.keep"
printf 'share_plugins: true\n' >> "$HOME/.config/aidc/config.yaml"
printf 'share_scratchpad: true\n' > "$REPO_CFG"
out=$(run create demo --on cluster --trust-repo-config)
assert_has "share_plugins and share_scratchpad turned on in a config: said once, with why" \
    "share_plugins and share_scratchpad (in your config) not used on a cluster: they bind folders of this machine into a Docker session, and a cluster session runs on another machine" "$out"
out=$(run create demo --on cluster)
assert_has "a repo's share_scratchpad: true without --trust-repo-config is not named (it is set aside)" \
    "share_plugins (in your config) not used" "$out"
printf 'share_scratchpad: false\n' > "$REPO_CFG"
out=$(run create demo --on cluster)
assert_has "...one turned off is not named" "share_plugins (in your config) not used" "$out"
assert_has "...and the create goes on" "session demo is ready" "$out"
printf 'share_plugins: false\n' > "$REPO_CFG"
out=$(run create demo --on cluster)
assert_not_has "a global true turned off by the project's false: not named (the merged value is off)" \
    "not used on a cluster" "$out"
cp "$SCRATCH/config.keep" "$HOME/.config/aidc/config.yaml"
printf 'share_plugins: true\n' > "$REPO_CFG"
out=$(run create demo --on cluster)
assert_not_has "a repo's true without --trust-repo-config: not named (set aside, not on)" \
    "not used on a cluster" "$out"
out=$(run create demo --on cluster --trust-repo-config)
assert_has "...with --trust-repo-config: named" "share_plugins (in your config) not used on a cluster" "$out"
rm -f "$REPO_CFG"
out=$(run create demo --on cluster)
assert_not_has "set in no config (the defaults are true): not named" "not used on a cluster" "$out"

echo "=== aidc kill --on cluster ==="
out=$(K_EXISTS=1 run kill demo --on cluster)
log=$(cat "$K_LOG")
assert_has "kill finalizes the audit first (last sweep, killed_at)" "exec pod/demo-proxy-abc -c audit -- /usr/local/bin/finalize.sh" "$log"
assert_has "kill removes the session's objects by its label" \
    "delete statefulset,deployment,service,networkpolicy,configmap -l aidc/session=demo" "$log"
assert_has "kill removes the session's volumes except the kept audit" "delete pvc -l aidc/session=demo,aidc/kept!=audit" "$log"
assert_has "and says where the audit is" "its audit trail is kept in demo-audit-20261124050000" "$out"
finalize_line=$(grep -n 'finalize.sh' "$K_LOG" | head -n1 | cut -d: -f1)
delete_line=$(grep -n 'delete statefulset' "$K_LOG" | head -n1 | cut -d: -f1)
assert_eq "the audit is finalized before anything is deleted" "yes" "$([ "${finalize_line:-99}" -lt "${delete_line:-0}" ] && echo yes)"
annotate=$(grep 'annotate persistentvolumeclaim/demo-audit-20261124050000' "$K_LOG")
assert_has "kill records the trail's size after the final sweep on the kept claim" "aidc/size-bytes=2097152" "$annotate"
assert_has "and whether the session was tainted" "aidc/tainted=yes" "$annotate"
assert_has "and when it was killed" "aidc/killed-at=20" "$annotate"
annotate_line=$(grep -n 'annotate persistentvolumeclaim' "$K_LOG" | head -n1 | cut -d: -f1)
assert_eq "the size is measured after the final sweep" "yes" "$([ "${finalize_line:-99}" -lt "${annotate_line:-0}" ] && echo yes)"
# An earlier session of the same name kept its claim too: kill records size and time on this
# session's own claim (the one its StatefulSet names), never on the older one.
out=$(K_EXISTS=1 K_TWO_AUDITS=1 K_OWN_AUDIT=demo-audit-20261124050000 run kill demo --on cluster)
assert_has "kill annotates the session's own audit claim when an older one shares its name" \
    "annotate persistentvolumeclaim/demo-audit-20261124050000" "$(cat "$K_LOG")"
assert_not_has "  and leaves the older claim's record alone" "annotate persistentvolumeclaim/demo-audit-20261123040000" "$(cat "$K_LOG")"
out=$(K_EXISTS=1 K_TWO_AUDITS=1 run kill demo --on cluster)
assert_has "with no StatefulSet to name it, the newest claim is the session's" \
    "annotate persistentvolumeclaim/demo-audit-20261124050000" "$(cat "$K_LOG")"
out=$(K_EXISTS=1 run kill demo --on cluster)
assert_has "with no broker, kill removes the session's Claude config dir with a one-shot pod" \
    'rm -rf -- \"/claude-config/$1\" sh demo' "$(q 'select(.kind == "Pod" and .metadata.name == "demo-claude-forget") | .spec.containers[0].command | join(" ")')"
assert_eq "...which mounts only claude-config" '[{"name":"claude-config","persistentVolumeClaim":{"claimName":"claude-config"}}]' \
    "$(q 'select(.kind == "Pod" and .metadata.name == "demo-claude-forget") | .spec.volumes')"
assert_eq "...and carries no session label (it is not the session)" "null" \
    "$(q 'select(.kind == "Pod" and .metadata.name == "demo-claude-forget") | .metadata.labels["aidc/session"]')"
out=$(K_EXISTS=1 K_BROKER=1 run kill demo --on cluster)
assert_has "with a broker running, the broker forgets it" "claude-broker forget demo" "$(cat "$K_LOG")"
assert_eq "...and no pod is needed" "" "$(q 'select(.kind == "Pod") | .metadata.name')"
out=$(K_EXISTS=1 K_BROKER=1 K_BROKER_EXEC_FAIL=3 run kill demo --on cluster)
assert_eq "one the broker emptied and could not remove goes with a pod" '"demo-claude-forget"' "$(q 'select(.kind == "Pod") | .metadata.name')"
out=$(K_EXISTS=1 K_BROKER=1 K_BROKER_EXEC_FAIL=3 K_NO_PODS=1 run kill demo --on cluster)
assert_not_has "...and where this user may make none (the MCP server), an empty folder is no failure" "Forbidden" "$out"
assert_not_has "...nothing is said of it" "could not remove demo's Claude config dir" "$out"
out=$(K_EXISTS=1 K_BROKER=1 K_BROKER_EXEC_FAIL=1 K_NO_PODS=1 run kill demo --on cluster)
assert_has "...while login files left behind are" "could not remove demo's Claude config dir" "$out"
assert_has "...with the cluster's reason" "Forbidden" "$out"
out=$(run kill demo --on cluster)
assert_has "killing a session that does not exist says so" "no session 'demo'" "$out"

echo "=== a relay left behind is not the session ==="
# A kill the cluster stopped answering in the middle of can leave a TCP egress relay (app=egress)
# with the session's label and no dev or proxy: that is litter for clean-env, not a session.
(
    # shellcheck source=../../scripts/k8s/lib.sh
    . "$AIDC_SCRIPTS/k8s/lib.sh"; k8s_load_settings
    out=$(K_RELAY_LEFT=1 k8s_session_lookup aidc-u-alice demo); rc=$?
    assert_eq "lookup: only a relay left is no session" "absent 1" "${out} ${rc}"
    out=$(K_EXISTS=1 K_RELAY_LEFT=1 k8s_session_lookup aidc-u-alice demo); rc=$?
    assert_eq "  with its proxy still there it is one" "found 0" "${out} ${rc}"
    echo "$PASS $FAIL" > "$SCRATCH/counts"
)
read -r PASS FAIL < "$SCRATCH/counts"
K_RELAY_LEFT=1 bash "$AIDC_SCRIPTS/k8s/session-where.sh" demo; rc=$?
assert_eq "where: only a relay left is no session in the cluster" 1 "$rc"
assert_has "  (asked for the session's own workloads only)" "-l aidc/session=demo,app in (dev,proxy,git)" "$(tail -n1 "$K_LOG")"
K_EXISTS=1 K_RELAY_LEFT=1 bash "$AIDC_SCRIPTS/k8s/session-where.sh" demo; rc=$?
assert_eq "  with its proxy still there it is" 0 "$rc"
out=$(K_RELAY_LEFT=1 run kill demo --on cluster)
assert_has "kill of a session whose relay alone is left says there is no session" "no session 'demo'" "$out"
assert_not_has "  and deletes nothing" " delete " "$(cat "$K_LOG")"
echo "=== restart, upgrade and refresh on Kubernetes ==="
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 run restart demo)
assert_has "restart says the inner Docker is made anew" "its inner Docker is made anew" "$out"
assert_has "restart finds a cluster session without the flag and replaces its dev pod" "delete pod demo-dev-0" "$(cat "$K_LOG")"
assert_has "and waits until a NEW pod says it is ready" "session demo is back" "$out"
assert_has "exit 0" "exit=0" "$out"
assert_not_has "the proxy is not touched" "proxy" "$(grep -E 'delete|rollout|set image' "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_NEVER_BACK=1 run restart demo)
assert_has "a pod that never comes back is an error, with where to look" "did not come back ready in 4s; see: kubectl -n aidc-u-alice describe pod demo-dev-0" "$out"
assert_has "exit 1" "exit=1" "$out"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_UID_FAIL=1 run restart demo)
assert_has "a failed read of the old pod's uid stops restart: the cluster did not answer" \
    "cannot read demo's dev pod in aidc-u-alice: the cluster did not answer (Unable to connect to the server: i/o timeout); nothing changed" "$out"
assert_has "exit 1" "exit=1" "$out"
assert_not_has "before anything is deleted (the old pod could otherwise pass for the new one)" "delete pod" "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_NEW_DELETING=1 run restart demo)
assert_has "a pod that is being deleted is never taken as back, even with a new uid and the ready line" \
    "did not come back ready in 4s" "$out"
assert_not_has "so restart does not say it is back" "session demo is back" "$out"
out=$(run restart demo --on cluster)
assert_has "restart of a session that is not there says so" "no session 'demo'" "$out"
out=$(K_GIT=1 run restart git --on cluster)
assert_has "the git agent is not restarted as a session" "not a session aidc restart manages" "$out"

rm -f "$K_UID_FILE"
ver=$(head -n1 "$AIDC_ROOT/VERSION")
out=$(K_EXISTS=1 run upgrade demo --yes)
assert_has "upgrade says the inner Docker's images and volumes go" "images and volumes are DELETED" "$out"
log=$(cat "$K_LOG")
patch=$(grep "patch statefulset demo-dev --type=strategic -p " "$K_LOG" | sed "s/^.* -p //")
assert_eq "upgrade changes the StatefulSet in one patch (one revision, one new pod)" 1 "$(grep -c 'patch statefulset demo-dev' "$K_LOG")"
assert_not_has "not set image and then a rollout restart (two revisions)" "rollout restart" "$log"
assert_eq "the patch moves every container on dev-base, found in the session's own StatefulSet" \
    "dev=localhost:5000/aidc/dev-base:${ver} seed-home=localhost:5000/aidc/dev-base:${ver} repo-dir=localhost:5000/aidc/dev-base:${ver}" \
    "$(printf '%s' "$patch" | jq -r '[.spec.template.spec.containers[], .spec.template.spec.initContainers[]] | map(.name + "=" + .image) | join(" ")')"
assert_eq "no messaging service set: Claude comes back with no tools for it" "dev=" \
    "$(printf '%s' "$patch" | jq -r '.spec.template.spec.containers[] | select(.env) | .name + "=" + (.env[] | select(.name == "AIDC_MESSAGES") | .value)')"
assert_eq "and nothing on another image (mirror, wait-proxy)" "" \
    "$(printf '%s' "$patch" | jq -r '[.spec.template.spec.containers[], .spec.template.spec.initContainers[]] | map(select(.name == "mirror" or .name == "wait-proxy")) | .[].name')"
assert_eq "with a restartedAt stamp, so the pod is new even under the same tag" yes \
    "$(printf '%s' "$patch" | jq -r '.spec.template.metadata.annotations["kubectl.kubernetes.io/restartedAt"] | test("^20[0-9-]+T") | if . then "yes" else "no" end')"
assert_has "it shows the image it replaces" "current image: localhost:5000/aidc/dev-base:v0.0.1" "$out"
assert_has "and says it is done once the new pod is ready on that image" "upgraded demo to localhost:5000/aidc/dev-base:${ver}" "$out"
assert_has "testament: not configured is one line, and the upgrade goes on" "testament: not configured" "$out"
assert_has "exit 0" "exit=0" "$out"
ppatch=$(grep "patch deployment demo-proxy --type=strategic -p " "$K_LOG" | sed "s/^.*--type=strategic -p //")
assert_eq "the proxy moves too: every container on one of aidc's proxy images, to this version" \
    "squid=localhost:5000/aidc/squid:${ver} names=localhost:5000/aidc/forwarder:${ver} refresher=localhost:5000/aidc/refresher:${ver} policy=localhost:5000/aidc/policy:${ver} audit=localhost:5000/aidc/audit:${ver} claude-dirs=localhost:5000/aidc/audit:${ver} claude-projects=localhost:5000/aidc/audit:${ver} seed-audit=localhost:5000/aidc/audit:${ver} seed-squid-etc=localhost:5000/aidc/squid:${ver}" \
    "$(printf '%s' "$ppatch" | jq -r '[.spec.template.spec.containers[], .spec.template.spec.initContainers[]] | map(.name + "=" + .image) | join(" ")')"
assert_eq "...and nothing on an image that is not aidc's" "" \
    "$(printf '%s' "$ppatch" | jq -r '.spec.template.spec.containers[] | select(.name == "other") | .name')"
assert_eq "...the names container runs this version's aidc-names, serving the dev pod and squid (owner ruling 2026-12-04)" \
    '{"command":["/usr/local/bin/aidc-names"],"env":[{"name":"AIDC_NAMES_SESSION","value":"1"},{"name":"AIDC_RESOLVER_UPSTREAM","value":"9.9.9.9 149.112.112.112"}]}' \
    "$(printf '%s' "$ppatch" | jq -c '.spec.template.spec.containers[] | select(.name == "names") | {command, env}')"
assert_eq "...squid resolves through it and lets relayed names through, from the names folder" \
    '{"env":[{"name":"AIDC_SQUID_RESOLVER","value":"127.0.0.1"},{"name":"AIDC_SQUID_RELAYS","value":"/var/aidc/names/relay/relays"}],"volumeMounts":[{"name":"state","mountPath":"/var/aidc/names","subPath":"names","readOnly":true}]}' \
    "$(printf '%s' "$ppatch" | jq -c '.spec.template.spec.containers[] | select(.name == "squid") | {env, volumeMounts}')"
assert_eq "...as the render has them" \
    "$(printf '%s' "$ppatch" | jq -c '[.spec.template.spec.containers[] | select(.name == "squid") | .env[], .volumeMounts[]]')" \
    "$(. "$AIDC_ROOT/scripts/k8s/manifests.sh" 2>/dev/null; printf '[%s, %s]' "$K8S_SQUID_RELAY_ENV" "$K8S_SQUID_NAMES_MOUNT" | jq -c .)"
assert_eq "...its squid seed gets the render's command, which keeps the refresher's blocklist across an in-place restart" \
    "$(. "$AIDC_ROOT/scripts/k8s/manifests.sh" 2>/dev/null; k8s_squid_seed_command)" \
    "$(printf '%s' "$ppatch" | jq -c '.spec.template.spec.initContainers[] | select(.name == "seed-squid-etc") | .command')"
# The upgrade copies a container's command only for the containers its patch names; one the
# render gives a command but the patch leaves out would keep its old command on an upgraded
# session (beta.16's seed fix did). Every proxy container the render gives a command must get
# the same one from the upgrade.
upgrade_log=$(cat "$K_LOG")
mkdir -p "$HOME/.config/aidc/synced"; printf 'url: https://messages.test\n' > "$HOME/.config/aidc/synced/messages.yaml"; rm -f "$K_UID_FILE"
K_EXISTS=1 run upgrade demo --yes >/dev/null
assert_eq "one set since the session was made: it comes back with them, and can join" "dev=1" \
    "$(grep "patch statefulset demo-dev --type=strategic -p " "$K_LOG" | tail -1 | sed "s/^.* -p //" | jq -r '.spec.template.spec.containers[] | select(.env) | .name + "=" + (.env[] | select(.name == "AIDC_MESSAGES") | .value)')"
rm "$HOME/.config/aidc/synced/messages.yaml"
run create demo --on cluster >/dev/null
rendered_cmds=$(q 'select(.kind == "Deployment" and .metadata.name == "demo-proxy") | [(.spec.template.spec.containers[], .spec.template.spec.initContainers[]) | select(.command) | {"name": .name, "command": .command}] | unique_by(.name) | sort_by(.name)' | tail -1)
assert_eq "every proxy container the render gives a command gets that command from the upgrade too" \
    "$rendered_cmds" \
    "$(printf '%s' "$ppatch" | jq -c --argjson want "$rendered_cmds" '[(.spec.template.spec.containers[], .spec.template.spec.initContainers[]) | select(.name as $n | $want | any(.name == $n)) | {name, command}] | unique_by(.name) | sort_by(.name)')"
printf '%s\n' "$upgrade_log" > "$K_LOG"
assert_has "its relays and names are brought along after the proxy" "exec -i" "$(grep -A0 'c names' "$K_LOG")"
assert_eq "...with a restartedAt stamp" yes \
    "$(printf '%s' "$ppatch" | jq -r '.spec.template.metadata.annotations["kubectl.kubernetes.io/restartedAt"] | test("^20[0-9-]+T") | if . then "yes" else "no" end')"
assert_eq "the proxy is rolled and waited for before the dev pod is touched" \
    "patch deployment demo-proxy|rollout status deployment/demo-proxy|patch statefulset demo-dev" \
    "$(grep -oE 'patch deployment demo-proxy|rollout status deployment/demo-proxy|patch statefulset demo-dev' "$K_LOG" | paste -sd'|')"
assert_has "it says the proxy is on the new version" "proxy of demo is on aidc ${ver}" "$out"
assert_has "...and shows the proxy image it replaces" "current proxy: localhost:5000/aidc/squid:v0.0.1" "$out"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_TAINTED=1 run upgrade demo --yes)
assert_has "a tainted session is refused, saying why and what to do" "demo is tainted: it gets nothing new (aidc status demo says why; aidc kill demo, then aidc create)" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_not_has "...and nothing is patched or rolled" "patch " "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_POLICY_DOWN=1 run upgrade demo --yes)
assert_has "a taint that cannot be read is not clean: refused" "cannot tell whether demo is tainted" "$out"
assert_not_has "...nothing patched" "patch " "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_PROXY_READ_FAIL=1 run upgrade demo --yes)
assert_has "the proxy unread: refused before anything changes" "cannot read demo's proxy: the cluster did not answer" "$out"
assert_not_has "...nothing patched" "patch " "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_IMAGES=missing run upgrade demo --yes)
assert_has "this version's images not all pullable: refused before anything changes" "demo is left as it is" "$out"
assert_has "...naming the image" "cannot pull localhost:5000/aidc/squid" "$out"
assert_not_has "...nothing patched" "patch " "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_PROXY_PATCH_FAIL=1 run upgrade demo --yes)
assert_has "the proxy patch refused: nothing changed" "the cluster did not take the proxy's new images; nothing changed" "$out"
assert_not_has "...no dev patch" "patch statefulset demo-dev" "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_RELAYS_FAIL=1 run upgrade demo --yes)
assert_has "relays that cannot be read after the proxy moved: it stops, saying the proxy is current and what to run" \
    "demo's proxy is on aidc ${ver}, but its relays could not be brought along (above): run aidc upgrade demo again" "$out"
assert_not_has "...before the dev pod is touched" "patch statefulset demo-dev" "$(cat "$K_LOG")"
out=$(K_EXISTS=1 K_DEV_PATCH_FAIL=1 run upgrade demo --yes)
assert_has "the dev patch refused after the proxy moved: says the proxy moved and what finishes it" \
    "the proxy is on aidc ${ver}, the dev pod is left as it is: run aidc upgrade demo again" "$out"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_NO_PROXY=1 run upgrade demo --yes)
assert_has "no proxy at all: refused, saying to create it again" "session 'demo' has no proxy in aidc-u-alice" "$out"
assert_not_has "...nothing patched" "patch " "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_PROXY_FOREIGN=1 run upgrade demo --yes)
assert_has "a proxy on none of aidc's images: refused" "demo's proxy runs none of aidc's proxy images" "$out"
assert_not_has "...nothing patched" "patch " "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_PROXY_ROLL_FAIL=1 run upgrade demo --yes)
assert_has "a proxy that does not come back: the dev pod is left as it is, with where to look" \
    "demo's proxy did not come back on aidc ${ver}; its dev pod is left as it is" "$out"
assert_not_has "...no dev patch" "patch statefulset demo-dev" "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_POD_IMAGE=localhost:5000/aidc/dev-base:v0.0.1 run upgrade demo --yes)
assert_has "a pod that came back on another image is an error" "came back on localhost:5000/aidc/dev-base:v0.0.1" "$out"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_UID_FAIL=1 run upgrade demo --yes)
assert_has "a failed read of the old pod's uid stops upgrade before anything changes" \
    "cannot read demo's dev pod in aidc-u-alice: the cluster did not answer (Unable to connect to the server: i/o timeout); nothing changed" "$out"
assert_not_has "no patch is sent" "patch statefulset" "$(cat "$K_LOG")"
assert_not_has "and it never says the session came back on its old image" "came back on" "$out"
assert_not_has "nor installs testament anywhere" "exec -i demo-dev-0" "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_NEW_DELETING=1 run upgrade demo --yes)
assert_has "a new pod that is being deleted is not taken as upgraded" "did not come back ready in 4s" "$out"
assert_not_has "so nothing is installed into a terminating pod" "exec -i demo-dev-0" "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_IMAGE_READ_FAIL=1 run upgrade demo --yes)
assert_has "a failed read of the new pod's image is not 'came back on an unknown image'" \
    "demo came back, but its image cannot be read: the cluster did not answer (Unable to connect to the server)" "$out"
assert_not_has "and nothing is installed" "exec -i demo-dev-0" "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(K_EXISTS=1 K_IMAGE_READ_DELETING=1 run upgrade demo --yes)
assert_has "a pod that is being deleted by the time its image is read is not reported on" "was replaced again before its image could be read" "$out"
assert_not_has "not as upgraded" "upgraded demo" "$out"
assert_not_has "and testament is not installed into it" "exec -i demo-dev-0" "$(cat "$K_LOG")"
rm -f "$K_UID_FILE"
out=$(: > "$K_APPLIED"; : > "$K_LOG"; cd "$HOME/code/proj" && printf 'n\n' | K_EXISTS=1 "$AIDC_ROOT/scripts/aidc" upgrade demo 2>&1; echo "exit=$?")
assert_has "without --yes it asks, and n aborts" "aborted" "$out"
assert_not_has "changing nothing" "patch statefulset" "$(cat "$K_LOG")"
out=$(K_GIT=1 run upgrade git --yes --on cluster)
assert_not_has "the git agent is upgraded as aidc's own part, never as a session" "patch statefulset" "$(cat "$K_LOG")"

out=$(K_EXISTS=1 run refresh demo)
assert_has "refresh runs the refresher's one-shot refresh in the proxy pod" "exec pod/demo-proxy-abc -c refresher -- /usr/local/bin/refresh.sh" "$(cat "$K_LOG")"
assert_has "and shows what it loaded" "refreshed: 9 entries" "$out"
out=$(K_GIT=1 run refresh git --on cluster)
assert_has "the git agent has no blocklist to refresh" "no proxy and no blocklist" "$out"

echo "=== the dispatcher's --on switch ==="
out=$(run nonesuch demo --on cluster)
assert_has "a verb aidc does not have is unknown on the kubernetes backend too" "Unknown subcommand: nonesuch" "$out"
out=$(run where demo --on cluster)
assert_has "...and never runs one of the backend's own helpers (k8s/session-where.sh)" "Unknown subcommand: where" "$out"
# A Docker verb must get exactly the arguments it would get without the flag. (Without it, every
# connection is asked first whether it has the session: that one question is left out.)
cat > "$SCRATCH/bin/docker" <<'DSTUB'
#!/bin/sh
printf 'docker %s\n' "$*" >> "$D_LOG"
exit 0
DSTUB
chmod +x "$SCRATCH/bin/docker"
export D_LOG="$SCRATCH/docker.log"
: > "$D_LOG"; run logs demo --component squid >/dev/null; plain=$(grep -vF 'docker ps -a --filter name=^aidc-demo-dev$ -q' "$D_LOG")
: > "$D_LOG"; run logs demo --on local --component squid >/dev/null; flagged=$(cat "$D_LOG")
: > "$D_LOG"; run logs --on=local demo --component squid >/dev/null; flagged2=$(cat "$D_LOG")
assert_eq "--on local leaves a Docker verb's arguments as they were" "$plain" "$flagged"
assert_eq "--on=local, anywhere on the line, too" "$plain" "$flagged2"
assert_has "and the Docker verb really ran" "docker " "$plain"
out=$(run list --on nonesuch)
assert_has "a connection there is not is refused" "there is no connection named 'nonesuch'" "$out"

echo "=== routing by where the session lives (no --on) ==="
: > "$D_LOG"; out=$(K_EXISTS=1 run logs demo --component squid)
assert_has "a session in the cluster gets the Kubernetes verb" "logs deployment/demo-proxy -c squid" "$(cat "$K_LOG")"
# Docker is asked only whether this machine has a session of that name too (aidc_find_session).
assert_eq "and nothing runs on Docker (asked only whether it has a demo too)" "LOOKUP" "$(sed 's/^.*docker ps -a --filter name=^aidc-demo-dev\$ -q$/LOOKUP/' "$D_LOG")"
: > "$D_LOG"; out=$(run logs demo --component squid)
assert_has "a session not in the cluster goes to Docker" "docker " "$(cat "$D_LOG")"
: > "$D_LOG"; out=$(K_EXISTS=1 run network demo ls)
assert_has "a cluster session's network verb goes to its cluster form" "no networks for session demo" "$out"
assert_eq "  (and nothing runs on Docker)" "LOOKUP" "$(sed 's/^.*docker ps -a --filter name=^aidc-demo-dev\$ -q$/LOOKUP/' "$D_LOG")"
out=$(K_EXISTS=1 run kill demo)
assert_has "kill finds a cluster session without the flag" "session demo removed" "$out"
: > "$D_LOG"; out=$(K_RELAY_LEFT=1 run logs demo --component squid)
assert_has "a session whose relay alone is left in the cluster is not taken for a cluster session" "docker " "$(cat "$D_LOG")"

: > "$D_LOG"; out=$(K_DOWN=1 run logs demo --component squid)
assert_has "an unreachable cluster is said, not taken for 'no such session'" "the cluster did not answer: looking for 'demo' elsewhere" "$out"
assert_has "and the verb falls back to Docker" "docker " "$(cat "$D_LOG")"
out=$(K_DOWN=1 run list --on cluster)
assert_has "list says the cluster did not answer instead of 'no sessions'" "the cluster did not answer" "$out"

out=$(K_FORBIDDEN=1 run logs demo --component squid)
assert_has "a cluster that answers with an error is said so" \
    "the cluster answered with an error, not whether 'demo' is there (Error from server (Forbidden)" "$out"
assert_not_has "  never 'did not answer'" "did not answer" "$out"

echo "=== -h and --help on a verb that names a session ==="
# The verb's help, never a lookup of a session named --help, a word to a backend, or the verb
# run on the session the line names. Every verb the dispatcher routes to where its session lives:
# its one list, SESSION_VERBS, read from scripts/aidc.
SESSION_VERBS=$(sed -n 's/^SESSION_VERBS="\(.*\)"$/\1/p' "$AIDC_SCRIPTS/aidc")
assert_has "scripts/aidc holds the session verbs in one list" "kill" "$SESSION_VERBS"
for verb in $SESSION_VERBS; do
    assert_eq "  $verb has a verb on each backend" "yes" \
        "$([ -f "$AIDC_SCRIPTS/cmd-${verb}.sh" ] && [ -f "$AIDC_SCRIPTS/k8s/session-${verb}.sh" ] && echo yes || echo no)"
done
assert_eq "  and both its uses read it (no case arm lists the verbs again)" "" \
    "$(grep -nE '^[[:space:]]*attach\|kill' "$AIDC_SCRIPTS/aidc")"
for verb in $SESSION_VERBS; do
    for h in --help -h; do
        : > "$D_LOG"; out=$(run "$verb" "$h")
        assert_has "aidc $verb $h prints the verb's help" "aidc $verb" "$out"
        assert_has "  Docker's (the default) first" "On Docker (your default):" "$out"
        assert_has "  then the cluster's" "On a cluster (--on cluster):" "$out"
        assert_has "  and exits 0" "exit=0" "$out"
        assert_not_has "  without a word about the cluster" "elsewhere" "$out"
        assert_eq "  kubectl is not asked" "" "$(cat "$K_LOG")"
        assert_eq "  docker is not asked" "" "$(cat "$D_LOG")"
    done
done
: > "$D_LOG"; out=$(K_EXISTS=1 run kill demo --help)
assert_has "aidc kill demo --help is the help" "aidc kill <name>" "$out"
assert_not_has "  and kills nothing" "removed" "$out"
assert_eq "  (kubectl is not asked)" "" "$(cat "$K_LOG")"
assert_eq "  (docker is not asked)" "" "$(cat "$D_LOG")"
out=$(K_EXISTS=1 run kill demo --help --on cluster)
assert_has "--on cluster --help is the cluster's help" "Removes the session from the cluster" "$out"
assert_not_has "  and not Docker's" "On Docker" "$out"
assert_eq "  and kubectl is not asked" "" "$(cat "$K_LOG")"
: > "$D_LOG"; out=$(run proxy demo allow example.org --help)
assert_has "a subcommand's --help is the verb's help" "aidc proxy" "$out"
assert_eq "  and docker is not asked" "" "$(cat "$D_LOG")"
printf 'connection: cluster\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run kill --help)
assert_has "with connection: cluster the cluster's help comes first" "On a cluster (your default):"$'\n\n'"aidc kill <name>"$'\n\n'"Removes the session from the cluster" "$out"
assert_has "  then Docker's" "On Docker (--on local):" "$out"
assert_eq "  kubectl is not asked" "" "$(cat "$K_LOG")"
sed -i '/^connection: /d' "$HOME/.config/aidc/config.yaml"
K_DOWN=1 bash "$AIDC_SCRIPTS/k8s/session-where.sh" --help; rc=$?
assert_eq "where: a name no session can have is no session, not an unanswering cluster" 1 "$rc"
# One rule for a session name (lib/common.sh AIDC_SESSION_NAME_RE): session-where asks the
# cluster for every name validate_session_name allows and for none it refuses.
assert_eq "where: no name pattern of its own (it calls common.sh's session_name_ok)" "" \
    "$(grep -vE '^[[:space:]]*#' "$AIDC_SCRIPTS/k8s/session-where.sh" | grep -E 'grep|a-z0-9')"
long31="a$(printf '%030d' 0)" long32="a$(printf '%031d' 0)"
for n in demo a "$long31" "$long32" -x Demo 'a_b' ''; do
    v=0; ( . "$AIDC_SCRIPTS/lib/common.sh"; validate_session_name "$n" ) >/dev/null 2>&1 || v=1
    : > "$K_LOG"; K_EXISTS=1 bash "$AIDC_SCRIPTS/k8s/session-where.sh" "$n" >/dev/null 2>&1
    asked=0; [ -s "$K_LOG" ] && asked=1
    assert_eq "where and validate_session_name agree on '${n}' (valid: $((1 - v)))" "$((1 - v))" "$asked"
done

for verb in kill status attach; do
    out=$(K_DOWN=1 run "$verb" demo --on cluster)
    assert_has "$verb: an unreachable cluster is said as such, never 'no such session'" \
        "the cluster did not answer" "$out"
done

echo "=== the git agent: a session under a reserved name ==="
out=$(run create git --on cluster)
assert_has "no session may be named git (the git agent's name; its claims would collide)" "'git' is reserved for your git agent" "$out"
assert_eq "and nothing is applied" "" "$(cat "$K_APPLIED")"
out=$(run create mcp --on cluster)
assert_has "no session may be named mcp (its page name is the user's MCP server's, mcp-<user>.<domain>)" "'mcp' is reserved on a cluster" "$out"
assert_eq "and nothing is applied" "" "$(cat "$K_APPLIED")"
out=$(run create demo --on cluster)
tok=$(yq -N ea 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "AIDC_GIT_TOKEN") | .value' "$K_APPLIED" | sort -u)
assert_eq "each session gets one token of its own (64 hex), the same in both renders" yes \
    "$(printf '%s' "$tok" | grep -Ex '[0-9a-f]{64}' >/dev/null && echo yes || echo no)"
out=$(run create demo --on cluster)
tok2=$(yq -N ea 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "AIDC_GIT_TOKEN") | .value' "$K_APPLIED" | sort -u)
assert_eq "and a new session a new one" yes "$([ -n "$tok2" ] && [ "$tok" != "$tok2" ] && echo yes || echo no)"
assert_has "create registers the session's token with the git container, on stdin" \
    "exec -i git-7d9f-abc -c gitreq -- git-requests register demo" "$(cat "$K_LOG")"
assert_not_has "never on a command line" "$tok2" "$(cat "$K_LOG")"
assert_has "and says so" "session demo registered" "$out"
out=$(K_EXISTS=1 run kill demo --on cluster)
assert_has "kill has the git container forget the session (its token and mode)" \
    "exec git-7d9f-abc -c gitreq -- git-requests forget demo" "$(cat "$K_LOG")"

echo "=== the session's git identity: the user's, as on Docker ==="
# The commits the git container pushes for a session show as the user: create bridges this
# machine's git identity (git config user.name and user.email), as Docker's aidc create does.
idenv() { yq -N ea 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "dev") | .env[] | select(.name == "'"$1"'") | .value' "$K_APPLIED" | sort -u; }
git config --global user.name "Alice \"Al\" O'Neil \\ Example"
git config --global user.email alice@example.com
# With macOS's wc, which pads its count: a check comparing it as text dropped every name there.
printf '#!/bin/sh\nprintf "%%8s\\n" "$(%s "$@")"\n' "$(command -v wc)" > "$SCRATCH/bin/wc"; chmod +x "$SCRATCH/bin/wc"
out=$(run create demo --on cluster)
rm -f "$SCRATCH/bin/wc"
assert_eq "the session pod gets the user's name, quoting and all" "Alice \"Al\" O'Neil \\ Example" "$(idenv AIDC_GIT_USER_NAME)"
assert_eq "and email" "alice@example.com" "$(idenv AIDC_GIT_USER_EMAIL)"
assert_has "and create says which identity" "git identity: Alice" "$out"
out=$(run create demo --on cluster --git-name "Bo B" --git-email bo@example.com)
assert_eq "--git-name and --git-email go before the machine's own" "Bo B|bo@example.com" "$(idenv AIDC_GIT_USER_NAME)|$(idenv AIDC_GIT_USER_EMAIL)"
out=$(run create demo --on cluster --git-name "Bo B")
assert_has "one without the other is refused" "--git-name and --git-email go together" "$out"
assert_eq "...before anything is made" "" "$(idenv AIDC_GIT_USER_NAME)"
# The session's entrypoint (the same image on both backends) writes them with git config, so
# git reads back exactly that name: its function, run here on a file of the test's.
eval "$(sed -n '/^write_git_identity() {/,/^}/p' "$AIDC_ROOT/.devcontainer/entrypoint.sh")"
GC="$SCRATCH/session-gitconfig"
if write_git_identity "$GC" "Alice \"Al\" O'Neil \\ Example" alice@example.com; then
    assert_eq "the session's .gitconfig holds the name with its quote and backslash, as git reads it" \
        "Alice \"Al\" O'Neil \\ Example|alice@example.com|main" \
        "$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$GC" git config --get user.name)|$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$GC" git config --get user.email)|$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$GC" git config --get init.defaultBranch)"
    assert_eq "and git in the session runs with it (no bad config line)" 0 \
        "$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$GC" git config --list >/dev/null 2>&1; echo $?)"
    assert_eq "readable by the session user" 644 "$(stat -c %a "$GC")"
else
    assert_eq "write_git_identity writes the session's .gitconfig" 0 1
fi
# Shells opened from outside a Kubernetes session (kubectl exec, sudo) write group-writable
# files on the shared disk too, so the git container can tidy what they made.
eval "$(sed -n '/^group_write_shells() {/,/^}/p' "$AIDC_ROOT/.devcontainer/entrypoint.sh")"
GW="$SCRATCH/gwroot"; mkdir -p "$GW/etc"; printf '# distro bashrc\n' > "$GW/etc/bash.bashrc"
group_write_shells "$GW"; group_write_shells "$GW"
assert_eq "login shells get umask 002" "umask 002" "$(grep -x 'umask 002' "$GW/etc/profile.d/aidc-umask.sh")"
assert_eq "interactive bash too, once however often the entrypoint runs" 1 "$(grep -c '^umask 002  # aidc$' "$GW/etc/bash.bashrc")"
assert_eq "and sudo keeps it (its own 022 would be added otherwise)" "Defaults umask=0002|Defaults umask_override|440" \
    "$(paste -sd'|' "$GW/etc/sudoers.d/aidc-umask")|$(stat -c %a "$GW/etc/sudoers.d/aidc-umask")"
if command -v visudo >/dev/null 2>&1; then
    assert_eq "a sudoers file sudo accepts" 0 "$(visudo -c -f "$GW/etc/sudoers.d/aidc-umask" >/dev/null 2>&1; echo $?)"
fi
assert_has "the entrypoint does this on Kubernetes only (the Docker repo is the host's)" \
    'if [ "${AIDC_BACKEND:-}" = kubernetes ]; then' "$(grep -A1 'group_write_shells / ' "$AIDC_ROOT/.devcontainer/entrypoint.sh" | head -1; grep -B1 'group_write_shells / ' "$AIDC_ROOT/.devcontainer/entrypoint.sh" | head -1)"
assert_eq "the entrypoint no longer writes the values into the file unquoted" 0 "$(grep -c 'name = ${AIDC_GIT_USER_NAME}' "$AIDC_ROOT/.devcontainer/entrypoint.sh")"
git config --global user.name $'Two\nlines'
out=$(run create demo --on cluster)
assert_eq "an identity with a control character is not bridged (it would reach the .gitconfig)" "|" "$(idenv AIDC_GIT_USER_NAME)|$(idenv AIDC_GIT_USER_EMAIL)"
assert_has "and create says so" "git identity: NOT bridged" "$out"
git config --global --unset user.name; git config --global --unset user.email
out=$(run create demo --on cluster)
assert_has "no identity on this machine: create says it is not bridged" "git identity: NOT bridged" "$out"
out=$(K_GIT=1 run kill git)
assert_has "aidc kill git (found in the cluster) refuses the git agent" "aidc kill does not remove it" "$out"
assert_has "and exits 1" "exit=1" "$out"
assert_not_has "removing nothing" "delete" "$(cat "$K_LOG")"
out=$(K_GIT=1 run list --on cluster)
assert_has "aidc list shows the git agent" "git                  running         git-agent" "$out"
out=$(run list --on cluster)
assert_not_has "only when it is there" "git-agent" "$out"
K_SCREEN="$AIDC_ROOT/mcp/tests/fixtures/screens/claude-2.1.358-not-logged-in.ansi"; export K_SCREEN
assert_eq "a Claude with no login is named in aidc list" 1 "$(K_EXISTS=1 run list --on cluster | grep -c '^demo  *not logged in ')"
assert_has "and in aidc status, with what to do" "claude:   not logged in: open it and type /login, aidc attach demo" "$(K_EXISTS=1 run status demo --on cluster)"
unset K_SCREEN
assert_not_has "one that has a login: nothing is said" "claude:   " "$(K_EXISTS=1 run status demo --on cluster)"
# The cluster leaves readyReplicas out when none is ready.
out=$(K_EXISTS=1 K_GIT=1 K_READY="" run list --on cluster)
assert_has "a session that is not ready is starting, its profile and start in their columns" \
    "demo                 starting        multi      2026-11-24T04:00:00Z" "$out"
assert_has "...and so is the git agent" "git                  starting        git-agent  2026-11-24T03:00:00Z" "$out"
: > "$K_LOG"; K_GIT=1 run attach git >/dev/null
assert_has "aidc attach git opens the git container's tmux as its own user" \
    "exec -it git-7d9f-abc -c git -- env TERM=" "$(cat "$K_LOG")"
K_GIT=1 run logs git >/dev/null
assert_has "aidc logs git reads the git container's log" "logs deployment/git -c git" "$(cat "$K_LOG")"
out=$(K_GIT=1 run logs git --component squid)
assert_has "it has no proxy components: its own container, and the request holder's" "the git agent's components: git, gitreq" "$out"
out=$(K_GIT=1 run status git)
assert_has "aidc status git names it as the git agent" "session:  git (your git agent" "$out"

echo "=== the config's default backend for create ==="
printf 'connection: cluster\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run create demo)
assert_has "connection: cluster in the config makes create use the cluster" "session demo is ready" "$out"
sed -i 's/^connection: cluster$/connection: "cluster"/' "$HOME/.config/aidc/config.yaml"
out=$(run create demo)
assert_has "a quoted backend value counts too" "session demo is ready" "$out"
out=$(run create demo --on local --help)
assert_has "--on local still wins over the config" "aidc create" "$out"
sed -i '/^connection: /d' "$HOME/.config/aidc/config.yaml"

echo "=== create as the user's MCP server runs it (session_create in the cluster) ==="
# The server's pod: HOME is an empty /home/<user> and its working dir, the config is the
# ConfigMap mounted at /aidc-config (here a stand-in, AIDC_MCP_CONFIG_MOUNT), with no ports:,
# and no git on PATH (the image has none).
POD_HOME="$SCRATCH/pod-home"; POD_CFG="$SCRATCH/pod-config"
mkdir -p "$POD_HOME" "$POD_CFG" "$SCRATCH/nogit"
yq '.connection = "cluster" | del(.kubernetes.context) | del(.kubernetes.kubeconfig) | del(.ports)' \
    "$HOME/.config/aidc/config.yaml" > "$POD_CFG/config.yaml"
printf '#!/bin/sh\nexit 127\n' > "$SCRATCH/nogit/git"; chmod +x "$SCRATCH/nogit/git"
: > "$K_APPLIED"; : > "$K_LOG"
out=$(cd "$POD_HOME" && HOME="$POD_HOME" AIDC_MCP_CONFIG_MOUNT="$POD_CFG" PATH="$SCRATCH/nogit:$PATH" \
    "$AIDC_ROOT/scripts/aidc" create demo --profile multi --on cluster 2>&1 </dev/null; echo "exit=$?")
assert_has "it creates the session" "session demo is ready" "$out"
assert_has "...and exits 0" "exit=0" "$out"
assert_has "...starting at /home/<user>, the disk's top, from the pod's home" "repo /home/alice" "$out"
assert_has "...with no git identity to bridge (said, not failed)" "git identity: NOT bridged" "$out"
assert_not_has "...and opens no tunnel (a tunnel ends on the machine that runs it)" "port-forward" "$(cat "$K_LOG")"
assert_not_has "...with no kubeconfig or context of a laptop" "--context" "$(cat "$K_LOG")"
assert_eq "...in the user's namespace" "aidc-u-alice" "$(q '.metadata.namespace' | sort -u | tr -d '"' | grep . | sort -u)"

echo "=== list, attach, status, logs ==="
out=$(K_EXISTS=1 run list)
assert_eq "list shows each cluster session saying where it runs" 1 "$(printf '%s\n' "$out" | grep '^demo ' | grep -c ' cluster$')"
assert_has "the cluster row names the session" "demo" "$out"
: > "$K_LOG"; K_EXISTS=1 run attach demo --on cluster >/dev/null
assert_has "attach runs tmux as the session user in the dev container" \
    "exec -it demo-dev-0 -c dev -- sudo -u vscode -H env" "$(cat "$K_LOG")"
assert_has "...asking first who is there (tests/unit/test-attach.sh), offering commands that name the backend given" \
    "aidc-attach ask aidc attach demo --on cluster" "$(cat "$K_LOG")"
: > "$K_LOG"; K_EXISTS=1 run attach --share demo >/dev/null
assert_has "a switch may come before the name, and reaches the container" "aidc-attach share aidc attach demo" "$(cat "$K_LOG")"
: > "$K_LOG"; out=$(K_EXISTS=1 run attach demo --share --take-over)
assert_has "two switches are refused" "give one of --share, --watch and --take-over" "$out"
assert_not_has "...opening nothing" "exec -it" "$(cat "$K_LOG")"
out=$(K_EXISTS=1 run status demo)
assert_has "status names the repo" "repo:     /home/alice/code/proj" "$out"
assert_has "status says the session is clean" "taint:    clean" "$out"
out=$(K_EXISTS=1 K_TAINTED=1 run status demo)
assert_has "status shows a taint" "taint:    TAINTED" "$out"
assert_has "...and a freeze the MCP server has not made yet as pending, never done" \
    "freeze:   PENDING: your MCP server cuts its egress when it runs" "$out"
out=$(K_EXISTS=1 K_TAINTED=1 K_FROZEN=1 run status demo)
assert_has "a frozen session says so, with when (SEC-05 on Kubernetes)" \
    'freeze:   FROZEN {"frozen_at":"2026-11-26T09:00:05Z","by":"aidc-mcp"} (its egress is cut)' "$out"
out=$(K_EXISTS=1 K_TAINTED=1 K_FREEZE_STALLED=1 run status demo)
assert_has "a freeze the server tried and could not finish says why, and where to look" \
    'freeze:   PENDING: your MCP server could not freeze it yet: {"step":"read_response","error":"forbidden"} (aidc mcp logs)' "$out"
out=$(K_EXISTS=1 K_TAINTED=1 K_RESPONSE=notify run status demo)
assert_has "a session whose response is not freeze is not frozen, and says its response" \
    "freeze:   not frozen (taint response: notify)" "$out"
out=$(K_EXISTS=1 run status demo)
assert_not_has "a clean session has no freeze line" "freeze:" "$out"
out=$(K_EXISTS=1 K_POLICY_DOWN=1 run status demo)
assert_has "a policy sidecar that does not answer is unknown, never clean" "taint:    unknown" "$out"
assert_has "status confirms the lockdown's policies are there" "egress:   enforced" "$(K_EXISTS=1 run status demo)"
assert_has "status names the kept audit claim" "audit:    volume claim demo-audit-20261124050000" "$out"
out=$(K_EXISTS=1 K_STATUS_READS_DOWN=1 run status demo)
assert_has "a failed policy read is unknown, never NOT ENFORCED" "egress:   unknown (the cluster did not answer)" "$out"
assert_not_has "(no false alarm)" "NOT ENFORCED" "$out"
assert_has "a failed pods read says so" "  unknown (the cluster did not answer)" "$out"
out=$(K_EXISTS=1 run logs demo --component nonesuch)
assert_has "an unknown component is refused by name" "unknown component: nonesuch" "$out"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
