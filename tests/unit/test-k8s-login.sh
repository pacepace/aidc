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
    *"config current-context"*) echo "${K_CTX:-aidc-u-alice}" ;;
    *"config view"*) echo '{"clusters":[{"name":"c","cluster":{"server":"https://k.example:6443","certificate-authority-data":"Q0E="}}]}' ;;
    *"create token"*) [ -z "${K_NO_TOKEN:-}" ] || { echo "Error from server (Forbidden)" >&2; exit 1; }
        a="$*" n=$(date +%s); d=${a##*--duration }; printf 'h.%s.s\n' "$(printf '{"iat":%s,"exp":%s,"sub":"%s"}' "$n" $((n + ${d%s})) "${K_ME:-system:serviceaccount:aidc-u-alice:aidc-user}" | base64 | tr -d '=\n' | tr '/+' '_-')" ;;
    *"get statefulset"*) [ "${K_SAY:-}" != forbidden ] || { echo "Error from server (Forbidden): no" >&2; exit 1; }
    echo "Warning: old" >&2; echo 'web|1|node|2026-12-09T18:54:52Z' ;; esac
exit 0
STUB
chmod +x "$SCRATCH/bin/kubectl"
unset KUBECONFIG XDG_STATE_HOME
export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_LOG="$SCRATCH/kubectl.log" PATH="$SCRATCH/bin:$PATH"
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
has "...what to run" "run: aidc user creds alice" "$out"
has "...and where its file goes" "Copy the file it names over $KC" "$out"
has "...and the command fails" "exit=1" "$out"
hasnt "the cluster is not blamed" "did not answer" "$out"
has "...nor asked" "calls=0" "calls=$(wc -l < "$K_LOG" | tr -d ' ')"
has "this machine's own sessions still show" "docker-one" "$(AIDC_LIST_DOCKER_ROWS="docker-one" list)"
login "$KC" 31 -1 aidc-u-team:aidc-user-ann
has "a person's own is made again for them" "aidc user creds team --for ann" "$(list)"
login "$KC" 31 -1 other:thing
out=$(list)
has "one aidc did not make is replaced by whoever did" "from whoever gave you this one" "$out"
hasnt "...with no aidc command" "aidc user creds" "$out"

echo "=== another user's login, kept here ==="
login "$KC" 0 30
login "$HOME/.config/aidc/users/team.kubeconfig" 31 -1 aidc-u-team:aidc-user
has "theirs is said, not your own" "users/team.kubeconfig)" "$(AIDC_ACT_AS=team list)"

echo "=== a login that ends soon ==="
login "$KC" 27 3
out=$(list)
has "it is said, with what renews it" "renew it now, here: aidc user creds alice" "$out"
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
has "a cluster that is away: when it ends is said" "renew it now, here: aidc user creds alice" "$out"
has "...once, and the login is left as it was" "1 [3]" "$(printf '%s\n' "$out" | grep -c 'ends on') [$(left)]"
own 27 3
: > "$K_LOG"; "$AIDC_ROOT/scripts/aidc" user creds alice >/dev/null 2>&1 </dev/null
has "renewing by hand makes one token, not two" "made=1" "made=$(grep -c 'create token' "$K_LOG")"
own 27 3
out=$(K_NO_TOKEN=1 list)
has "one that cannot be is said, with the command" "renew it now, here: aidc user creds alice" "$out"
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
has "...with what to run" "aidc user creds alice" "$out"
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
where() { (. "$AIDC_SCRIPTS/lib/git-common.sh"; aidc_session_backend "$1"; echo "rc=$?") 2>&1; }
for how in ended refused; do
    if [ "$how" = ended ]; then login "$KC" 31 -1; unset K_SAY; else login "$KC" 0 30; export K_SAY=refused; fi
    for verb in attach logs status; do
        out=$(aidc "$verb" web)
        has "$verb, login $how: the fix is said" "run: aidc user creds alice" "$out"
        hasnt "...not as no answer" "did not answer" "$out"
        hasnt "...and no session is looked for on Docker" "trying Docker" "$out"
    done
    has "one on this machine is still reached, login $how" "docker" "$(where here | tail -n 1 | sed 's/rc=0//')"
done
unset K_SAY
login "$KC" 31 -1
out=$(aidc upgrade --all --yes)
login "$HOME/.config/aidc/users/team.kubeconfig" 0 30 aidc-u-team:aidc-user
out=$(K_SAY=refused aidc attach web --user team)
has "a refused one, working as another user, is said" "run: aidc user creds team" "$out"
hasnt "...not as no answer" "did not answer" "$out"
out=$(aidc upgrade --all --yes)
has "upgrade --all says it too" "run: aidc user creds alice" "$out"
has "--configured stays quiet" "[]" "[$(bash "$AIDC_SCRIPTS/k8s/session-where.sh" --configured 2>&1)]"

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
