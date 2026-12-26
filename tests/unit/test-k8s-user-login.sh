#!/usr/bin/env bash
# Unit tests for a login per person in one aidc user's area (K8S-29): `aidc user creds <name>
# --for <person>`, --list, --remove, renewing one's own, and what `aidc user add|remove` do about
# them (`aidc k8s check` with one: test-k8s-check.sh).
#
# kubectl is a PATH stub that keeps the ServiceAccounts it is given; HOME holds the config. Needs
# yq and jq; skips without them. What the cluster lets each login do is tried on a real one.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-user-login-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/sa"
for t in yq jq; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done

assert_eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then echo "  PASS: $desc"; PASS=$((PASS + 1))
    else echo "  FAIL: $desc (want '$want', got '$got')"; FAIL=$((FAIL + 1)); fi
}
assert_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: $desc (no '$needle' in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
    esac
}

# kubectl: a ServiceAccount applied is a file in $K_SA, and one deleted is gone.
#   auth whoami        "$K_ME"; with the login kept for team (users/team.kubeconfig), "$K_ME_KEPT"
#   get validatingadmissionpolicy   $K_POLICIES (current: every login matched; old: by name; none)
#   create token       names its ServiceAccount in the payload; fails when that is not there
#   $K_FAIL            a call holding this text fails
cat > "$SCRATCH/bin/kubectl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$K_LOG"
if [ -n "${K_FAIL:-}" ]; then case "$*" in *"$K_FAIL"*) echo "Error from server (Forbidden)" >&2; exit 1 ;; esac; fi
policy() { printf '{"apiVersion":"admissionregistration.k8s.io/v1","kind":"ValidatingAdmissionPolicy","metadata":{"name":"%s","labels":{"l":"v"},"resourceVersion":"7"},"spec":{"validations":[{"expression":"the cluster'"'"'s own page rule"}],"matchConditions":[{"name":"aidc-user","expression":"%s"}]}}' "${2:-p}" "$1"; }
case "$*" in
    *"apply -f -"*)
        in=$(cat); printf '\n---\n%s\n' "$in" >> "$K_APPLIED"
        printf '%s\n' "$in" | yq -N ea 'select(.kind == "ServiceAccount") | .metadata.name' - | while read -r n; do [ -z "$n" ] || : > "$K_SA/$n"; done ;;
    *"api-resources"*) echo validatingadmissionpolicies.admissionregistration.k8s.io ;;
    *"auth whoami"*) case "$*" in *users/team.kubeconfig*) printf '%s' "${K_ME_KEPT:-}" ;; *) printf '%s' "${K_ME:-kubernetes-admin}" ;; esac ;;
    *"get validatingadmissionpolicy"*)
        case "${K_POLICIES:-current}" in
            current) e="request.userInfo.username.startsWith('system:serviceaccount:aidc-u-')" ;;
            old) e="request.userInfo.username.endsWith(':aidc-user')" ;;
            none) exit 0 ;;
        esac
        case "$*" in *"policy aidc-user-ingresses --"*) policy "$e" aidc-user-ingresses; exit 0 ;; esac
        printf '{"kind":"List","items":['; for i in 1 2 3 4; do policy "$e"; printf ','; done; policy "$e"; printf ']}' ;;
    *"create token"*)
        sa=$(printf '%s' "$*" | sed 's/.*create token \([^ ]*\).*/\1/')
        [ -e "$K_SA/$sa" ] || { echo "error: serviceaccounts \"$sa\" not found" >&2; exit 1; }
        printf 'h.%s.s\n' "$(printf '{"exp":1893456000,"sub":"%s"}' "$sa" | base64 | tr -d '=\n' | tr '/+' '_-')" ;;
    *"config view"*) echo '{"clusters":[{"name":"c","cluster":{"server":"https://k.example:6443","certificate-authority-data":"Q0E="}}]}' ;;
    *"config current-context"*) case "$*" in *users/team.kubeconfig*) echo aidc-u-team ;; *) echo "${K_CTX:-admin}" ;; esac ;;
    *"delete serviceaccount "*) rm -f "$K_SA/$(printf '%s' "$*" | sed 's/.*delete serviceaccount \([^ ]*\).*/\1/')" ;;
    *"get serviceaccount -l aidc/person -o json "*)
        printf '{"items":['; s=""
        for f in "$K_SA"/aidc-user-*; do [ -e "$f" ] || continue
            printf '%s{"metadata":{"name":"%s","creationTimestamp":"2026-12-26T10:00:00Z","labels":{"aidc/person":"%s"}}}' "$s" "${f##*/}" "${f##*/aidc-user-}"; s=,; done
        printf ']}' ;;
    *"get serviceaccount -l aidc/person"*|*"get clusterrolebinding -l aidc/user=team,aidc/person"*)
        for f in "$K_SA"/aidc-user-*; do [ ! -e "$f" ] || echo "${f##*/aidc-user-}"; done ;;
    *"get clusterrolebinding aidc-u-team."*) [ -z "${K_LEFT:-}" ] || echo "clusterrolebinding/$K_LEFT" ;;
    *"get serviceaccount "*) n=$(printf '%s' "$*" | sed 's/.*get serviceaccount \([^ ]*\).*/\1/'); [ ! -e "$K_SA/$n" ] || echo "serviceaccount/$n" ;;
    *"get rolebinding -A"*) printf '%s' "${K_NETS:-}" ;;
    *"get runtimeclass"*) echo '{"scheduling":{"nodeSelector":{}}}' ;;
    *"get namespace -l"*) printf '%s' "${K_USERS_LEFT:-}" ;;
    *"get namespace "*encrypted*) ;;
    *"get namespace "*) echo namespace/aidc-u-team ;;
    *"get pvc disk"*phase*) printf Bound ;;
    *"get pv -o json"*) echo '{"items":[]}' ;;
esac
exit 0
STUB
chmod +x "$SCRATCH/bin/kubectl"
export AIDC_K8S_DISCOVERY_RETRY_SLEEP=0
export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_LOG="$SCRATCH/kubectl.log" \
    K_APPLIED="$SCRATCH/applied.yaml" K_SA="$SCRATCH/sa" PATH="$SCRATCH/bin:$PATH"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
CFG="$HOME/.config/aidc/config.yaml" USERS="$HOME/.config/aidc/users"
admin_config() { printf 'kubernetes:\n  storage_class: shared-disk\n' > "$CFG"; }
admin_config
aidc() { : > "$K_APPLIED"; : > "$K_LOG"; "$AIDC_ROOT/scripts/aidc" user "$@" 2>&1 </dev/null; echo "exit=$?"; }
k() { yq -N ea "$1" -o=json -I=0 "$K_APPLIED"; }
whose() { yq -r '.users[0].user.token' "$1" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null | sed 's/.*"sub":"\([^"]*\)".*/\1/'; }
sas() { local f; for f in "$K_SA"/*; do [ ! -e "$f" ] || echo "${f##*/}"; done | paste -sd' ' -; }

echo "=== an admin makes two people's logins ==="
out=$(aidc add team)
assert_has "the area is there" "exit=0" "$out"
shared=$(yq -N ea 'select(.kind == "Role" and .metadata.name == "aidc-user") | .rules' -o=json -I=0 "$K_APPLIED")
out=$(aidc creds team --for ann)
assert_has "ann's is made" "exit=0" "$out"
assert_eq "the token in her file is her own account's" "aidc-user-ann" "$(whose "$USERS/team.ann.kubeconfig")"
assert_eq "...mode 0600, for the shared area" "600 aidc-u-team" \
    "$(stat -c %a "$USERS/team.ann.kubeconfig" 2>/dev/null || stat -f %Lp "$USERS/team.ann.kubeconfig") $(yq -r '.contexts[0].context.namespace' "$USERS/team.ann.kubeconfig")"
# shellcheck disable=SC2088  # the words it says
assert_has "...and she is told where it goes" "~/.config/aidc/users/team.kubeconfig" "$out"
assert_eq "the user's own login is left as it was" "aidc-user" "$(whose "$USERS/team.kubeconfig")"
assert_eq "her rights are the user's, but she renews only her own login" "$shared" \
    "$(k 'select(.kind == "Role" and .metadata.name == "aidc-user-ann") | .rules' | sed 's/"aidc-user-ann"/"aidc-user"/')"
assert_eq "...so nothing lets her make a token of the user's" '["aidc-user-ann"]' \
    "$(k 'select(.kind == "Role") | .rules[] | select(.resources[0] == "serviceaccounts/token") | .resourceNames')"
assert_eq "bound to her account alone, here and cluster-wide" \
    '["aidc-user-ann:Role/aidc-user-ann:aidc-user-ann","aidc-u-team.ann:ClusterRole/aidc-user:aidc-user-ann"]' \
    "$(k '[select(.kind == "RoleBinding" or .kind == "ClusterRoleBinding") | .metadata.name + ":" + .roleRef.kind + "/" + .roleRef.name + ":" + .subjects[0].name]')"
assert_eq "the shared policies are not applied again when they cover her" "0" "$(k 'select(.kind == "ValidatingAdmissionPolicy")' | grep -c . || true)"
out=$(aidc creds team --for bob)
assert_eq "bob's is beside hers" "aidc-mcp aidc-user aidc-user-ann aidc-user-bob" "$(sas)"
out=$(aidc creds team --list)
assert_eq "both are listed by name" "ann bob exit=0" "$(printf '%s\n' "$out" | cut -f1 | paste -sd' ' -)"

echo "=== a cluster whose policies are from before people had logins ==="
for p in old none; do
    out=$(K_POLICIES=$p aidc creds team --for ann)
    assert_eq "${p}: applied first, before her account" "ValidatingAdmissionPolicy ServiceAccount" \
        "$(yq -N ea '.kind' "$K_APPLIED" | grep -xE 'ValidatingAdmissionPolicy|ServiceAccount' | uniq | paste -sd' ' -)"
done
# The page domain is the config's of whoever added the users; this admin's names another, or none.
pages() { k 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "aidc-user-ingresses") | [.spec.validations[0].expression, .spec.matchConditions[0].expression, (.metadata.resourceVersion // "unset")]'; }
every="request.userInfo.username.startsWith('system:serviceaccount:aidc-u-')"
for d in "" other.example.org; do
    admin_config; [ -z "$d" ] || printf '  ingress: {domain: %s}\n' "$d" >> "$CFG"
    out=$(K_POLICIES=old aidc creds team --for ann)
    assert_eq "with ${d:-no} domain here: the pages users may make stay as the cluster has them, for her too" \
        "[\"the cluster's own page rule\",\"${every}\",\"unset\"]" "$(pages)"
done
admin_config
out=$(K_POLICIES=none aidc creds team --for ann)
assert_has "with no such policy yet and no domain here: says that users may make no pages" "users may make no pages" "$out"
rm -f "$K_SA/aidc-user-cat"
out=$(K_FAIL="get validatingadmissionpolicy" aidc creds team --for cat)
assert_has "policies that cannot be read: no login" "cannot read the cluster's admission policies" "$out"
assert_eq "...nothing made" "exit=1 absent" "$(printf '%s\n' "$out" | tail -n1) $([ -e "$K_SA/aidc-user-cat" ] && echo present || echo absent)"

echo "=== she may use the namespaces the user was granted ==="
out=$(K_NETS='shop
' aidc creds team --for ann)
assert_eq "an older grant is widened to everyone in the area" '"Group/system:serviceaccounts:aidc-u-team"' \
    "$(k 'select(.kind == "RoleBinding" and .metadata.namespace == "shop") | .subjects[] | .kind + "/" + .name')"

echo "=== a person renews their own ==="
ANN=system:serviceaccount:aidc-u-team:aidc-user-ann
cp "$USERS/team.ann.kubeconfig" "$SCRATCH/ann.kubeconfig"; cp "$USERS/team.kubeconfig" "$SCRATCH/shared.kubeconfig"
printf 'kubernetes:\n  storage_class: s\n  user: team\n  kubeconfig: %s\n' "$SCRATCH/ann.kubeconfig" > "$CFG"
for f in "" "--for ann"; do
    # shellcheck disable=SC2086
    out=$(K_ME=$ANN K_CTX=aidc-u-team aidc creds team $f)
    assert_has "with her login${f:+ and ${f}}: in place" "): $SCRATCH/ann.kubeconfig" "$out"
    assert_eq "...hers again, and nothing applied, which she may not" "aidc-user-ann 0" "$(whose "$SCRATCH/ann.kubeconfig") $(grep -c 'apply -f' "$K_LOG" || true)"
done
# Her machine is set up for her own aidc user and keeps her login to the team's.
cp "$SCRATCH/ann.kubeconfig" "$USERS/team.kubeconfig"
printf 'kubernetes:\n  storage_class: s\n  user: ann\n  kubeconfig: %s\n' "$SCRATCH/shared.kubeconfig" > "$CFG"
out=$(K_ME=system:serviceaccount:aidc-u-ann:aidc-user K_ME_KEPT=$ANN aidc creds team)
assert_has "from a machine of another aidc user: with the login kept for the team" "): $USERS/team.kubeconfig" "$out"
assert_eq "...hers" "aidc-user-ann" "$(whose "$USERS/team.kubeconfig")"
rm -f "$USERS/team.kubeconfig"
out=$(K_ME=system:serviceaccount:aidc-u-ann:aidc-user aidc creds team)
assert_has "...with none kept: says who makes one" "an admin makes one with aidc user creds team" "$out"
# An admin whose own login is to the same area never has it overwritten by another person's.
printf 'kubernetes:\n  storage_class: s\n  user: team\n  kubeconfig: %s\n' "$SCRATCH/shared.kubeconfig" > "$CFG"
out=$(K_CTX=aidc-u-team aidc creds team --for bob)
assert_eq "another person's login is not written over the one in use" "aidc-user aidc-user-bob" \
    "$(whose "$SCRATCH/shared.kubeconfig") $(whose "$USERS/team.bob.kubeconfig")"
admin_config

echo "=== revoking and removing one ==="
out=$(aidc creds team --for ann --revoke)
assert_eq "--revoke replaces her account only" "delete serviceaccount aidc-user-ann" "$(grep -o 'delete serviceaccount [^ ]*' "$K_LOG")"
assert_eq "...then issues her a new one" "delete apply create" \
    "$(grep -oE 'delete serviceaccount|apply -f -|create token' "$K_LOG" | awk '{print $1}' | paste -sd' ' -)"
out=$(aidc creds team --for ann --remove)
assert_has "--remove: says so" "ann's login to team's area is removed; everyone else's still works" "$out"
assert_has "...and what it does not take back" "aidc mcp token rotate --user team" "$out"
assert_eq "...hers is gone, bob's and the user's are not" "aidc-mcp aidc-user aidc-user-bob" "$(sas)"
assert_eq "...with her rights, the account first" "serviceaccount aidc-user-ann|rolebinding aidc-user-ann|role aidc-user-ann|clusterrolebinding aidc-u-team.ann" \
    "$(grep -oE 'delete [a-z]+ [^ ]+' "$K_LOG" | sed 's/delete //' | paste -sd'|' -)"
assert_eq "...and her file here" absent "$([ -e "$USERS/team.ann.kubeconfig" ] && echo present || echo absent)"
out=$(aidc creds team --for anne --remove)
assert_has "a name nobody has is an error, not a success" "anne has no login of their own" "$out"
assert_has "..." "exit=1" "$out"
out=$(K_FAIL="delete rolebinding" aidc creds team --for bob --remove)
assert_has "stopped half way: says to run it again" "not completely removed" "$out"
out=$(K_LEFT=aidc-u-team.bob aidc creds team --for bob --remove)
assert_has "...which takes away what was left" "delete clusterrolebinding aidc-u-team.bob" "$(cat "$K_LOG")"
assert_has "...and is a success" "exit=0" "$out"
out=$(aidc creds team --list)
assert_has "nobody left: says so" "nobody has a login of their own" "$out"

echo "=== arguments that do not go together ==="
for a in "--remove" "--for ann --list" "--list --token" "--for ann --remove --revoke" "--for Ann" "--for a.b" "--for"; do
    # shellcheck disable=SC2086
    out=$(aidc creds team $a)
    assert_eq "'${a}' is refused before the cluster is asked" "exit=1 0" "$(printf '%s\n' "$out" | tail -n1) $(grep -c . "$K_LOG" || true)"
done

echo "=== the area's own commands ==="
out=$(aidc creds team --for ann)
out=$(aidc add team)
assert_eq "aidc user add again brings her rights up to date too" "aidc-user aidc-user-ann" \
    "$(k 'select(.kind == "Role" and .metadata.name != "aidc-mcp") | .metadata.name' | tr -d '"' | paste -sd' ' -)"
out=$(K_USERS_LEFT=namespace/aidc-u-x aidc remove team)
assert_has "aidc user remove says whose logins go" "the logins of ann" "$out"
out=$(K_USERS_LEFT=namespace/aidc-u-x aidc remove team --yes)
assert_has "...and removes what is outside the namespace" "delete clusterrolebinding aidc-u-team.ann" "$(cat "$K_LOG")"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
