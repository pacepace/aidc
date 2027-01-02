#!/usr/bin/env bash
# Commands about every connection at once (docs/guide/connections.md): list, status, finding a session,
# versions, audit, storage check and upgrade --all, over Docker here, two clusters and another machine.
# One that is slow, away or has no login is named with its reason and never holds up the others. ssh,
# docker and kubectl are stubs (lib/other-machine.sh); both machines run the code that ships.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for t in yq jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
T=$(mktemp -d "${TMPDIR:-/tmp}/aidc-everywhere.XXXXXX"); T=$(cd "$T" && pwd -P)
export TMPDIR="$T"
trap 'rm -rf "$T"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/bin" "$T/home/.config/aidc"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -24 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }

export HOME="$T/home" LOG="$T/log" OTHER="$T/other"
unset KUBECONFIG XDG_STATE_HOME AIDC_CONFIG_FILE AIDC_HERE 2>/dev/null || true
V=$(cat "$AIDC_ROOT/VERSION")
# docker: whose it is by HOME. $HOME/sessions: "<name> <version of its images>" a line.
{ echo '#!/bin/bash'; printf "LOG='%s' V='%s'\n" "$LOG" "$V"; } > "$T/bin/docker"
cat >> "$T/bin/docker" <<'STUB_EVERY_DOCKER'
printf 'docker %s: %s\n' "${HOME##*/}" "$*" >> "$LOG"
[ ! -f "$HOME/docker.down" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
all=$(cat "$HOME/sessions" 2>/dev/null)
case "$*" in
    "logs "*) echo "LOGS of ${HOME##*/}" ;;
    "ps -a --filter name=^aidc-"*) while read -r n _; do case "$*" in *"aidc-$n-dev"*) echo id ;; esac; done <<<"$all" ;;
    "ps -a --filter label=aidc.role=dev"*) while read -r n _; do [ -z "$n" ] || printf 'aidc-%s-dev\tUp 2 hours\n' "$n"; done <<<"$all" ;;
    "ps --filter name=^/?aidc- "*) while read -r n _; do [ -z "$n" ] || echo "aidc-$n-dev"; done <<<"$all" ;;
    "inspect -f {{.Name}}|"*) while read -r n v; do [ -z "$n" ] || echo "/aidc-$n-dev|aidc/dev-base:$v|img-$v"; done <<<"$all" ;;
    "image inspect -f"*) echo "img-$V" ;;
    "inspect aidc-"*-dev*) n=${2#aidc-}; grep "^${n%-dev} " "$HOME/sessions" >/dev/null || exit 1 ;;
    *"-policy test -f"*) exit 1 ;;
esac
exit 0
STUB_EVERY_DOCKER
# kubectl: by the kubeconfig's name. $T/<name>.sessions: a session a line; $T/<name>.says: down or slow.
{ echo '#!/bin/bash'; printf "LOG='%s' T='%s' V='%s'\n" "$LOG" "$T" "$V"; } > "$T/bin/kubectl"
cat >> "$T/bin/kubectl" <<'STUB_EVERY_KUBECTL'
kc="${KUBECONFIG:-none}" prev=""
for a in "$@"; do [ "$prev" != --kubeconfig ] || kc="$a"; prev="$a"; done
kc=${kc##*/}; kc=${kc%.kc}
printf 'kubectl %s: %s\n' "$kc" "$*" >> "$LOG"
case "$(cat "$T/$kc.says" 2>/dev/null)" in down) echo "Unable to connect to the server: timeout" >&2; exit 1 ;; slow) sleep 43 ;; esac
case "$*" in
    *api-resources*) echo validatingadmissionpolicies.admissionregistration.k8s.io ;;
    *"get statefulset -l app=dev"*jsonpath*) while read -r n; do [ -z "$n" ] || echo "$n|1|multi|2026-01-01T00:00:00Z"; done < "$T/$kc.sessions" ;;
    *"get deployment,statefulset,pod -o json"*)
        printf '{"items":['; c=""
        while read -r n; do [ -z "$n" ] || { printf '%s{"kind":"StatefulSet","metadata":{"name":"%s-dev","labels":{"app":"dev","aidc/session":"%s"}},"spec":{"template":{"spec":{"containers":[{"image":"r/aidc/dev-base:%s"}]}}}}' "$c" "$n" "$n" "$V"; c=,; }; done < "$T/$kc.sessions"
        printf ']}' ;;
    *"aidc/session="*) while read -r n; do case "$*" in *"aidc/session=$n,"*) echo "statefulset.apps/$n-dev" ;; esac; done < "$T/$kc.sessions" ;;
    *"get pvc -l aidc/kept=audit"*) printf '{"items":[{"metadata":{"name":"%s-audit-20260101000000","creationTimestamp":"2026-01-01T00:00:00Z","labels":{"aidc/session":"old"},"annotations":{"aidc/size-bytes":"2048"}},"spec":{}}]}' "old$kc" ;;
    *"get pvc"*|*"get pv "*) echo '{"items":[]}' ;;
    *"get storageclass"*|*"get nodes"*) echo '{"items":[],"metadata":{}}' ;;
esac
exit 0
STUB_EVERY_KUBECTL
chmod +x "$T/bin/"*
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
# shellcheck source=lib/other-machine.sh
. "$SCRIPT_DIR/lib/other-machine.sh"
other_machine "$T/bin" "$OTHER"
stub_tools "$T/bin"
[ "$(command -v ssh)" = "$T/bin/ssh" ] || { echo "FAIL: ssh is not the stub; refusing to run"; exit 1; }
A="$AIDC_ROOT/scripts/aidc"
aidc() { : > "$LOG"; local t=$SECONDS; out=$(bash "$A" "$@" 2>&1 </dev/null); rc=$?; took=$((SECONDS - t)); log=$(cat "$LOG"); }
says() { if [ -n "$1" ]; then echo "$1" > "$T/bin/ssh.says"; else rm -f "$T/bin/ssh.says"; fi; }
login() {
    local p n; n=$(date +%s)
    p=$(printf '{"iat":%s,"exp":%s,"sub":"system:serviceaccount:aidc-u-al:aidc-user"}' "$n" $((n + 86400 * ${2:-30})) | base64 | tr -d '=\n' | tr '/+' '_-')
    printf 'apiVersion: v1\nkind: Config\ncurrent-context: aidc-u-al\nclusters: [{name: k, cluster: {server: "https://%s.example:6443"}}]\ncontexts: [{name: aidc-u-al, context: {cluster: k, user: u, namespace: aidc-u-al}}]\nusers: [{name: u, user: {token: h.%s.s}}]\n' "$1" "$p" > "$T/$1.kc"
}
login lab; login work
for c in lab work; do aidc connection add "$c" cluster --kubeconfig "$T/$c.kc" --storage-class s; [ "$rc" = 0 ] || no "set up $c" "$out"; done
aidc connection add mac remote --ssh mac.example; [ "$rc" = 0 ] || no "set up mac" "$out"
printf 'here %s\n' v1 > "$HOME/sessions"; printf 'there v1\n' > "$OTHER/sessions"; echo one > "$T/lab.sessions"; echo two > "$T/work.sessions"
where() { printf '%s\n' "$out" | grep "^$1 " | cut -c85- | head -n 1; }

echo "=== list ==="
aidc list; eq "every place answers" 0 "$rc"; eq "one table" 1 "$(printf '%s\n' "$out" | grep -c '^SESSION ')"
eq "each session with its connection" "this machine|lab|work|mac" "$(where here)|$(where one)|$(where two)|$(where there)"
says away; echo down > "$T/work.says"; aidc list
eq "two are away: exit 1" 1 "$rc"; eq "...the others are shown" "this machine|lab||" "$(where here)|$(where one)|$(where two)|$(where there)"
has "...each that is not is named" "did not answer: mac, work" "$out"; has "...with its reason" "cannot reach mac over ssh (mac.example): ssh: connect to host" "$out"; has "...its own" "work did not answer" "$out"
says ""; echo slow > "$T/work.says"; echo 41 > "$T/bin/ssh.slow"
AIDC_ANSWER_LIMIT=4 aidc list; [ "$took" -lt 9 ] && ok "slow ones are waited for no longer than the limit" || no "slow ones are waited for no longer than the limit" "$took s"
eq "...the others are shown" "this machine|lab" "$(where here)|$(where one)"; has "...and each is named" "mac gave no answer within 4 seconds" "$out"; has "...too" "work gave no answer within 4 seconds" "$out"
eq "...and nothing of it is left running" "" "$(pgrep -f '^sleep 4[13]$' || true)"
rm "$T/work.says" "$T/bin/ssh.slow"
login lab -1; aidc list; has "one with no login here says what to run" "Log in again: aidc login lab" "$out"; eq "...beside the others" work "$(where two)"; login lab
touch "$HOME/docker.down"; aidc list; eq "Docker that is not running is no failure" 0 "$rc"; has "...and is said" "local: Docker does not answer" "$out"; rm "$HOME/docker.down"
aidc list --on lab; eq "--on shows one" "|lab" "$(where here)|$(where one)"; hasnt "...and asks one" "docker home: ps" "$log"

echo "=== finding a session ==="
aidc logs there; has "on the other machine" "LOGS of other" "$out"; aidc logs here; has "here" "LOGS of home" "$out"
echo here > "$T/work.sessions"; aidc logs here; has "a name on two places" "say which with one of --on local --on work" "$out"; echo two > "$T/work.sessions"
echo slow > "$T/work.says"; aidc logs here; [ "$took" -lt 9 ] && ok "found: one that is slow is not waited out" || no "found: one that is slow is not waited out" "$took s"
has "...and is named" "work did not answer" "$out"; has "...and the command runs" "LOGS of home" "$out"; rm "$T/work.says"
aidc logs nowhere; eq "nowhere" 1 "$rc"; has "...is no session" "nowhere" "$out"

echo "=== status and versions ==="
aidc status; has "one count, each place in it" "Total sessions: 4 (1 on this machine, 1 on lab, 1 on mac, 1 on work)" "$out"
v() { printf '%s\n' "$out" | sed '1,/^Versions/d' | awk -v n="$1" '$1 == n { $1 = ""; print; exit }'; }
eq "what is behind, here and there" " this machine v1 behind| mac v1 behind" "$(v here)|$(v there)"; eq "...and what is not" " lab $V" "$(v one)"
says away; aidc status; hasnt "one that is away: no total" "Total sessions" "$out"; has "...the versions of the rest" "1 behind" "$out"; has "...and it is unknown" "unknown (cannot reach mac over ssh" "$out"; says ""
cp -R "$AIDC_ROOT/scripts" "$AIDC_ROOT/VERSION" "$AIDC_ROOT/.devcontainer" "$T/other-aidc" 2>/dev/null || { mkdir -p "$T/other-aidc"; cp -R "$AIDC_ROOT/scripts" "$AIDC_ROOT/VERSION" "$AIDC_ROOT/.devcontainer" "$T/other-aidc/"; }
echo v1.0.0 > "$T/other-aidc/VERSION"; cp "$OTHER/.local/bin/aidc" "$T/kept"; printf '#!/bin/bash\nexec bash "%s/scripts/aidc" "$@"\n' "$T/other-aidc" > "$OTHER/.local/bin/aidc"
aidc status; has "another version of aidc there is said" "not the version here: aidc update --on mac" "$out"
cat > "$T/other-aidc/scripts/cmd-upgrade.sh" <<'STUB_EVERY_UPGRADE'
echo "ROLLED $1 in ${HOME##*/} as $AIDC_CONNECTION"
STUB_EVERY_UPGRADE

echo "=== upgrade --all ==="
: > "$LOG"; out=$(echo n | bash "$A" upgrade --all 2>&1)
has "it lists what is behind everywhere" "here                 this machine  v1" "$out"; has "...and what the other machine's move onto" "there                mac           v1 (onto v1.0.0, the aidc there)" "$out"
hasnt "...and with no does nothing" ROLLED "$out"
echo "here $V" > "$HOME/sessions"; aidc upgrade --all --yes; eq "done" 0 "$rc"; has "the other machine's own aidc moves its session" "ROLLED there in other as mac" "$out"
says away; aidc upgrade --all --yes; eq "one that is away is not success" 1 "$rc"; has "...and is named" "mac: cannot reach mac over ssh" "$out"; says ""
mv "$T/kept" "$OTHER/.local/bin/aidc"

echo "=== audit ==="
mkdir -p "$HOME/aidc-audit/a-20260101T000000Z" "$OTHER/aidc-audit/b-20260101T000000Z"
aidc audit list; eq "every place's trails" "local|lab|work|mac" "$(for n in a-2026 oldlab oldwork b-2026; do printf '%s\n' "$out" | awk -v n="$n" 'index($1, n) == 1 { print $NF; exit }'; done | tr '\n' '|' | sed 's/|$//')"; has "...a total for each" "mac: 1 trail" "$out"
says away; aidc audit trim a b --yes; eq "trim with one away" 1 "$rc"; has "...removes nothing" "nothing removed" "$out"; [ -d "$HOME/aidc-audit/a-20260101T000000Z" ] && ok "...here either" || no "...here either" "$out"; says ""
aidc audit trim a b --yes; eq "trim" 0 "$rc"; eq "...on both machines" "gone gone" "$([ -d "$HOME/aidc-audit/a-20260101T000000Z" ] || echo gone) $([ -d "$OTHER/aidc-audit/b-20260101T000000Z" ] || echo gone)"

echo "=== storage check ==="
aidc storage check; has "this machine" "This machine:" "$out"; has "a cluster" "
lab:" "$out"; has "the other machine, whose own disks it says" "$OTHER/.claude" "$(printf '%s\n' "$out" | sed '1,/^mac:/d')"
says away; aidc storage check; eq "one that is away is not a pass" 1 "$rc"; has "...and is named" "it did not answer: cannot reach mac over ssh" "$out"; says ""

echo "=== the other machine has a newer aidc ==="
# Each answer's rows gain a field at the end (.prawduct/artifacts/boundary-patterns.md). What is shown stays the same.
cp "$OTHER/.local/bin/aidc" "$T/kept"
cat > "$T/newer" <<'STUB_EVERY_NEWER'
case "${3:-}" in
    +sessions) n=6 f='|' ;; +versions) n=5 f='|' ;; +disks) n=3 f='|' ;; +audit) n=9 f='	' ;; +logins) n=10 f='	' ;;
    *) exec bash "$AIDC_REAL" "$@" ;;
esac
echo "newer: $3" >> "$LOG_NEWER"
set -o pipefail
bash "$AIDC_REAL" "$@" | awk -F"$f" -v OFS="$f" -v n="$n" '/^(howto|folder|swap|note)\|/ { print; next } { $(n + 1) = "ADDED"; print }'
STUB_EVERY_NEWER
newer() { printf '#!/bin/bash\nexport AIDC_REAL="%s" LOG_NEWER="%s"\n. "%s"\n' "$A" "$T/newer.log" "$T/newer" > "$OTHER/.local/bin/aidc"; }
mkdir -p "$OTHER/aidc-audit/c-20260101T000000Z"; printf 'there v1\n' > "$OTHER/sessions"
for c in list status "audit list" "audit trim c" "storage check" "login mac --check" "upgrade --all"; do
    # shellcheck disable=SC2086  # words
    aidc $c; was="$rc $out"; : > "$T/newer.log"; newer
    # shellcheck disable=SC2086
    aidc $c; cp "$T/kept" "$OTHER/.local/bin/aidc"
    eq "aidc $c" "$was" "$rc $out"; [ -s "$T/newer.log" ] && ok "...(it was asked)" || no "...(it was asked)" ""
done
printf '#!/bin/bash\n[ "${3:-}" != +logins ] || { echo "sso:new-kind"; exit 0; }\nexec bash "%s" "$@"\n' "$A" > "$OTHER/.local/bin/aidc"
aidc login mac --check; has "a row it cannot read is said, never left out" "this aidc does not understand it: aidc update" "$out"; eq "...and is not 'all is well'" 1 "$rc"
mv "$T/kept" "$OTHER/.local/bin/aidc"

echo "=== this machine with a name of its own ==="
aidc connection remove mac; cp -R "$HOME/.config/aidc/synced" "$T/kept-synced"
id=$(bash "$A" --here | awk '{ print $4 }'); printf 'name: desk\ntype: remote\nmachine: %s\nssh: desk.example\n' "$id" > "$HOME/.config/aidc/synced/connection-desk.yaml"
aidc list; eq "its Docker is asked once, under that name" "desk 1" "$(where here) $(printf '%s\n' "$out" | grep -c '^here ')"; hasnt "...without ssh" "ssh:" "$log"

echo ""; echo "everywhere: passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
