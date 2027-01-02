#!/usr/bin/env bash
# Unit tests for what aidc says about the login to the cluster (K8S-15): one that ended, one that
# ends soon, one the cluster refuses, and a cluster that does not answer; and that kubectl's own
# log lines are not shown.
#
# kubectl is a PATH stub; HOME holds the config and the kubeconfig. Needs yq and jq; skips without.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-login-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc/users"
for t in yq jq; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done

check() {
    local desc="$1" want="$2" needle="$3" hay="$4" got=no
    case "$hay" in *"$needle"*) got=yes ;; esac
    if [ "$got" = "$want" ]; then echo "  PASS: $desc"; PASS=$((PASS + 1))
    else echo "  FAIL: $desc ('$needle' there: $got) in:"; printf '%s\n' "$hay" | sed 's/^/      /'; FAIL=$((FAIL + 1)); fi
}
has() { check "$1" yes "$2" "$3"; }
hasnt() { check "$1" no "$2" "$3"; }

# kubectl: K_SAY=refused | down fails every call as the real one does, with its log lines first.
cat > "$SCRATCH/bin/kubectl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$K_LOG"
noise() { for _ in 1 2 3 4 5; do echo "E0101 08:38:31.104659   51206 memcache.go:381] \"Couldn't get current server API group list\" err=\"$1\"" >&2; done; }
case "${K_SAY:-}" in
    refused) noise "the server has asked for the client to provide credentials"
             echo "error: You must be logged in to the server (the server has asked for the client to provide credentials)" >&2; exit 1 ;;
    down) noise "dial tcp: no route to host"; echo "Unable to connect to the server: dial tcp: no route to host" >&2; exit 1 ;;
    noise) noise "only this"; exit 3 ;;
esac
case "$*" in *"apply -f -"*) cat ;;
    *"auth whoami -o"*) echo "${K_ME:-system:serviceaccount:aidc-u-alice:aidc-user}" ;;
    *"get pvc disk"*) echo persistentvolumeclaim/disk ;;
    *"api-resources"*) echo validatingadmissionpolicies.admissionregistration.k8s.io ;;
    *"config get-contexts"*) printf 'boss\naidc-u-alice\n' ;;
    *"config current-context"*) echo "${K_CTX:-aidc-u-alice}" ;;
    *"can-i create namespaces"*) case "$*" in *admin.kubeconfig*) echo "${K_ADMIN_MAY:-yes}" ;; *) echo no ;; esac ;;
    *"--kubeconfig $K_OTHER "*"config view"*) echo '{"clusters":[{"name":"c","cluster":{"server":"https://mine.example","certificate-authority-data":"'"${K_OTHER_CA:-Q0E=}"'"}}]}' ;;
    *"config view"*) echo '{"clusters":[{"name":"c","cluster":{"server":"https://k.example:6443","certificate-authority-data":"Q0E="}}]}' ;;
    *"create token"*) [ -z "${K_NO_TOKEN:-}" ] || { echo "Error from server (Forbidden)" >&2; exit 1; }
        # as the cluster does, in the name of the account asked for
        a="$*" n=$(date +%s); ns=${a##*-n } ns=${ns%% *} sa=${a##*create token } sa=${sa%% *}; d=${a##*--duration }; printf 'h.%s.s\n' "$(printf '{"iat":%s,"exp":%s,"sub":"%s"}' "$n" $((n + ${d%s})) "system:serviceaccount:$ns:$sa" | base64 | tr -d '=\n' | tr '/+' '_-')" ;;
    *"get statefulset"*) [ "${K_SAY:-}" != forbidden ] || { echo "Error from server (Forbidden): no" >&2; exit 1; }
    echo "Warning: old" >&2; echo 'web|1|node|2026-12-09T18:54:52Z' ;; esac
exit 0
STUB
chmod +x "$SCRATCH/bin/kubectl"
unset KUBECONFIG XDG_STATE_HOME
export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_LOG="$SCRATCH/kubectl.log" K_OTHER=none PATH="$SCRATCH/bin:$PATH"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
KC="$HOME/.config/aidc/me.kubeconfig"
# shellcheck disable=SC2088  # the literal "~/" a user writes
printf 'kubernetes:\n  storage_class: d\n  user: alice\n  kubeconfig: %s\n' '~/.config/aidc/me.kubeconfig' > "$HOME/.config/aidc/config.yaml"
NOW=$(date +%s) DAY=86400 SAID="$HOME/.local/state/aidc/login-ends-said"
# login <file> <days it was made ago> <days left> [<whose>]
login() {
    local p
    p=$(printf '{"iat":%s,"exp":%s,"sub":"%s"}' $((NOW - $2 * DAY)) $((NOW + $3 * DAY)) \
        "system:serviceaccount:${4:-aidc-u-alice:aidc-user}" | base64 | tr -d '=\n' | tr '/+' '_-')
    printf 'current-context: c\ncontexts: [{name: c, context: {user: u}}, {name: aidc-u-team, context: {user: u}}]\nusers: [{name: u, user: {token: h.%s.s}}]\n' "$p" > "$1"
}
list() { : > "$K_LOG"; bash "$AIDC_SCRIPTS/k8s/session-list.sh" 2>&1 </dev/null; echo "exit=$?"; }

echo "=== a login that ended ==="
login "$KC" 31 -1
out=$(list)
has "it is said" "your login to the cluster ended on " "$out"
has "...with the file" "($KC)" "$out"
has "...what to run" "Log in again: aidc login cluster" "$out"
hasnt "...and no other way beside it" "aidc user creds" "$out"
has "...and the command fails" "exit=1" "$out"
hasnt "the cluster is not blamed" "did not answer" "$out"
has "...nor asked" "calls=0" "calls=$(wc -l < "$K_LOG" | tr -d ' ')"
cp "$SCRATCH/bin/docker" "$SCRATCH/docker.kept"
printf '#!/bin/bash\ncase "$*" in "ps -a --filter label=aidc.role=dev"*) printf "aidc-docker-one-dev\\tUp\\n" ;; esac\n' > "$SCRATCH/bin/docker"
out=$(bash "$AIDC_ROOT/scripts/aidc" list 2>&1 </dev/null; echo "exit=$?")
has "this machine's own sessions still show" "docker-one" "$out"
has "...with what to run" "Log in again: aidc login cluster" "$out"
has "...and not as if that were all" "did not answer: cluster" "$out"
mv "$SCRATCH/docker.kept" "$SCRATCH/bin/docker"
login "$KC" 31 -1 aidc-u-team:aidc-user-ann
has "a person's own: the same line" "Log in again: aidc login cluster" "$(list)"
login "$KC" 31 -1 other:thing
out=$(list)
has "one aidc did not make: the same line (test-login.sh: what it then says)" "Log in again: aidc login cluster" "$out"

echo "=== another user's login, kept here ==="
login "$KC" 0 30
login "$HOME/.config/aidc/users/team.kubeconfig" 31 -1 aidc-u-team:aidc-user
has "theirs is said, not your own" "users/team.kubeconfig)" "$(AIDC_ACT_AS=team list)"

echo "=== a login that ends soon ==="
login "$KC" 27 3
out=$(list)
has "it is said, with what renews it" "Log in again: aidc login cluster" "$out"
has "...and the command goes on" "exit=0" "$out"
hasnt "...said once a day" "ends on" "$(list)"
rm -f "$SAID"
has "...so once in a command of many parts" "said=1" "said=$(bash "$AIDC_SCRIPTS/k8s/session-status.sh" 2>&1 </dev/null | grep -c 'ends on')"
hasnt "a warning of kubectl's is not taken for a session" "Warning" "$out"
login "$KC" 0 30
hasnt "a new one says nothing" "login" "$(list)"
login "$KC" 0 1
hasnt "...nor a new one made for a day" "login" "$(list)"
printf 'current-context: c\ncontexts: [{name: c, context: {user: u}}]\nusers: [{name: u, user: {token: opaque}}]\n' > "$KC"
has "a token that says no end passes" "exit=0" "$(list)"

echo "=== it renews itself ==="
# own <days ago> <days left>: the same, under the context aidc gives it
own() { login "$KC" "$1" "$2"; sed 's/^current-context: c$/current-context: aidc-u-alice/; s/{name: c,/{name: aidc-u-alice,/' "$KC" > "$KC.t" && mv "$KC.t" "$KC"; rm -f "$SAID"; }
left() { printf '%s' "$(( ( $(yq -r '.users[0].user.token' "$KC" | cut -d. -f2 | tr '_-' '/+' | awk '{ while (length($0) % 4) $0 = $0 "="; print }' | base64 -d | jq .exp) - NOW + 3600 ) / DAY ))"; }
own 27 3; chmod 600 "$KC"
out=$(list)
has "in its last week a new one is made" "renewed your login to the cluster: it now ends on " "$out"
has "...for as long as the old was" "[30]" "[$(left)]"
has "...in the same file, its owner's alone" "[600]" "[$(stat -c %a "$KC" 2>/dev/null || stat -f %Lp "$KC")]"
has "...and the command goes on, its table whole" "web " "$out"
hasnt "...and asks nothing of anyone" "renew it now" "$out"
hasnt "the next command renews nothing" "create token" "$(list; cat "$K_LOG")"
own 27 3; mkdir -p "$SCRATCH/vault"
yq -i '.contexts += [{"name": "work", "context": {"user": "w", "cluster": "w"}}] | .users += [{"name": "w", "user": {"token": "theirs"}}]' "$KC"
mv "$KC" "$SCRATCH/vault/kc"; ln -s "$SCRATCH/vault/kc" "$KC"
out=$(list)
has "one kept behind a link is renewed there, and the link stays" "link [30]" "$([ -L "$KC" ] && echo link) [$(left)]"
has "...with its other contexts as they were" "work theirs" "$(yq -r '.contexts[1].name + " " + .users[1].user.token' "$KC" 2>/dev/null; yq -r '[.contexts[], .users[]] | map(select(.name == "work" or .name == "w")) | .[0].name + " " + .[1].user.token' "$KC")"
rm -f "$KC"
TEAM="$HOME/.config/aidc/users/team.kubeconfig"
own 0 30; login "$TEAM" 27 3 aidc-u-team:aidc-user-ann
yq -i '.["current-context"] = "aidc-u-team"' "$TEAM"; mine=$(cat "$KC")
out=$(K_ME=system:serviceaccount:aidc-u-team:aidc-user-ann K_CTX=aidc-u-team AIDC_ACT_AS=team list)
has "a person's own, working in another area, is renewed" "renewed your login" "$out"
has "...as their own, in its own file" "aidc-u-team:aidc-user-ann" "$(yq -r '.users[0].user.token' "$TEAM" | cut -d. -f2 | awk '{ while (length($0) % 4) $0 = $0 "="; print }' | tr '_-' '/+' | base64 -d)"
has "...and the machine's own is not touched" "$mine" "$(cat "$KC")"
own 27 3
out=$(K_SAY=down list)
has "a cluster that is away: when it ends is said" "Log in again: aidc login cluster" "$out"
has "...once, and the login is left as it was" "1 [3]" "$(printf '%s\n' "$out" | grep -c 'ends on') [$(left)]"
own 27 3
: > "$K_LOG"; "$AIDC_ROOT/scripts/aidc" user creds alice >/dev/null 2>&1 </dev/null
has "renewing by hand makes one token, not two" "made=1" "made=$(grep -c 'create token' "$K_LOG")"
own 27 3
out=$(K_NO_TOKEN=1 list)
has "one that cannot be is said, with the command" "Log in again: aidc login cluster" "$out"
has "...and is left as it was" "[3]" "[$(left)]"
has "...and the command goes on" "exit=0" "$out"
own 5 1
out=$(list)
has "one made for six days is left to end" "ends on" "$out"
has "...as it is" "[1]" "[$(left)]"
own 20 10
hasnt "one with more than a week left is left alone" "renewed" "$(list)"

echo "=== the cluster refuses, or is not there ==="
login "$KC" 0 30
out=$(K_SAY=refused list)
has "a refused login is said" "the cluster refused your login" "$out"
has "...with what to run" "aidc login cluster" "$out"
hasnt "...not as no answer" "did not answer" "$out"
hasnt "kubectl's log lines are not shown" "memcache.go" "$out"
out=$(K_SAY=down list)
has "no answer is said" "the cluster did not answer; its sessions are unknown" "$out"
has "...with kubectl's own reason" "kubectl says: Unable to connect to the server: dial tcp: no route to host" "$out"
hasnt "...once, without its log lines" "memcache.go" "$out"
has "an error that is neither keeps its reason" "kubectl says: Error from server (Forbidden): no" "$(K_SAY=forbidden list)"

echo "=== a command that names a session ==="
# docker: a stub with the one session "here".
printf '#!/bin/bash\ncase "$*" in "ps -a"*aidc-here-dev*) echo abc ;; esac\n' > "$SCRATCH/bin/docker"; chmod +x "$SCRATCH/bin/docker"
aidc() { "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null; echo "exit=$?"; }
where() { (. "$AIDC_SCRIPTS/lib/git-common.sh"; aidc_find_session "$1"; echo "rc=$?") 2>&1; }
for how in ended refused; do
    if [ "$how" = ended ]; then login "$KC" 31 -1; unset K_SAY; else login "$KC" 0 30; export K_SAY=refused; fi
    for verb in attach logs status; do
        out=$(aidc "$verb" web)
        has "$verb, login $how: the fix is said" "Log in again: aidc login cluster" "$out"
        hasnt "...not as no answer" "did not answer" "$out"
        hasnt "...and no session is looked for on Docker" "elsewhere" "$out"
    done
    has "one on this machine is still reached, login $how" "local" "$(where here | tail -n 1 | sed 's/rc=0//')"
done
unset K_SAY
login "$KC" 31 -1
out=$(aidc upgrade --all --yes)
login "$HOME/.config/aidc/users/team.kubeconfig" 0 30 aidc-u-team:aidc-user
out=$(K_SAY=refused aidc attach web --user team)
has "a refused one, working as another user, is said" "Log in again: aidc login cluster --user team" "$out"
hasnt "...not as no answer" "did not answer" "$out"
out=$(aidc upgrade --all --yes)
has "upgrade --all says it too" "Log in again: aidc login cluster" "$out"
has "--configured stays quiet" "[]" "[$(bash "$AIDC_SCRIPTS/k8s/session-where.sh" --configured 2>&1)]"

echo "=== the admin's login, kept apart (K8S-32) ==="
# The machine's own login is alice's; the admin's file is named beside it. Every kubectl call is logged with
# the kubeconfig it used.
CFG="$HOME/.config/aidc/config.yaml" ADM="$HOME/.config/aidc/admin.kubeconfig"
cp "$CFG" "$SCRATCH/config.one"
printf 'current-context: boss\ncontexts: [{name: boss, context: {user: u}}]\nusers: [{name: u, user: {client-key-data: eA==}}]\n' > "$ADM"
# shellcheck disable=SC2088  # the literal "~/" a user writes
printf '  admin_kubeconfig: %s\n' '~/.config/aidc/admin.kubeconfig' >> "$CFG"
# used: how many calls each login made, the audit reminder every cluster command starts with left out.
used() { printf 'own=%s admin=%s' "$(grep -v 'aidc/kept=audit' "$K_LOG" | grep -c -- "--kubeconfig $KC")" "$(grep -c -- "--kubeconfig $ADM" "$K_LOG")"; }
own 0 30
out=$(list)
has "an everyday command uses your own" "admin=0" "$(used)"
hasnt "...only" "own=0" "$(used)"
hasnt "...and speaks of no admin" "admin" "$out"
: > "$K_LOG"; out=$(AIDC_K8S_AS_ADMIN=1 aidc list)
has "...whatever the environment says" "admin=0" "$(used)"
for cmd in "k8s setup" "k8s build" "k8s teardown --yes --dry-run" "images prune --dry-run --on cluster" "user add bob" "user remove bob --yes" \
        "user move bob" "user allow-network bob shop" "user creds bob" "user creds alice --list"; do
    : > "$K_LOG"
    # shellcheck disable=SC2086  # a command line
    out=$(AIDC_K8S_DISCOVERY_RETRY_SLEEP=0 aidc $cmd)
    has "aidc $cmd uses the admin's" "own=0" "$(used)"
    hasnt "...and asks the cluster with it" "admin=0" "$(used)"
    has "...and says so, once" "said=1" "said=$(printf '%s\n' "$out" | grep -c "using the cluster admin's login ($ADM)")"
done
own 31 -1; before=$(cat "$ADM")
out=$(list)
has "your own ended: one command mends it here" "Log in again: aidc login cluster" "$out"
hasnt "...with nothing to copy" "Copy the file" "$out"
: > "$K_LOG"; out=$(K_ME=system:admin K_CTX=boss aidc user creds alice --duration 2592000s)
has "...and it does, in your own file" "exit=0 [30]" "$(printf '%s\n' "$out" | tail -n 1) [$(left)]"
hasnt "...which needs handing to nobody" "hand it to" "$out"
has "...the admin's file as it was" "$before" "$(cat "$ADM")"
has "...and everyday commands go on with it" "exit=0" "$(list)"
mine=$(cat "$KC")
out=$(K_ME=system:admin K_CTX=boss aidc user creds bob --duration 2592000s)
has "another user's goes to a file of theirs" "users/bob.kubeconfig" "$out"
has "...not over yours" "$mine" "$(cat "$KC")"
own 27 3; : > "$K_LOG"
out=$(list)
has "your own renews itself" "renewed your login" "$out"
has "...with your own, never the admin's" "admin=0" "$(used)"
# team's area, whose login kept here is ann's own: renewed as hers, never turned into the shared one.
whose() { yq -r '.users[0].user.token' "$1" | cut -d. -f2 | tr '_-' '/+' | awk '{ while (length($0) % 4) $0 = $0 "="; print }' | base64 -d | jq -r .sub; }
asadm() { K_ME=system:admin K_CTX=boss aidc "$@" --duration 2592000s; }
own 0 30; login "$TEAM" 31 -1 aidc-u-team:aidc-user-ann; yq -i '.["current-context"] = "aidc-u-team"' "$TEAM"
has "a person's own, ended: the same one command" "Log in again: aidc login cluster" "$(AIDC_ACT_AS=team list)"
: > "$K_LOG"; out=$(asadm user creds team)
has "...renews it in its file, as theirs" "create token aidc-user-ann " "$(cat "$K_LOG")"
has "......and says so" "kubeconfig for ann (in team's area)" "$out"
hasnt "...making no account" "apply" "$(cat "$K_LOG")"
has "...in that file" "team.kubeconfig" "$out"
hasnt "...not one beside it" "team.ann.kubeconfig" "$out"
out=$(K_NO_TOKEN=1 asadm user creds team)
has "one that was removed is not made again unasked" "was ann's login removed? aidc user creds team --for ann" "$out"
: > "$K_LOG"; asadm user creds team --for ann >/dev/null
has "...but is when asked for by name" "apply" "$(cat "$K_LOG")"
hers=$(cat "$TEAM"); : > "$K_LOG"
out=$(asadm user creds team --revoke)
has "the shared login made new is not written over hers" "holds another login to team's area (aidc-user-ann)" "$out"
has "...her file as it was" "$hers" "$(cat "$TEAM")"
hasnt "...and nothing revoked" "delete serviceaccount" "$(cat "$K_LOG")"
out=$(asadm user creds team --revoke --out "$SCRATCH/vault/team")
has "...but where --out says" "exit=0" "$out"
has "......and then it is revoked" "delete serviceaccount aidc-user " "$(cat "$K_LOG")"
has "...nor when --out names hers" "holds another login" "$(asadm user creds team --revoke --out "$TEAM")"
# One file with everyone's contexts, hers the current one.
cp "$CFG" "$CFG.two"; cp "$TEAM" "$SCRATCH/hers"; cp "$KC" "$SCRATCH/mine"
yq -i '.contexts += [{"name": "boss", "context": {"user": "b"}}] | .users += [{"name": "b", "user": {"client-key-data": "eA=="}}]' "$TEAM"
mv "$TEAM" "$KC"; cp "$SCRATCH/config.one" "$CFG"; hers2=$(cat "$KC")
for set in "admin_context: boss" "context: boss"; do
    cp "$SCRATCH/config.one" "$CFG"; printf '  %s\n' "$set" >> "$CFG"; : > "$K_LOG"
    for how in "" --revoke; do
        # shellcheck disable=SC2086  # a switch or nothing
        out=$(K_ME=system:admin K_CTX=aidc-u-team aidc user creds team $how --duration 2592000s)
        has "one file for all ($set) $how: hers is not written over" "holds another login to team's area (aidc-user-ann)" "$out"
    done
    has "...the file as it was" "$hers2" "$(cat "$KC")"
    hasnt "...and nothing revoked" "delete serviceaccount" "$(cat "$K_LOG")"
done
mv "$SCRATCH/hers" "$TEAM"; mv "$SCRATCH/mine" "$KC"; cp "$SCRATCH/config.one" "$CFG"
has "nor on a machine with the admin's login alone" "holds another login" "$(asadm user creds team)"
has "...her file as it was" "$hers" "$(cat "$TEAM")"
mv "$CFG.two" "$CFG"
# No kubeconfig named: the login is in kubectl's own file.
mkdir -p "$HOME/.kube"; own 31 -1; mv "$KC" "$HOME/.kube/config"; sed -i.b '/^  kubeconfig:/d' "$CFG"
has "one in kubectl's own file: the one command" "Log in again: aidc login cluster" "$(list)"
out=$(K_OTHER="$HOME/.kube/config" asadm user creds alice)
has "...replaces it there" "valid until" "$(printf '%s\n' "$out" | grep "$HOME/.kube/config")"
has "...and it works" "exit=0" "$(list)"
has "...with the cluster's address as it was" "https://mine.example" "$(cat "$HOME/.kube/config")"
before=$(cat "$HOME/.kube/config")
has "an admin's login for another cluster is refused" "two different clusters" "$(K_OTHER="$HOME/.kube/config" K_OTHER_CA=eA== asadm user creds alice)"
has "...and nothing is written" "$before" "$(cat "$HOME/.kube/config")"
: > "$K_LOG"
has "...nor revoked" "two different clusters" "$(K_OTHER="$HOME/.kube/config" K_OTHER_CA=eA== asadm user creds alice --revoke)"
hasnt "......no account there is touched" "delete serviceaccount" "$(cat "$K_LOG")"
mv "$HOME/.kube" "$SCRATCH/kube"; ln -s "$SCRATCH/kube" "$HOME/.kube"
# (git is away: the scratch folder is in this repo, where a link's far side does not count as ignored)
mkdir -p "$SCRATCH/nogit"; printf '#!/bin/bash\nexit 128\n' > "$SCRATCH/nogit/git"; chmod +x "$SCRATCH/nogit/git"
has "...nor when its folder is behind a link" "two different clusters" "$(PATH="$SCRATCH/nogit:$PATH" K_OTHER="$HOME/.kube/config" K_OTHER_CA=eA== asadm user creds alice)"
rm -f "$HOME/.kube/config"; mv "$CFG.b" "$CFG"; own 0 30
: > "$K_LOG"; out=$(aidc k8s check)
has "aidc k8s check says what the admin's may do" "ok:      the admin's login (kubernetes.admin_kubeconfig) may create namespaces" "$out"
has "...asking it that alone" "admin=1" "$(used)"
hasnt "...and the rest with your own" "own=0" "$(used)"
has "...and when it may not" "note:    the admin's login (kubernetes.admin_kubeconfig) may not create namespaces" "$(K_ADMIN_MAY=no aidc k8s check)"
has "...or gives no answer" "or the cluster did not answer it" "$(K_ADMIN_MAY= ; export K_ADMIN_MAY=" "; aidc k8s check)"
login "$KC" 31 -1
has "one under another context's name: the same line" "Log in again: aidc login cluster" "$(list)"
own 0 30
out=$(. "$AIDC_SCRIPTS/k8s/lib.sh"; . "$AIDC_SCRIPTS/k8s/manifests.sh"; k8s_load_settings; k8s_mcp_config)
has "the MCP server is given the settings" "storage_class: d" "$out"
hasnt "...without where the admin's login is" "admin" "$out"
cp "$SCRATCH/config.one" "$CFG"; printf '  admin_context: boss\n' >> "$CFG"; : > "$K_LOG"
out=$(aidc k8s setup)
has "aidc k8s check names the setting that is set" "the admin's login (kubernetes.admin_context)" "$(aidc k8s check)"
has "a context alone: the same file, that context" "--kubeconfig $KC --context boss" "$(cat "$K_LOG")"
for bad in "admin_kubeconfig: /no/such/file" "admin_context: nobody"; do
    cp "$SCRATCH/config.one" "$CFG"; printf '  %s\n' "$bad" >> "$CFG"
    for cmd in "user creds alice" "user add bob" "k8s build" "k8s setup" "images prune --on cluster"; do
        # shellcheck disable=SC2086  # a command line
        out=$(aidc $cmd)
        has "$bad: aidc $cmd names the setting" "kubernetes.${bad%%:*} names ${bad#*: }, which is not" "$out"
        has "...and stops" "exit=1" "$out"
        hasnt "...blaming nothing else" "Kubernetes 1.30" "$out"
    done
    has "...everyday commands go on" "exit=0" "$(list)"
    has "...and aidc k8s check says it" "names ${bad#*: }, which is not" "$(aidc k8s check)"
done
cp "$SCRATCH/config.one" "$CFG"; : > "$K_LOG"
out=$(aidc k8s setup)
hasnt "with neither set, one login, as before" "admin's login" "$out"
hasnt "...used for both" "own=0" "$(used)"

echo "=== every call ==="
call() { (set +u; . "$AIDC_SCRIPTS/k8s/lib.sh"; k8s_kubectl "$@"; echo "exit=$?") 2>&1; }
out=$(K_SAY=down call get pods)
has "the readable line is kept" "Unable to connect to the server" "$out"
hasnt "...and the log lines are not" "memcache.go" "$out"
out=$(K_SAY=noise call get pods)
has "log lines alone: the last one's words, once" "1" "$(printf '%s\n' "$out" | grep -c 'only this')"
has "...and kubectl's exit code" "exit=3" "$out"
has "what is read from stdin arrives" "web|1" "$(echo 'web|1' | call apply -f -)"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
