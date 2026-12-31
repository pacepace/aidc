#!/usr/bin/env bash
# Unit tests for the git container (k8s_render_git, `aidc git start|attach|status`).
#
# The git container holds the user's GitHub login, so its manifest is a security
# boundary: a privileged pod, an API token, cluster DNS or a route to private addresses would
# let a key be walked to the cluster; a recreated home claim would lose the user's login.
# Status must never say "no" when the cluster or the container could not be asked. kubectl is
# a PATH stub; HOME holds the config. Needs yq; skips without it.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-git-$$"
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

# kubectl stub: logs calls; apply appends stdin to $K_APPLIED.
#   K_DOWN=1         every call fails as an unreachable cluster does
#   K_NO_DISK=1      the user has no disk claim
#   K_NO_POD=1       no running git pod (the Deployment exists unless K_NO_DEP=1)
#   K_EXEC_FAIL=1    exec into the git pod fails (container not ready, exec refused)
#   K_NO_BASE=1      git-requests pr-base finds no base (origin has no default branch)
#   K_GH=yes|stored|no   what gh says inside (default no)
#   K_WAITING=n      requests waiting for approval (default 0)
#   K_UNCHANGED=1    apply reports the Deployment unchanged
#   K_PROT="lines"   what gitctl protection reports before its end line (default: all on)
#   K_FAIL_STEP=requests  the request folder step's pod fails
#   K_NO_GIT_POLICY=1    the git-egress policy is missing
#   K_COPIES / K_BUNDLES bytes in gitrun's private copies / the agent's bundles (1 MiB / 0);
#   K_NO_STORAGE=1       gitctl storage printed nothing
#   K_CM_EXISTS=1        the list of added repos (ConfigMap git-repos) exists, holding o/r;
#                        create/replace of it append to $K_CMS
cat > "$SCRATCH/bin/kubectl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$K_LOG"
# pick: print the rows ("<app> <kind/name>" on stdin) whose app the -l selector's
# `app in (...)` clause admits (every row when it has none), as the API does.
pick() {
    apps=$(printf '%s\n' "$ARGS" | sed -n 's/.*,app in (\([^)]*\)).*/\1/p' | tr ',' ' ')
    while read -r a n; do
        [ -n "$n" ] || continue
        if [ -z "$apps" ]; then echo "$n"; else case " $apps " in *" $a "*) echo "$n" ;; esac; fi
    done
}
ARGS="$*"
[ "${K_DOWN:-}" = 1 ] && { echo 'Unable to connect to the server: dial tcp: i/o timeout' >&2; exit 1; }
case "$*" in
    # K_IMG_MISSING: the image check finds this version's image missing (lib.sh, k8s_images_check).
    *"app=image-check"*) [ -n "${K_IMG_MISSING:-}" ] && printf '%s\n' '{"items":[{"metadata":{},"status":{"containerStatuses":[{"name":"gitctl","state":{"waiting":{"reason":"ErrImagePull","message":"not found"}}}]}}]}'; exit 0 ;;
    *"get runtimeclass"*"-o json"*) echo '{"scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    # aidc user add's kubeconfig (test-k8s-user.sh tests it): a token and the cluster's address.
    # prawduct:allow prawduct/credential-shape -- a made-up token: {"alg":"RS256"}, {"exp":...}, "sig"
    *"create token"*) echo 'eyJhbGciOiJSUzI1NiJ9.eyJleHAiOjE4OTM0NTYwMDB9.c2ln' ;;
    *"config view"*) echo '{"clusters":[{"name":"c","cluster":{"server":"https://k.example:6443"}}]}' ;;
    # A cluster with ValidatingAdmissionPolicy (aidc user add needs it).
    *"api-resources"*) echo validatingadmissionpolicies.admissionregistration.k8s.io ;;
    *"get configmap git-settings"*) [ "${K_NO_SETTINGS:-}" != 1 ] || { echo 'i/o timeout' >&2; exit 1; }; printf '%b' "${K_IN_FORCE:-}" ;;
    *"get configmap git-repos"*)
        [ "${K_CM_EXISTS:-}" = 1 ] && echo '{"metadata":{"resourceVersion":"7"},"data":{"repos":"o/r\n"}}' ;;
    *"create -f -"*|*"replace -f -"*) cat >> "$K_CMS" ;;
    *"apply -f -"*)
        # The image check before the git container is moved (lib.sh, k8s_images_check) is not the
        # git container: kept apart, so what it is made of reads as before.
        _doc=$(cat)
        case "$_doc" in *"app: image-check"*) printf '%s\n' "$_doc" >> "${K_APPLIED}.image-check"; exit 0 ;; esac
        { echo ---; printf '%s\n' "$_doc"; } >> "$K_APPLIED"
        [ "${K_UNCHANGED:-}" = 1 ] && echo "deployment.apps/git unchanged" || echo "deployment.apps/git configured" ;;
    *"get pod repo-dir-"*"jsonpath"*)
        case "$*" in *"repo-dir-${K_FAIL_STEP:-none}-"*) printf Failed ;; *) printf Succeeded ;; esac ;;
    *"logs repo-dir-"*) echo "ready" ;;
    *"exec git-7d9f-abc -c git -- gitctl protection"*|*"exec git-7d9f-abc -c gitreq -- gitctl protect "*)
        printf '%b' "${K_PROT:-repo o/r\ndefault main\nforce-push blocked\ndeletion blocked\nmerge-commit allowed\nsquash allowed\nrebase allowed\n}"; echo end ;;
    *"exec git-7d9f-abc -c git -- gitctl tidy"*) printf 'deleted-remote feat\nremoved-worktree /home/alice/r/wt\nunpushed 2 other\norphaned /home/alice/r/old\nend\n' ;;
    *"exec git-7d9f-abc -c gitreq -- git-requests first-use"*) [ -n "${K_FIRST:-}" ] && printf '%b\nend\n' "$K_FIRST" ;;
    *"exec git-7d9f-abc -c gitreq -- git-requests pr-base"*)
        [ "${K_NO_BASE:-}" = 1 ] && { echo 'git-requests: no base branch given and origin has no default' >&2; exit 1; }
        echo main ;;
    *"exec git-7d9f-abc -c gitreq -- git-requests list"*) printf 'ID  RECEIVED\nabc\033[31m  x\n' ;;
    *"exec -i git-7d9f-abc -c gitreq -- git-requests mode"*) cat > "$K_STDIN"; echo "mode set" ;;
    *"get deployment,statefulset -l aidc/session=demo"*) [ "${K_NO_SESSION:-}" = 1 ] || echo "dev statefulset.apps/demo-dev" | pick ;;
    *"get statefulset demo-dev -o jsonpath"*) printf '%s' "${K_TOKEN-$(printf 'f%.0s' $(seq 64))}" ;;
    *"exec git-7d9f-abc -c git -- gitctl"*|*"exec git-7d9f-abc -c gitreq -- gitctl"*|*"exec -i git-7d9f-abc -c gitreq -- bash -c"*|*"exec git-7d9f-abc -c gitreq -- git-requests"*)
        [ "${K_EXEC_FAIL:-}" = 1 ] && { echo 'gitctl: refused: no GitHub login' >&2; exit 1; }
        cat >/dev/null 2>&1 || true; echo "ok: $*" | cut -c1-80 ;;
    *"rollout status"*) [ "${K_ROLLOUT_FAIL:-}" = 1 ] && { echo 'timed out' >&2; exit 1; } ;;
    *"get pvc transcripts"*) [ "${K_TRANSCRIPTS_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        [ "${K_NO_TRANSCRIPTS:-}" = 1 ] || echo "persistentvolumeclaim/transcripts" ;;
    # git-home's size now (K_GIT_HOME; none by default: a first setup), and whether the storage
    # class grows claims (K_SC_EXPAND, true by default). K_GIT_HOME_READ_FAIL=1: no answer.
    *"get pvc git-home -o jsonpath={.status.phase}"*) printf '%s' "${K_GIT_HOME_PHASE:-Bound}" ;;
    *"get pvc git-home -o jsonpath"*) [ "${K_GIT_HOME_READ_FAIL:-}" = 1 ] && { echo 'Unable to connect to the server' >&2; exit 1; }
        printf '%s' "${K_GIT_HOME:-}" ;;
    *"get storageclass"*"allowVolumeExpansion"*) printf '%s' "${K_SC_EXPAND:-true}" ;;
    *"get pvc claude-config"*) [ "${K_NO_CLAUDE_CONFIG:-}" = 1 ] || echo "persistentvolumeclaim/claude-config" ;;
    *"get deployment claude-broker"*) [ "${K_BROKER:-}" = 1 ] && printf 'claude-broker|1' ;;
    *"exec deployment/claude-broker"*) : ;;
    *"get pvc disk"*)
        [ "${K_PVC_WARN:-}" = 1 ] && echo "Warning: client version skew" >&2
        [ "${K_NO_DISK:-}" = 1 ] || printf 'Bound' ;;
    *"get pod -l app=git"*)
        if [ "${K_NO_POD:-}" = 1 ]; then echo '{"items":[]}'
        else echo '{"items":[{"metadata":{"name":"git-old","deletionTimestamp":"2026-11-24T00:00:00Z"}},{"metadata":{"name":"git-7d9f-abc"}}]}'; fi ;;
    *"get deployment git"*) [ "${K_NO_DEP:-}" = 1 ] || echo "deployment.apps/git" ;;
    # git setup's closing question (gitctl status: yes, no, unknown), from the same K_GH
    *"exec git-7d9f-abc -c git -- sh -c gitctl status 2>/dev/null")
        case "${K_GH:-no}" in yes) echo yes ;; no) echo no ;; *) echo unknown ;; esac ;;
    *"exec git-7d9f-abc -c git -- sh -c"*)
        [ "${K_EXEC_FAIL:-}" = 1 ] && { echo 'error: unable to upgrade connection' >&2; exit 1; }
        if [ -n "${K_STATUS_REAL:-}" ]; then
            # The status script itself, run here against fake gitctl and git-requests.
            while [ "$1" != -- ]; do shift; done; shift 3
            PATH="$K_STATUS_REAL:$PATH" exec sh -c "$1"
        fi
        echo "github=${K_GH:-no}"; echo "waiting=${K_WAITING:-0}"
        [ "${K_NO_STORAGE:-}" = 1 ] || { echo "storage-copies ${K_COPIES:-1048576}"; echo "storage-bundles ${K_BUNDLES:-0}"; } ;;
    *"get networkpolicy -o name"*)
        echo "networkpolicy.networking.k8s.io/default-deny"
        [ "${K_NO_GIT_POLICY:-}" = 1 ] || echo "networkpolicy.networking.k8s.io/git-egress" ;;
esac
exit 0
STUB
chmod +x "$SCRATCH/bin/kubectl"
# A docker that answers nothing, so no case reaches this machine's real daemon.
printf '#!/bin/sh\necho "Cannot connect to the Docker daemon" >&2\nexit 1\n' > "$SCRATCH/bin/docker"; chmod +x "$SCRATCH/bin/docker"

export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_LOG="$SCRATCH/kubectl.log" \
    K_APPLIED="$SCRATCH/applied.yaml" K_CMS="$SCRATCH/configmaps.json" TERM=xterm-test K_STDIN="$SCRATCH/stdin"
# shellcheck source=lib/stub-tools.sh
# The image check before moving a service (lib.sh, k8s_images_check) gets no answer from the
# stand-in cluster here: it goes on at once (its own tests: test-k8s-session.sh).
export AIDC_K8S_IMAGE_CHECK_WAIT=0
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
# backend: kubernetes: the cluster is this user's default (aidc_default_backend), so aidc git and
# aidc repo talk to its git container; a kubernetes: block alone would leave them on Docker.
cat > "$HOME/.config/aidc/config.yaml" <<'EOF'
backend: kubernetes
kubernetes:
  context: lab
  user: alice
  storage_class: shared-disk
  session_storage_class: scratch
  tolerations:
    - {key: role, operator: Equal, value: dev, effect: NoSchedule}
EOF
run() { : > "$K_APPLIED"; : > "$K_LOG"; : > "$K_CMS"; "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null; echo "exit=$?"; }
q() { yq -N ea "$1" -o=json -I=0 "$K_APPLIED"; }
VERSION_TAG=$(head -n1 "$AIDC_ROOT/VERSION" | tr '+' '_')

echo "=== aidc git start: the manifest ==="
gh_size() { q 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "git-home") | .spec.resources.requests.storage' | tail -1 | tr -d '"'; }
out=$(run git setup)
assert_eq "a first setup: git-home at the default, room for Claude Code's kept versions" "4Gi" "$(gh_size)"
out=$(K_GIT_HOME=1Gi run git setup)
assert_eq "a smaller git-home grows to the default where its class allows it" "4Gi" "$(gh_size)"
assert_has "...said once" "your git container's home grows from 1Gi to 4Gi" "$out"
out=$(K_GIT_HOME=1Gi K_GIT_HOME_PHASE=Pending run git setup)
assert_eq "one not bound yet stays as it is: the cluster refuses to resize it" "1Gi" "$(gh_size)"
out=$(K_GIT_HOME=1Gi K_SC_EXPAND=false run git setup)
assert_eq "a class that cannot grow it: it stays (never applied smaller or refused)" "1Gi" "$(gh_size)"
assert_has "...with a warning saying why it matters" "cannot grow it to 4Gi: Claude Code's updates may fill it" "$out"
out=$(K_GIT_HOME=8Gi run git setup)
assert_eq "a larger git-home is never shrunk" "8Gi" "$(gh_size)"
out=$(K_GIT_HOME=2Gi run git setup)
assert_eq "...nor one grown by hand to between (2Gi grows to the default)" "4Gi" "$(gh_size)"
out=$(K_GIT_HOME_READ_FAIL=1 run git setup)
assert_has "its size unread: refused, nothing applied" "cannot read your git container's home" "$out"
assert_eq "...nothing applied" "" "$(gh_size)"
out=$(run git setup)
assert_has "setup reports the container ready" "the git container is ready" "$out"
assert_has "and exits 0" "exit=0" "$out"
assert_has "and points the user at adding their own GitHub login" "aidc git login" "$out"
out=$(K_GH=yes run git setup)
assert_has "logged in already: setup says so" "the git container is ready (git mode: ask), logged in to GitHub." "$out"
assert_not_has "...and never sends the user to log in again" "aidc git login" "$out"
out=$(K_GH=stored run git setup)
assert_has "GitHub did not confirm the login: said as not known, never as not logged in" "whether GitHub accepts its login is not known now" "$out"
out=$(run git setup)
assert_eq "it applies the egress policy, the request holder's settings, the home, login and private-copy claims and the Deployment, nothing else" \
    "NetworkPolicy/git-egress ConfigMap/git-settings PersistentVolumeClaim/git-home PersistentVolumeClaim/git-cred PersistentVolumeClaim/git-run Deployment/git" \
    "$(yq -N e 'select(.kind != "Pod" and .kind != null) | [.kind, .metadata.name] | join("/")' "$K_APPLIED" | grep . | paste -sd' ' -)"
assert_eq "everything goes in the user's namespace" "aidc-u-alice" "$(q '.metadata.namespace' | sort -u | tr -d '"')"
assert_has "it waits for the Deployment to be ready" "rollout status deployment/git" "$(cat "$K_LOG")"
assert_eq "every volume mount in the git pod names a volume the pod declares" "" \
    "$(yq -N ea 'select(.kind == "Deployment" or .kind == "Pod" or .kind == "StatefulSet") | (.spec.template.spec // .spec) as $p | ([($p.containers[], $p.initContainers[]?) | .volumeMounts[]?.name] - [$p.volumes[]?.name]) | .[]' "$K_APPLIED" | sort -u | paste -sd' ' -)"
dep() { q "select(.kind == \"Deployment\") | $1" | tail -1; }
pod() { dep ".spec.template.spec | $1"; }
assert_eq "one replica, replaced not rolled (two would share one home and race on repos)" '[1,"Recreate"]' \
    "$(dep '[.spec.replicas, .spec.strategy.type]')"
assert_eq "no API token, no service links, Quad9 DNS only" '[false,false,"None",["9.9.9.9","149.112.112.112"]]' \
    "$(pod '[.automountServiceAccountToken, .enableServiceLinks, .dnsPolicy, .dnsConfig.nameservers]')"
# sudo (setuid) is how the wrapped git and gh reach the users that run the real ones; the
# capabilities are exactly a user switch's, so it can become those users and nothing more.
assert_eq "the git container runs as uid 2000, its own group, unprivileged, with only a user switch's capabilities" \
    '{"runAsUser":2000,"runAsGroup":2000,"runAsNonRoot":true,"privileged":false,"allowPrivilegeEscalation":true,"capabilities":{"drop":["ALL"],"add":["SETUID","SETGID","AUDIT_WRITE"]}}' \
    "$(pod '.containers[] | select(.name == "git") | .securityContext')"
assert_eq "the pod adds the session group (1000) and the runtime's seccomp profile" \
    '{"supplementalGroups":[1000],"seccompProfile":{"type":"RuntimeDefault"}}' "$(pod '.securityContext')"
assert_eq "no container or init container is privileged" "[]" \
    "$(pod '[(.containers[], .initContainers[]) | select(.securityContext.privileged == true)]')"
assert_eq "the root init step keeps only the capabilities a copy and chown need" \
    '{"runAsUser":0,"runAsGroup":0,"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"],"add":["CHOWN","FOWNER","DAC_OVERRIDE"]}}' \
    "$(pod '.initContainers[] | select(.name == "seed-home") | .securityContext')"
assert_has "a new home is seeded from the image only once, owned by the git user, private" \
    "[ -e /seed/.profile ] || cp -a /home/git/. /seed/; chown 2000:2000 /seed && chmod 0700 /seed" \
    "$(pod '.initContainers[] | select(.name == "seed-home") | .command')"
assert_has "the login's home is gitcred's (2001), not listable by the git user" \
    "chown 2001:2001 /cred && chmod 0711 /cred" \
    "$(pod '.initContainers[] | select(.name == "seed-home") | .command')"
assert_eq "it lands where sessions land, with their tolerations" \
    '[{"kubernetes.io/hostname":"n1"},[{"key":"role","operator":"Equal","value":"dev","effect":"NoSchedule"}]]' \
    "$(pod '[.nodeSelector, .tolerations]')"
assert_eq "its image is aidc's gitctl from the in-cluster registry, pulled every time" \
    "[\"localhost:5000/aidc/gitctl:${VERSION_TAG}\",\"Always\"]" \
    "$(pod '.containers[] | select(.name == "git") | [.image, .imagePullPolicy]')"
assert_eq "every aidc image in it is pulled every time" "[]" \
    "$(pod '[(.containers[], .initContainers[]) | select(.imagePullPolicy != "Always")]')"
assert_eq "the user's disk at /home/<user> (one path everywhere), its own home at /home/git, the login at gitcred's home, the private copies at gitrun's store" \
    '[{"name":"disk","mountPath":"/home/alice"},{"name":"home","mountPath":"/home/git"},{"name":"cred","mountPath":"/var/lib/gitctl/gitcred"},{"name":"run-store","mountPath":"/var/lib/gitctl/gitrun"},{"name":"repos","mountPath":"/etc/aidc/git-repos","readOnly":true},{"name":"settings","mountPath":"/etc/aidc/git-settings","readOnly":true},{"name":"transcripts","mountPath":"/var/aidc/transcript-out","subPath":"git"},{"name":"claude-config","mountPath":"/home/git/.claude","subPath":"git"}]' \
    "$(pod '.containers[] | select(.name == "git") | .volumeMounts')"
assert_eq "...its Claude config dir its own folder of claude-config (the account broker writes there); the holder has none" "[]" \
    "$(pod '[.containers[] | select(.name != "git") | .volumeMounts[] | select(.name == "claude-config")]')"
assert_has "the root step gives that folder to the git user, with group 1000 (the broker's) able to write its credentials" \
    'd=/claude-config/git && mkdir -p \"$d\" && chown 2000:1000 \"$d\" && chmod 0770 \"$d\"' \
    "$(pod '.initContainers[] | select(.name == "seed-home") | .command[2]')"
assert_eq "it is filled once, as the git user, from the agent's own Claude config, its history included" \
    '[{"runAsUser":2000,"runAsGroup":2000,"runAsNonRoot":true,"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},[{"name":"home","mountPath":"/seed","readOnly":true},{"name":"claude-config","mountPath":"/claude-config-own","subPath":"git"}],false]' \
    "$(pod '.initContainers[] | select(.name == "claude-seed") | [.securityContext, .volumeMounts, (.command[2] | test("exclude"))]')"
# Run the fill for real (GNU tar, as the image's) on scratch folders: the folder the root step
# made 0770 stays 0770, or the broker (group 1000) cannot write the agent's credentials until
# the pod's next start; a home's .claude is 0755, and extracting its "." would copy that over.
seed_cmd=$(pod '.initContainers[] | select(.name == "claude-seed") | .command[2]' | yq -p json -o tsv '.')
sd="$SCRATCH/seedrun"; mkdir -p "$sd/seed/.claude" "$sd/own"; chmod 0755 "$sd/seed/.claude"; chmod 0770 "$sd/own"
: > "$sd/seed/.claude/history.jsonl"
( sh -c "$(printf '%s' "$seed_cmd" | sed -e "s#/claude-config-own#$sd/own#g" -e "s#/seed/#$sd/seed/#g")" ) >/dev/null 2>&1
# shellcheck source=lib/linux-only.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/linux-only.sh"
if linux_only "the fill run for real (GNU tar on another system changes the folder's mode)"; then
assert_eq "...and filling it keeps the folder 0770 (the broker's group can still write)" "770 yes" \
    "$(stat -c %a "$sd/own") $([ -e "$sd/own/history.jsonl" ] && echo yes || echo no)"
fi
assert_eq "the volumes are the user's disk claim, the git-home, git-cred and git-run claims, the transcript mirror and claude-config claims, and the two read-only lists" \
    '[{"name":"disk","persistentVolumeClaim":{"claimName":"disk"}},{"name":"home","persistentVolumeClaim":{"claimName":"git-home"}},{"name":"cred","persistentVolumeClaim":{"claimName":"git-cred"}},{"name":"run-store","persistentVolumeClaim":{"claimName":"git-run"}},{"name":"transcripts","persistentVolumeClaim":{"claimName":"transcripts"}},{"name":"claude-config","persistentVolumeClaim":{"claimName":"claude-config"}},{"name":"repos","configMap":{"name":"git-repos","defaultMode":292}},{"name":"settings","configMap":{"name":"git-settings","defaultMode":292}}]' \
    "$(pod '.volumes')"
assert_has "the agent's own folder of the transcript mirror is readied by the root step: the git user's, private, its old hook events gone" \
    'd=/mirror/git && mkdir -p \"$d\" && rm -rf -- \"$d/hook-events\" && chown 2000:2000 \"$d\" && chmod 0700 \"$d\"' \
    "$(pod '.initContainers[] | select(.name == "seed-home") | .command')"
assert_eq "only the root step mounts the whole mirror; the agent sees its own folder, the holder none" \
    '[{"name":"transcripts","mountPath":"/mirror"}] [{"name":"transcripts","mountPath":"/var/aidc/transcript-out","subPath":"git"}]' \
    "$(pod '[.initContainers[] | .volumeMounts[] | select(.name == "transcripts")]') $(pod '[.containers[] | .volumeMounts[] | select(.name == "transcripts")]')"
# The list of repos the user added is the one thing gitctl takes "added" from: read-only in the
# pod, a ConfigMap no one in the namespace can write (no container holds an API token), made
# here when missing and never rewritten by setup.
assert_eq "the list of added repos is mounted read-only (0444) in every container that has it, and in no init step" \
    '[{"name":"repos","mountPath":"/etc/aidc/git-repos","readOnly":true},{"name":"repos","mountPath":"/etc/aidc/git-repos","readOnly":true}]' \
    "$(pod '[(.containers[], .initContainers[]) | .volumeMounts[] | select(.name == "repos")]')"
assert_eq "no container can reach the API to change it (no service account token)" false "$(pod '.automountServiceAccountToken')"
assert_eq "setup makes the list when there is none, empty, labelled for the user" \
    '{"kind":"ConfigMap","metadata":{"name":"git-repos","namespace":"aidc-u-alice","labels":{"app.kubernetes.io/managed-by":"aidc","aidc/user":"alice","app":"git"}},"data":{"repos":""}}' \
    "$(jq -c '{kind, metadata, data}' "$K_CMS")"
assert_has "by create (never over one that exists)" "create -f -" "$(cat "$K_LOG")"
cm_line=$(grep -n "create -f -" "$K_LOG" | head -1 | cut -d: -f1); dep_line=$(grep -n "apply -f -" "$K_LOG" | head -1 | cut -d: -f1)
assert_eq "before the pod that mounts it is applied" yes "$([ "${cm_line:-99}" -lt "${dep_line:-0}" ] && echo yes || echo no)"
assert_eq "the home and login claims (the user's secrets) are on the user's retained class, not the session one" \
    '"shared-disk"' "$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.name != "git-run") | .spec.storageClassName' | sort -u)"
assert_eq "the private copies (a cache of GitHub) are on the session class, 10Gi unless configured" '["scratch","10Gi"]' \
    "$(q 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "git-run") | [.spec.storageClassName, .spec.resources.requests.storage]')"
assert_has "gitrun's store is gitrun's alone (gitctl refuses one others can enter)" \
    "chown 2002:2002 /run-store && chmod 0700 /run-store" \
    "$(pod '.initContainers[] | select(.name == "seed-home") | .command')"
assert_eq "it is ready only when its tmux session is up" '["tmux","has-session","-t","main"]' \
    "$(pod '.containers[] | select(.name == "git") | .readinessProbe.exec.command')"
assert_eq "the egress policy, exactly: no ingress; Quad9 DNS; public addresses only" \
    '{"podSelector":{"matchLabels":{"app":"git"}},"policyTypes":["Ingress","Egress"],"egress":[{"to":[{"ipBlock":{"cidr":"9.9.9.9/32"}},{"ipBlock":{"cidr":"149.112.112.112/32"}}],"ports":[{"protocol":"UDP","port":53},{"protocol":"TCP","port":53}]},{"to":[{"ipBlock":{"cidr":"0.0.0.0/0","except":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","100.64.0.0/10","127.0.0.0/8"]}}]}]}' \
    "$(q 'select(.kind == "NetworkPolicy") | .spec')"
assert_eq "the policy selects exactly the pods the Deployment makes" '"git"' \
    "$(dep '.spec.template.metadata.labels.app')"
assert_has "every kubectl call uses the configured context" "--context lab apply" "$(cat "$K_LOG")"

assert_eq "the git container is told its request folder (its gh writes requests there), not the mode" \
    '[{"name":"AIDC_GIT_REQUESTS","value":"/home/alice/.aidc/git-requests"}]' \
    "$(pod '[.containers[] | select(.name == "git") | .env[] | select(.name == "AIDC_GIT_REQUESTS" or .name == "AIDC_GIT_MODE")]')"
assert_eq "setup makes the request folder on the disk, by the root folder step, for the request holder (gitreq, 2003; one the agent, 2000, held is given over)" \
    '["/home/alice/.aidc/git-requests","/home/alice","requests","2000","2003"]' \
    "$(q 'select(.kind == "Pod") | .spec.containers[0].command[4:9]')"
assert_eq "a Deployment that applied changed rolls by itself: no restart" "" "$(grep 'rollout restart' "$K_LOG")"
out=$(K_UNCHANGED=1 run git setup)
assert_has "an unchanged Deployment (same tag, maybe a rebuilt image) is restarted, so the pod pulls the image again" \
    "rollout restart deployment/git" "$(cat "$K_LOG")"
assert_eq "restarted before setup waits for it" yes \
    "$([ "$(grep -n 'rollout restart' "$K_LOG" | cut -d: -f1)" -lt "$(grep -n 'rollout status' "$K_LOG" | cut -d: -f1)" ] && echo yes || echo no)"
out=$(K_FAIL_STEP=requests run git setup)
assert_has "a request folder that cannot be made fails setup, saying so" "its request folder /home/alice/.aidc/git-requests could not be made" "$out"
cp "$HOME/.config/aidc/config.yaml" "$SCRATCH/config.bak"
printf '  git_mode: rules\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_has "kubernetes.git_mode reaches the request holder's settings" "mode=rules" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings')"
assert_not_has "not the environment of any container" "AIDC_GIT_MODE" "$(q 'select(.kind == "Deployment") | .spec.template.spec.containers[].env[]?')"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf '  git_mode: yolo\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_has "a git_mode that is not ask or rules is refused, naming the key" "kubernetes.git_mode 'yolo' is not ask, own-branch or rules" "$out"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  mode: rules\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_has "git.mode, the key Docker reads, reaches the cluster's request holder too" "mode=rules" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings')"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf '  git_mode: rules\ngit:\n  mode: ask\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_has "git.mode comes before the 2.0 betas' kubernetes.git_mode" "mode=ask" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings')"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  mode: yolo\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_has "a bad git.mode is refused in a cluster, naming git.mode" "git.mode 'yolo' is not ask, own-branch or rules" "$out"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  orchestrator_approve: false\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_eq "git.orchestrator_approve: false reaches the cluster's request holder" "orchestrator=no" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings' | jq -r . | grep '^orchestrator=')"
assert_has "aidc git status shows it" "approve:  only a person, with aidc git approve (git.orchestrator_approve: false)" "$(run git status)"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  orchestrator_approve: nope\n' >> "$HOME/.config/aidc/config.yaml"
assert_has "a bad one is refused in a cluster" "git.orchestrator_approve: true or false" "$(run git setup)"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  admin_merge: [o/r]\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_has "git.admin_merge reaches the cluster's request holder" "admin_merge=o/r" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings')"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  repo_modes: {o/r: own-branch, o/x: ask}\n  orchestrator_approve: false\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_eq "git.repo_modes reaches the cluster's request holder, beside the other settings" "admin_merge=|repo_modes=o/r:own-branch o/x:ask|orchestrator=no" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings' | sed 's/^"//; s/"$//; s/\\n/\n/g' | grep -E '^(admin_merge|repo_modes|orchestrator)=' | paste -sd'|' -)"
# Started from a machine whose config lacks them, the settings another machine applied are lost.
out=$(K_IN_FORCE='mode=ask\nadmin_merge=O/R o/keep\nrepo_modes=o/r:own-branch o/z:ask\n' run git setup)
assert_has "a start that takes a repo out of admin merge mode says so" "WARNING: o/r is no longer in admin merge mode" "$out"
assert_has "...or its own mode" "WARNING: o/z no longer has a git mode of its own (it was ask)" "$out"
: > "$K_APPLIED"
out=$(K_NO_SETTINGS=1 run git setup)
assert_has "settings in force that cannot be read: nothing is applied, since what would be lost is unknown" "cannot read the git settings in force" "$out"
assert_not_has "..." "name: git-settings" "$(cat "$K_APPLIED")"
mkdir -p "$HOME/.config/aidc/synced"; printf 'git:\n  admin_merge: [o/keep, o/r]\n' > "$HOME/.config/aidc/synced/git.yaml"
out=$(K_IN_FORCE='admin_merge=O/R o/keep\n' run git setup)
assert_has "the synced git.yaml is used in a cluster too" "admin_merge=o/keep o/r" \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings')"
assert_not_has "...nothing lost, nothing said" "no longer" "$out"
printf 'git:\n  admin_merge: [bad]\n' > "$HOME/.config/aidc/synced/git.yaml"
assert_has "a bad entry in it names that file, not the config" "bad is not owner/name (in ${HOME}/.config/aidc/synced/git.yaml)" "$(run git setup)"
rm -rf "$HOME/.config/aidc/synced"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  repo_modes: {o/r: maybe}\n' >> "$HOME/.config/aidc/config.yaml"
assert_has "a bad git.repo_modes is refused in a cluster" "git.repo_modes: a map of owner/name to ask, own-branch or rules" "$(run git setup)"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
printf 'git:\n  admin_merge: [not-a-slug]\n' >> "$HOME/.config/aidc/config.yaml"
out=$(run git setup)
assert_has "a bad git.admin_merge is refused in a cluster" "git.admin_merge: a list of owner/name" "$out"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
out=$(run git setup)

echo "=== the git agent: an aidc session, its Claude refreshed, ask mode handed to it ==="
assert_eq "the Deployment and its pod carry the reserved session label (aidc's lookup finds the git agent)" '["git","git"]' \
    "$(dep '[.metadata.labels["aidc/session"], .spec.template.metadata.labels["aidc/session"]]')"
assert_eq "the selector is unchanged (a Deployment's selector cannot change)" '{"app":"git"}' "$(dep '.spec.selector.matchLabels')"
genv=$(pod '.containers[] | select(.name == "git") | .env')
# The request holder: a container of its own, as gitreq, out of the agent's reach (owner ruling
# 2026-11-26): kubectl exec cannot choose a user, so the user's aidc git approve|deny|mode reach
# gitreq by exec into it, which nothing in the agent's container can.
assert_eq "the request watcher runs in the pod's gitreq container, as gitreq (2003), with only a user switch's capabilities" \
    '["/opt/aidc/lib/gitctl/git-requests.sh","watch"] {"runAsUser":2003,"runAsGroup":2003,"runAsNonRoot":true,"privileged":false,"allowPrivilegeEscalation":true,"capabilities":{"drop":["ALL"],"add":["SETUID","SETGID","AUDIT_WRITE"]}}' \
    "$(pod '.containers[] | select(.name == "gitreq") | .command') $(pod '.containers[] | select(.name == "gitreq") | .securityContext')"
assert_eq "it has the disk, the login and private copies (gitctl's sudo), and the two read-only lists; never the agent's home" \
    '[{"name":"disk","mountPath":"/home/alice"},{"name":"cred","mountPath":"/var/lib/gitctl/gitcred"},{"name":"run-store","mountPath":"/var/lib/gitctl/gitrun"},{"name":"repos","mountPath":"/etc/aidc/git-repos","readOnly":true},{"name":"settings","mountPath":"/etc/aidc/git-settings","readOnly":true}]' \
    "$(pod '.containers[] | select(.name == "gitreq") | .volumeMounts')"
assert_eq "its settings name the request folder, the disk and the user's mode" \
    '"requests=/home/alice/.aidc/git-requests\ndisk=/home/alice\nmode=ask\nadmin_merge=\n"' \
    "$(q 'select(.kind == "ConfigMap" and .metadata.name == "git-settings") | .data.settings')"
assert_not_has "the agent's container no longer runs or notifies a watcher of its own" "AIDC_GIT_NOTIFY" "$genv"
assert_not_has "..." "AIDC_GIT_WATCH_HERE" "$genv"
assert_has "it knows its session name" '{"name":"AIDC_SESSION","value":"git"}' "$genv"
assert_eq "an existing home gets the image's Claude: refresh-claude runs after the seed, as the git user, with nothing; then its Claude config is filled" \
    '["seed-home","refresh-claude","claude-seed"] {"runAsUser":2000,"runAsGroup":2000,"runAsNonRoot":true,"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}' \
    "$(pod '[.initContainers[].name]') $(pod '.initContainers[] | select(.name == "refresh-claude") | .securityContext')"
assert_eq "it reads the image's own home and writes the home claim only" \
    '["/opt/aidc/lib/gitctl/claude-refresh.sh","/home/git","/seed"] [{"name":"home","mountPath":"/seed"}]' \
    "$(pod '.initContainers[] | select(.name == "refresh-claude") | .command') $(pod '.initContainers[] | select(.name == "refresh-claude") | .volumeMounts')"

echo "=== aidc git start: run again ==="
nopod() { yq -N e 'select(.kind != "Pod")' "$K_APPLIED"; }
first=$(nopod)
out=$(run git setup)
assert_has "a second setup succeeds" "exit=0" "$out"
assert_eq "it applies the same manifests (apply leaves what is right alone)" "$first" "$(nopod)"
assert_not_has "and deletes nothing but its own one-shot folder pod (the home claim holds the user's secrets)" " delete " \
    "$(grep -v -e ' delete pod repo-dir-requests-' -e ' delete deployment git-image-check ' "$K_LOG")"

out=$(K_CM_EXISTS=1 run git setup)
assert_eq "run again with the list there, setup leaves it as it is" "" "$(cat "$K_CMS")$(grep -E 'create -f -|replace -f -' "$K_LOG")"
echo "=== aidc git start: the transcript mirror claim made when missing ==="
out=$(K_NO_TRANSCRIPTS=1 run git setup)
assert_has "exit 0" "exit=0" "$out"
assert_eq "the user's mirror claim is made first, on the session class, labelled for the user only" \
    '{"name":"transcripts","labels":{"app.kubernetes.io/managed-by":"aidc","aidc/user":"alice"},"class":"scratch"}' \
    "$(yq -N e 'select(.kind == "PersistentVolumeClaim") | {"name": .metadata.name, "labels": .metadata.labels, "class": .spec.storageClassName}' -o=json -I=0 "$K_APPLIED" | head -1)"

out=$(K_TRANSCRIPTS_READ_FAIL=1 run git setup)
assert_has "a cluster that does not say whether the mirror claim is there stops setup" \
    "cannot read the transcript mirror claim in aidc-u-alice: the cluster did not answer" "$out"
assert_eq "...before the git container is applied" "" \
    "$(yq -N e 'select(.kind == "Deployment") | .metadata.name' "$K_APPLIED")"

echo "=== aidc git start: failures ==="
out=$(K_NO_DISK=1 run git setup)
assert_has "no disk: says to add the user first" "run \`aidc user add alice\` first" "$out"
assert_has "and exits 1" "exit=1" "$out"
assert_not_has "and applies nothing" "apply" "$(cat "$K_LOG")"
out=$(K_DOWN=1 run git setup)
assert_has "a cluster that does not answer is said so, not 'no disk'" "the cluster did not answer" "$out"
assert_not_has "and is not reported as a missing user" "aidc user add" "$out"
out=$(K_PVC_WARN=1 run git setup)
assert_has "a kubectl warning on a disk read that worked is not 'no disk'" "exit=0" "$out"
assert_not_has "and does not send the user to add a disk" "aidc user add" "$out"
out=$(K_ROLLOUT_FAIL=1 run git setup)
assert_has "a container that never gets ready is reported with where to look" "did not become ready" "$out"
assert_has "and exits 1" "exit=1" "$out"
out=$(run git setup extra)
assert_has "setup takes no arguments" "takes no arguments" "$out"
out=$("$AIDC_ROOT/scripts/aidc" git frobnicate 2>&1 </dev/null); rc=$?
assert_eq "an unknown subcommand exits 2" "2" "$rc"

echo "=== aidc git attach ==="
out=$(run git attach)
assert_has "attach opens the running pod's tmux as the container's own user, with the caller's terminal" \
    "--context lab -n aidc-u-alice exec -it git-7d9f-abc -c git -- env TERM=xterm-test sh -c" "$(cat "$K_LOG")"
assert_has "...asking first who is there" "aidc-attach ask aidc git attach" "$(cat "$K_LOG")"
assert_not_has "it never attaches to a pod that is being replaced" "git-old" "$(grep ' exec ' "$K_LOG")"
out=$(K_NO_POD=1 run git attach)
assert_has "no running container: says to set it up" "run \`aidc git start\`" "$out"
assert_has "and exits 1" "exit=1" "$out"
out=$(K_DOWN=1 run git attach)
assert_has "a cluster that does not answer is said so" "the cluster did not answer" "$out"

out=$(run attach git --backend kubernetes)
assert_has "aidc attach git is the same as aidc git attach" \
    "exec -it git-7d9f-abc -c git -- env TERM=xterm-test sh -c" "$(cat "$K_LOG")"

echo "=== aidc git mode: a session's own git mode ==="
out=$(run git mode)
assert_has "with no arguments it lists the modes" "exec git-7d9f-abc -c gitreq -- git-requests modes" "$(cat "$K_LOG")"
: > "$K_STDIN"
out=$(run git mode demo rules)
assert_has "rules: the session's token is read from its StatefulSet" "get statefulset demo-dev -o jsonpath" "$(cat "$K_LOG")"
assert_has "and handed to the git container on stdin, never on its command line" \
    "exec -i git-7d9f-abc -c gitreq -- git-requests mode demo rules" "$(cat "$K_LOG")"
assert_eq "..." "$(printf 'f%.0s' $(seq 64))" "$(tr -d '\n' < "$K_STDIN")"
assert_not_has "..." "ffffffff" "$(grep -v 'get statefulset' "$K_LOG")"
out=$(K_TOKEN="" run git mode demo rules)
assert_has "a session made before tokens: says to create it again" "create it again" "$out"
assert_has "and exits 1" "exit=1" "$out"
out=$(K_NO_SESSION=1 run git mode demo rules)
assert_has "no such session is refused" "no session 'demo'" "$out"
: > "$K_STDIN"
out=$(run git mode demo default)
assert_has "default, too, is keyed on the session's token, handed over on stdin" "exec -i git-7d9f-abc -c gitreq -- git-requests mode demo default" "$(cat "$K_LOG")"
assert_eq "..." "$(printf 'f%.0s' $(seq 64))" "$(tr -d '\n' < "$K_STDIN")"
: > "$K_STDIN"
out=$(run git mode demo ask)
assert_has "ask holds one session to approval, keyed on its token the same way" "exec -i git-7d9f-abc -c gitreq -- git-requests mode demo ask" "$(cat "$K_LOG")"
assert_eq "..." "$(printf 'f%.0s' $(seq 64))" "$(tr -d '\n' < "$K_STDIN")"
out=$(run git mode demo yolo)
assert_has "an unknown mode is refused" "not rules, own-branch, ask or default" "$out"
out=$(run git mode git rules)
assert_has "the git agent has no mode of its own: its requests always wait" "the git agent has no mode" "$out"

echo "=== aidc git status ==="
out=$(K_GH=yes run git status)
assert_has "the running pod is named" "pod:      git-7d9f-abc, running" "$out"
assert_has "a confirmed GitHub login is yes" "github:   logged in" "$out"
assert_not_has "no SSH key row (the login is gh over https)" "ssh key" "$out"
assert_has "the git mode is shown (ask by default)" "mode:     ask" "$out"
assert_has "no waiting requests is none" "requests: none" "$out"
mkdir -p "$SCRATCH/fake"
printf '#!/bin/sh\ncase "$1" in status) echo no ;; storage) echo "copies 0"; echo "bundles 0" ;; esac\n' > "$SCRATCH/fake/gitctl"
printf '#!/bin/sh\necho "ID  RECEIVED"\n[ -z "$FAKE_ROWS" ] || printf "%%b\\n" "$FAKE_ROWS"\n' > "$SCRATCH/fake/git-requests"
chmod +x "$SCRATCH/fake/gitctl" "$SCRATCH/fake/git-requests"
out=$(K_STATUS_REAL="$SCRATCH/fake" run git status)
assert_has "the status script in the container: no waiting requests is none, not unknown" "requests: none" "$out"
out=$(K_STATUS_REAL="$SCRATCH/fake" FAKE_ROWS='a x\nb y' run git status)
assert_has "and two are two" "requests: 2 waiting" "$out"
out=$(K_WAITING=3 run git status)
assert_has "waiting requests are counted, with where to see them" "requests: 3 waiting for your approval (aidc git requests)" "$out"
mkdir -p "$SCRATCH/fake2"; cp "$SCRATCH/fake/gitctl" "$SCRATCH/fake2/"
printf '#!/bin/sh\necho "git-requests: /home/alice/.aidc/git-requests is writable by others" >&2\nexit 1\n' > "$SCRATCH/fake2/git-requests"
chmod +x "$SCRATCH/fake2/git-requests"
out=$(K_STATUS_REAL="$SCRATCH/fake2" run git status)
assert_has "a request folder the watcher refuses: status gives its reason, not 'cannot be asked'" \
    "requests: NOT TAKEN: the request watcher cannot use its request folder: /home/alice/.aidc/git-requests is writable by others" "$out"
assert_has "while the login, asked in the same exec, is still answered" "github:   not logged in" "$out"
assert_has "the egress policy is reported enforced" "egress:   enforced" "$out"
out=$(run git status)
assert_has "no login is no, with what to do" "github:   not logged in (aidc git login)" "$out"
out=$(K_GH=stored run git status)
assert_has "a stored login GitHub did not confirm is unknown, not no" \
    "github:   unknown (GitHub did not confirm the login)" "$out"
out=$(K_EXEC_FAIL=1 run git status)
assert_has "a container that cannot be asked: login unknown" "github:   unknown" "$out"
assert_has "a container that cannot be asked: requests unknown" "requests: unknown" "$out"
assert_not_has "and never 'not logged in'" "not logged in" "$out"
out=$(K_DOWN=1 run git status)
assert_has "a cluster that does not answer: pod unknown" "pod:      unknown" "$out"
assert_has "login unknown" "github:   unknown" "$out"
assert_has "egress unknown, not 'not enforced'" "egress:   unknown" "$out"
assert_not_has "never 'not set up'" "not set up" "$out"
out=$(K_NO_POD=1 run git status)
assert_has "a Deployment with no running pod says not running" "pod:      not running" "$out"
out=$(K_NO_POD=1 K_NO_DEP=1 run git status)
assert_has "no Deployment says not set up, with the command" "pod:      not set up (run: aidc git start)" "$out"
out=$(run git status)
assert_has "storage: what the private copies and bundles take" "storage:  1.0 MiB (private copies 1.0 MiB, bundles 0 B)" "$out"
assert_not_has "under the threshold, no warning" "WARNING" "$out"
out=$(K_COPIES=1073741824 K_BUNDLES=1048576 run git status)
assert_has "above git.storage_warn (default 1Gi; the key Docker reads too) it warns, saying what to do" \
    "WARNING: over git.storage_warn (1Gi): aidc repo remove what you no longer work on" "$out"
cp "$HOME/.config/aidc/config.yaml" "$SCRATCH/config.bak"
printf '  git_storage_warn: 4Gi\n' >> "$HOME/.config/aidc/config.yaml"
out=$(K_COPIES=2147483648 run git status)
assert_not_has "the 2.0 betas' kubernetes.git_storage_warn is still the threshold" "WARNING" "$out"
out=$(K_COPIES=8589934592 run git status)
assert_has "and is named as the key in use" "WARNING: over kubernetes.git_storage_warn (4Gi)" "$out"
printf 'git:\n  storage_warn: 1Mi\n' >> "$HOME/.config/aidc/config.yaml"
out=$(K_COPIES=2147483648 run git status)
assert_has "git.storage_warn, as on Docker, comes first: its threshold and its name" "WARNING: over git.storage_warn (1Mi)" "$out"
cp "$SCRATCH/config.bak" "$HOME/.config/aidc/config.yaml"
out=$(K_NO_STORAGE=1 run git status)
assert_has "storage gitctl did not report is unknown" "storage:  unknown" "$out"
out=$(K_EXEC_FAIL=1 run git status)
assert_has "a container that cannot be asked: storage unknown" "storage:  unknown" "$out"
out=$(K_NO_GIT_POLICY=1 run git status)
assert_has "a missing egress policy is reported loudly" "NOT ENFORCED: NetworkPolicy missing: git-egress" "$out"

echo "=== push, pr, merge, tidy, protect, requests, login ==="
mkdir -p "$HOME/r"
xl() { grep ' exec ' "$K_LOG" | sed 's/^--context lab -n aidc-u-alice //'; }
out=$(run git push "$HOME/r" feat)
assert_has "push: gitctl push in the git container, the path mapped onto the disk" "exec git-7d9f-abc -c gitreq -- gitctl push /home/alice/r feat" "$(xl)"
assert_has "then the first-use protection check" "git-requests first-use /home/alice/r" "$(xl)"
assert_has "exit 0" "exit=0" "$out"
out=$(K_FIRST='repo o/r\ndefault main\nforce-push allowed\ndeletion allowed\nmerge-commit allowed' run git push "$HOME/r" feat)
assert_has "a first push to an unprotected repo shows the protections" "force pushes:   allowed" "$out"
assert_has "and offers aidc git protect" "aidc git protect" "$out"
out=$(K_EXEC_FAIL=1 run git push "$HOME/r" feat)
assert_has "a push the git container refused fails" "exit=1" "$out"
out=$(run git push /etc feat)
assert_has "a path off the disk is refused before anything runs" "must be under your home directory" "$out"
assert_eq "..." "" "$(xl)"
printf 'The body.\n' > "$SCRATCH/body.md"
out=$(run git pr "$HOME/r" feat --title "Add it" --body-file "$SCRATCH/body.md")
assert_has "pr: pushes first" "gitctl push /home/alice/r feat" "$(xl)"
assert_has "then opens the PR with the body on stdin and the title as an argument" "exec -i git-7d9f-abc -c gitreq -- bash -c" "$(xl)"
assert_has "..." "gitctl pr-create" "$(cat "$K_LOG")"
assert_has "exit 0" "exit=0" "$out"
assert_eq "the base is settled first, then the push" "pr-base|push" \
    "$(xl | grep -oE 'git-requests pr-base|gitctl push' | sed 's/.* //' | head -n2 | paste -sd'|')"
: > "$K_LOG"
out=$(K_NO_BASE=1 run git pr "$HOME/r" feat --title "Add it" --body-file "$SCRATCH/body.md")
assert_has "no base and no origin default: refused, saying nothing was pushed" "nothing pushed" "$out"
assert_has "..." "exit=1" "$out"
assert_not_has "and nothing is pushed" "gitctl push" "$(xl)"
assert_not_has "nor a pull request asked for" "bash -c" "$(xl)"
out=$(run git pr "$HOME/r" feat --title "Add it")
assert_has "pr needs a body file" "usage: aidc git pr" "$out"
out=$(run git merge "$HOME/r" 12)
assert_has "merge: gitctl pr-merge, then tidy" "gitctl pr-merge /home/alice/r 12" "$(xl)"
assert_has "..." "gitctl tidy /home/alice/r" "$(xl)"
assert_has "and the tidy report names what went and what is left" "deleted on GitHub: feat" "$out"
assert_has "..." "unpushed: other (2 commit(s) on no GitHub branch)" "$out"
assert_has "..." "orphaned worktree folder (its record is gone): /home/alice/r/old" "$out"
out=$(run git merge "$HOME/r" "12;x")
assert_has "a PR number that is not one is refused" "not a pull request number" "$out"
out=$(run git tidy "$HOME/r")
assert_has "tidy one repo" "== /home/alice/r" "$out"
assert_has "..." "left for you:" "$out"
out=$(run git protect "$HOME/r")
assert_has "protect: nothing missing, nothing asked, nothing changed" "nothing to turn on" "$out"
assert_not_has "..." "gitctl protect " "$(xl)"
: > "$K_LOG"
out=$(K_PROT='repo o/r\ndefault main\nforce-push allowed\ndeletion allowed\nmerge-commit allowed\n' bash -c '"$0/scripts/aidc" git protect "$1" 2>&1 <<<"no"; echo "exit=$?"' "$AIDC_ROOT" "$HOME/r")
assert_has "missing protections are offered; anything but yes leaves them" "left as it is" "$out"
assert_not_has "..." "gitctl protect " "$(xl)"
: > "$K_LOG"
out=$(K_PROT='repo o/r\ndefault main\nforce-push allowed\ndeletion allowed\nmerge-commit allowed\n' bash -c '"$0/scripts/aidc" git protect "$1" 2>&1 <<<"yes"; echo "exit=$?"' "$AIDC_ROOT" "$HOME/r")
assert_has "the user's yes applies them, through gitctl protect" "gitctl protect /home/alice/r" "$(xl)"
out=$(run git requests)
assert_has "requests lists the waiting ones from the git container" "git-requests list" "$(xl)"
assert_not_has "with control characters a session wrote stripped" $'\033' "$out"
id=0123456789abcdef0123456789abcdef
out=$(run git approve "$id"); assert_has "approve <id>, saying the approval is the user's own (admin merge mode takes no other)" "git-requests approve $id --by-user" "$(xl)"
out=$(run git deny "$id" "not now"); assert_has "deny <id> <why>" "git-requests deny $id not now --by-user" "$(xl)"
out=$(run git approve "../x"); assert_has "an id that is not one is refused" "not a request id" "$out"
out=$(run git login)
assert_has "login runs gitctl login interactively in the git container" "exec -it git-7d9f-abc -c git -- env TERM=xterm-test gitctl login" "$(xl)"
out=$(run git logout); assert_has "logout runs as the request holder (the agent cannot log the container out)" "exec git-7d9f-abc -c gitreq -- gitctl logout" "$(xl)"
out=$(run git log 5); assert_has "log reads gitctl's action log" "exec git-7d9f-abc -c git -- gitctl log 5" "$(xl)"
out=$(K_NO_POD=1 run git push "$HOME/r" feat)
assert_has "with no git container: says to set it up" "run \`aidc git start\`" "$out"

echo "=== aidc user add offers it ==="
out=$(run user add bob)
assert_has "user add ends with the git setup hint" "runs \`aidc git start\`" "$out"

echo "=== the image ==="
inv=$(AIDC_ROOT="$AIDC_ROOT" AIDC_VERSION_TAG=vtest bash -c '. "$AIDC_ROOT/scripts/lib/common.sh"; aidc_image_inventory')
assert_has "gitctl is in the image inventory, so aidc k8s build builds it" \
    "aidc/gitctl:vtest|$AIDC_ROOT/gitctl|$AIDC_ROOT/gitctl/Dockerfile" "$inv"
df="$AIDC_ROOT/gitctl/Dockerfile"
assert_eq "the gh download is checked against a pinned checksum" "1" "$(grep -c 'sha256sum -c' "$df")"
assert_eq "gh is pinned to a version, not latest" "1" "$(grep -cE '^ARG GH_VERSION=[0-9]+\.[0-9]+\.[0-9]+$' "$df")"
assert_has "the git user is uid 2000, own group, in the session group" \
    "useradd -m -u 2000 -g 2000 -G session" "$(cat "$df")"

echo "=== git container is never moved onto an image the cluster lacks ==="
out=$(K_IMG_MISSING=1 AIDC_K8S_IMAGE_CHECK_WAIT=4 run git setup)
assert_has "a missing image is refused, naming it" "the cluster cannot pull localhost:5000/aidc/gitctl:" "$out"
assert_has "...saying to build it" "run aidc k8s build" "$out"
assert_eq "...and the running git container is not touched" "" "$(yq -N ea 'select(.kind == "Deployment" and .metadata.name == "git") | .metadata.name' "$K_APPLIED")"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
