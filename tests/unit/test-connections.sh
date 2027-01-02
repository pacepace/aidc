#!/usr/bin/env bash
# Connections (docs/guide/connections.md): `aidc connection add|list|use|remove`, `--on`, the
# default, and that each of two clusters is asked with its own login and settings. kubectl and
# docker are stubs; kubectl's log shows the kubeconfig each call was made with.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for t in yq jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }; done
T=$(mktemp -d "${TMPDIR:-/tmp}/aidc-connections.XXXXXX")
export TMPDIR="$T"   # what aidc keeps in a temporary folder goes with it
trap 'rm -rf "$T"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/bin" "$T/home/.config/aidc"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -12 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }

# kubectl: K_HOME="<kubeconfig name>=<session>..." is what runs where; K_DOWN a kubeconfig whose
# cluster does not answer, K_REFUSE one it does not take the login of.
cat > "$T/bin/kubectl" <<'STUB_CONN_KUBECTL'
#!/bin/bash
kc="${KUBECONFIG:-none}" prev=""
for a in "$@"; do [ "$prev" != --kubeconfig ] || kc="$a"; prev="$a"; done
kc=${kc##*/}
printf '%s: %s\n' "$kc" "$*" >> "$LOG"
[ "${K_DOWN:-}" != "$kc" ] || { echo "Unable to connect to the server: timeout" >&2; exit 1; }
[ "${K_REFUSE:-}" != "$kc" ] || { echo "error: You must be logged in to the server (Unauthorized)" >&2; exit 1; }
server=https://${kc%.kc}.example:6443
case "$*" in
    *"auth whoami -o"*) echo "system:serviceaccount:${K_ME:-aidc-u-alice}:aidc-user" ;;
    *api-resources*) echo validatingadmissionpolicies.admissionregistration.k8s.io ;;
    *"config current-context"*) echo "${K_ME:-aidc-u-alice}" ;;
    *"config view"*) printf '{"clusters":[{"name":"c","cluster":{"server":"%s","certificate-authority-data":"%s"}}]}' "$server" "$(printf '%s' "$server" | base64 | tr -d '\n')" ;;
    *"create token"*) n=$(date +%s); printf 'h.%s.NEWSECRET\n' "$(printf '{"iat":%s,"exp":%s,"sub":"system:serviceaccount:%s:aidc-user"}' "$n" $((n + 86400 * 30)) "${K_FOR:-aidc-u-alice}" | base64 | tr -d '=\n' | tr '/+' '_-')" ;;
    *"get pvc disk"*jsonpath*storageClassName*) printf '%s' "${K_CLASS:-}" ;;
    *"get pvc disk"*) echo persistentvolumeclaim/disk ;;
    *"aidc/session="*) for s in ${K_HOME:-}; do [ "${s%%=*}" != "$kc" ] || case "$*" in *"aidc/session=${s#*=},"*) echo "statefulset.apps/${s#*=}-dev" ;; esac; done ;;
esac
exit 0
STUB_CONN_KUBECTL
cat > "$T/bin/docker" <<'STUB_CONN_DOCKER'
#!/bin/bash
printf 'docker: %s\n' "$*" >> "$LOG"
case "$*" in info*) exit "${D_INFO:-0}" ;; "ps -a --filter name=^aidc-"*) for s in ${D_HOME:-}; do case "$*" in *"aidc-$s-dev"*) echo id ;; esac; done ;; esac
exit 0
STUB_CONN_DOCKER
chmod +x "$T/bin/"*
export HOME="$T/home" LOG="$T/log"
unset KUBECONFIG XDG_STATE_HOME AIDC_ROOT_OVERRIDE AIDC_CONFIG_FILE 2>/dev/null || true
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$T/bin"
CFG="$HOME/.config/aidc/config.yaml" SHARED="$HOME/.config/aidc/synced" OWN="$HOME/.config/aidc/connections" KEEP="$HOME/.local/state/aidc/connections"
aidc() { : > "$LOG"; out=$(bash "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null); rc=$?; log=$(cat "$LOG"); }
# login <file> <server> <user> [<prefix>] [<days it was made ago>] [<days left>]: the login an admin gives a user of a cluster.
login() {
    local sub="system:serviceaccount:${4:-aidc}-u-$3:aidc-user" n p; n=$(date +%s)
    p=$(printf '{"iat":%s,"exp":%s,"sub":"%s"}' $((n - 86400 * ${5:-0})) $((n + 86400 * ${6:-30})) "$sub" | base64 | tr -d '=\n' | tr '/+' '_-')
    cat > "$1" <<LOGIN_CONN_YAML
apiVersion: v1
kind: Config
current-context: ${4:-aidc}-u-$3
clusters: [{name: k, cluster: {server: "$2", certificate-authority-data: $(printf '%s' "$2" | base64 | tr -d '\n')}}]
contexts: [{name: ${4:-aidc}-u-$3, context: {cluster: k, user: u, namespace: ${4:-aidc}-u-$3}}]
users: [{name: u, user: {token: h.$p.SECRETPART}}]
LOGIN_CONN_YAML
}
login "$T/lab.kc" https://lab.example:6443 alice
login "$T/work.kc" https://work.example:6443 al team
login "$T/block.kc" https://block.example:6443 alice

echo "=== the Python a machine already has will do (3.9) ==="
for f in "$AIDC_ROOT"/scripts/*.py "$AIDC_ROOT"/scripts/lib/*.py; do
    python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read(), feature_version=(3, 9))' "$f" 2>/dev/null && ok "${f##*/}" || no "${f##*/} needs a newer one" ""
done

echo "=== nothing configured: Docker, and nothing to add for it ==="
aidc connection list
has "local is there" "local                local     yes      answers" "$out"
eq "...alone" 2 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
hasnt "...and no cluster is asked" "kc:" "$log"
D_INFO=1 aidc connection list; has "a Docker that does not answer says so" "does not answer: is Docker running?" "$out"
aidc connection use; eq "the default is told" local "$out"
aidc list --on lab; eq "a name there is not is refused" 2 "$rc"; has "...saying what there is" "no connection named 'lab'; yours are: local" "$out"
aidc connection add x local; has "local is not added" "there is nothing to add" "$out"
aidc connection add x wat; has "a type this aidc cannot add" "'wat' is not a type of connection" "$out"
aidc connection frob; eq "no such subcommand" 2 "$rc"

echo "=== add ==="
aidc connection add lab cluster; has "a login is asked for" "--kubeconfig FILE" "$out"
K_CLASS="" aidc connection add lab cluster --kubeconfig "$T/lab.kc"
eq "a cluster that cannot say the storage class: refused" 1 "$rc"; has "...with what to add" "add --storage-class NAME" "$out"
[ ! -e "$SHARED/connection-lab.yaml" ] && [ ! -e "$OWN/lab" ] && ok "...and nothing is added" || no "...and nothing is added" ""
K_CLASS=fast aidc connection add lab cluster --kubeconfig "$T/lab.kc"
eq "added" 0 "$rc"; has "...it says what and where" "lab: the cluster at https://lab.example:6443 as alice" "$out"
has "...and how to use it" "--on lab" "$out"
has "...the class was asked with this login" "lab.kc:" "$log"
s=$(cat "$SHARED/connection-lab.yaml" "$KEEP"/* 2>/dev/null)
has "what is shared: its address" "server: https://lab.example:6443" "$s"; has "...the class found" "storage_class: fast" "$s"; has "...the user" "user: alice" "$s"
hasnt "a login is never in it" SECRETPART "$(cat "$SHARED"/*)"; hasnt "...nor where it is" "lab.kc" "$(cat "$SHARED"/*)"
has "this machine's own says where the login is" "kubeconfig: $T/lab.kc" "$(cat "$OWN/lab/settings.yaml")"
eq "...for its owner alone" "-rw-------" "$(ls -l "$OWN/lab/settings.yaml" | cut -c1-10)"
aidc connection add work cluster --kubeconfig="$T/work.kc" --storage-class slow
s=$(cat "$SHARED/connection-work.yaml")
has "another prefix and user are read from the login" "namespace_prefix: team" "$s"; has "...both" "user: al" "$s"
aidc connection add again cluster --kubeconfig "$T/lab.kc" --storage-class fast
eq "the same cluster twice: refused" 1 "$rc"; has "...naming the one there" "a connection already: lab" "$out"
for bad in Lab -x a_b 'a;b' ../x; do aidc connection add "$bad" cluster --kubeconfig "$T/lab.kc"; [ "$rc" != 0 ] && ok "no connection is named $bad" || no "no connection is named $bad" "$out"; done
cp "$T/lab.kc" "$SHARED/mine.kc"; aidc connection add z cluster --kubeconfig "$SHARED/mine.kc"
has "a login in the shared folder is refused" "a login must never be" "$out"; rm "$SHARED/mine.kc"

echo "=== --on: each cluster with its own login and settings ==="
aidc status demo --on lab; has "lab's login" "lab.kc:" "$log"; has "...its area" "-n aidc-u-alice" "$log"; hasnt "...no other's" "work.kc" "$log"
aidc status demo --on work; has "work's login" "work.kc:" "$log"; has "...its area" "-n team-u-al" "$log"; hasnt "...no other's" "lab.kc" "$log"
aidc status demo --on=local; has "local is Docker" "docker:" "$log"; hasnt "...and no cluster" "kc:" "$log"
printf 'storage_class: mine\n' >> "$OWN/work/settings.yaml"
aidc status demo --on work >/dev/null
eq "this machine's own word wins over the shared one" mine "$(yq .kubernetes.storage_class "$KEEP/work.yaml")"

echo "=== a session is found where it runs ==="
K_HOME="lab.kc=demo" aidc status demo; has "every cluster is asked" "work.kc:" "$log"
has "...and it is shown from its own" "lab.kc: " "$(printf '%s\n' "$log" | tail -n1)"
D_HOME=demo aidc status demo; has "on no cluster: Docker" "docker:" "$(printf '%s\n' "$log" | tail -n1)"
K_HOME="lab.kc=demo work.kc=demo" aidc status demo
eq "on two: refused" 2 "$rc"; has "...saying how to say which" "--on lab --on work" "$out"
K_DOWN=work.kc D_HOME=demo aidc status demo; has "one that does not answer is named" "work did not answer" "$out"

echo "=== each cluster has its own things ==="
aidc user use team --on lab; eq "the kept user is the connection's" 0 "$rc"
aidc status demo --on lab; has "...used there" "-n aidc-u-team" "$log"
aidc status demo --on work; has "...and nowhere else" "-n team-u-al" "$log"
aidc user use --own --on lab
K_ME=boss K_FOR=aidc-u-team aidc user creds team --on lab; has "a login made for another user is kept with it" "$OWN/lab/users/team.kubeconfig" "$out"
[ -f "$OWN/lab/users/team.kubeconfig" ] && [ ! -e "$HOME/.config/aidc/users" ] && ok "...there, and not with the config's cluster" || no "...there, and not with the config's cluster" "$(ls -R "$OWN")"
tok() { (export AIDC_SCRIPTS="$AIDC_ROOT/scripts"; . "$AIDC_SCRIPTS/lib/git-common.sh"; . "$AIDC_SCRIPTS/lib/mcp-token.sh"; . "$AIDC_SCRIPTS/k8s/lib.sh"; . "$AIDC_SCRIPTS/k8s/tunnel.sh"; aidc_connection_env "$1" && aidc_mcp_token_file_of kubernetes && echo && k8s_tunnel_dir ns); }
eq "its MCP server's token and open ports" "$OWN/lab/mcp-token
$KEEP/lab/tunnels/ns" "$(tok lab)"
login "$T/lab.kc" https://lab.example:6443 alice aidc 31 -1
aidc list --on lab; has "an ended login is said by the connection's name" "your login to lab ended on" "$out"; has "...with its file" "$T/lab.kc" "$out"
aidc status demo --on work; eq "...and the other goes on" 0 "$(printf '%s' "$out" | grep -c 'ended on')"
login "$T/lab.kc" https://lab.example:6443 alice aidc 27 3
aidc list --on lab; has "one in its last week renews itself" "renewed your login to lab" "$out"
has "...in its own file" NEWSECRET "$(cat "$T/lab.kc")"; hasnt "...alone" NEWSECRET "$(cat "$T/work.kc")"
login "$T/boss.kc" https://lab.example:6443 boss
aidc connection add lab cluster --kubeconfig "$T/lab.kc" --admin-kubeconfig "$T/boss.kc"; eq "a cluster's admin login is named with it" 0 "$rc"
aidc user creds alice --on lab; has "...used for admin work there" "boss.kc:" "$log"
aidc list --on lab; hasnt "...and for nothing else" "boss.kc" "$log"
hasnt "...and is this machine's own" boss "$(cat "$SHARED"/*)"
printf 'storage_class: ""\n' >> "$OWN/work/settings.yaml"; aidc list --on work
has "a setting that is missing names the file to put it in" "$OWN/work/settings.yaml" "$out"; sed -i.b '$d' "$OWN/work/settings.yaml"; rm "$OWN/work/settings.yaml.b"

echo "=== shared with the user's other machines ==="
printf '// old\n!/git.yaml\n*\n' > "$SHARED/.stignore"
aidc connection list; has "a machine paired before connections lets them through from now on" "it does now" "$out"
eq "...only them, git.yaml and messages.yaml, and no copy sync set aside" "*.sync-conflict-* !/git.yaml !/connection-*.yaml !/messages.yaml *" "$(grep -v '^//' "$SHARED/.stignore" | paste -sd' ' -)"
aidc connection list; hasnt "...said once" "it does now" "$out"
rm "$SHARED/.stignore"

echo "=== the default ==="
printf '# mine\nclaude_mode: safe   # kept\nbackend: kubernetes\n' > "$CFG"
aidc git status; eq "a backend: line: a command that needs the default stops" 2 "$rc"; has "...saying what to run" "Run: aidc connection use cluster" "$out"
aidc connection use; eq "...and is told as no default" 1 "$rc"; has "...with the same words" "Run: aidc connection use cluster" "$out"
aidc connection list; eq "...nor does the list mark one" "0 0" "$rc $(grep -c ' yes ' <<<"$out")"; has "...it says why" "no default: \`backend: kubernetes\`" "$out"
aidc status demo --on lab; has "...one told where goes on" "lab.kc:" "$log"
aidc connection use nope; eq "no such default" 1 "$rc"
aidc connection use lab; eq "the default is set" 0 "$rc"
eq "...in place of the old line, the rest as it was" $'# mine\nclaude_mode: safe   # kept\nconnection: lab' "$(cat "$CFG")"
aidc git status; has "...and used" "lab.kc:" "$log"
aidc connection use local; eq "...changed in place" "connection: local" "$(tail -n1 "$CFG")"
rm "$CFG"; aidc connection use work; has "with no config, one is made" "connection: work" "$(cat "$CFG")"
aidc connection list; has "the list marks it" "work                 cluster   yes" "$out"
K_DOWN=lab.kc K_REFUSE=work.kc aidc connection list
has "one that does not answer says so" "lab                  cluster            does not answer" "$out"
hasnt "a refused login is not 'answers'" "work                 cluster   yes      answers" "$out"

echo "=== a default that is another machine is no type of this one's ==="
type_of() { bash -c '. "$1/scripts/lib/common.sh"; . "$1/scripts/lib/git-common.sh"; aidc_default_connection() { echo there; }; T2="$2"; aidc_connection_type() { echo "$T2"; }; aidc_default_backend' _ "$AIDC_ROOT" "$1" 2>&1; }
eq "this machine" "docker" "$(type_of local)"; eq "a cluster" "kubernetes" "$(type_of cluster)"
for t in ssh tmux; do out=$(type_of "$t"); rc=$?; eq "$t: refused" 1 "$rc"; has "...by name" "there is neither Docker on this machine nor a cluster: say where with --on" "$out"; done

echo "=== --backend says what to type ==="
aidc list --backend docker; eq "refused" 2 "$rc"; has "docker" "type: --on local" "$out"
aidc list --backend=kubernetes; has "kubernetes, with the default cluster's name" "type: --on work" "$out"

echo "=== the kubernetes: block is the connection named cluster ==="
printf 'kubernetes: {kubeconfig: %s, storage_class: b, user: alice}\n' "$T/block.kc" > "$CFG"
aidc status demo --on cluster; has "with nothing added to the config" "block.kc:" "$log"
aidc connection add b2 cluster --kubeconfig "$T/block.kc" --storage-class b; has "it is not added again" "a connection already: cluster, the kubernetes: block" "$out"
aidc connection remove cluster; eq "it is not removed from here" 1 "$rc"; has "...saying where it is" "take the block out" "$out"
aidc connection add cluster cluster; eq "it can be shared" 0 "$rc"
has "...with its address" "server: https://block.example:6443" "$(cat "$SHARED/connection-cluster.yaml")"
hasnt "...and no login" SECRETPART "$(cat "$SHARED/connection-cluster.yaml")"
aidc connection list; eq "...and is listed once" 1 "$(printf '%s\n' "$out" | grep -c '^cluster ')"
aidc connection remove cluster; eq "...and no longer shared" 0 "$rc"; [ ! -e "$SHARED/connection-cluster.yaml" ] && ok "...its file gone" || no "...its file gone" ""

echo "=== what another machine shared is not trusted ==="
rm "$CFG"
put() { printf '%s\n' "$2" > "$SHARED/connection-$1.yaml"; }
put evil $'name: evil\ntype: cluster\nserver: https://e.example\nkubeconfig: /etc/passwd\ncontext: x\nuser: alice\nstorage_class: s'
aidc status demo --on evil
eq "a path to a login there is not read" "$OWN/evil/kubeconfig" "$(yq .kubernetes.kubeconfig "$KEEP/evil.yaml")"
eq "...nor any key that is not shared" null "$(yq .kubernetes.context "$KEEP/evil.yaml")"
put evil $'name: evil\ntype: cluster\nserver: "https://e.example/$(touch x)"'
aidc list --on evil; [ "$rc" != 0 ] && ok "a bad address is refused" || no "a bad address is refused" "$out"; has "...saying so" "not the address of a cluster" "$out"
put evil $'name: other\ntype: cluster\nserver: https://e.example'
aidc list --on evil; has "one with another's name is refused" "is not a connection named evil" "$out"
rm "$SHARED/connection-evil.yaml"; ln -s "$T/lab.kc" "$SHARED/connection-evil.yaml"
aidc list --on evil; has "a link is not followed" "is a link" "$out"; rm "$SHARED/connection-evil.yaml"
put new $'name: new\ntype: hologram\nserver: x'
aidc list --on new; has "a type from a newer aidc says what to do" "aidc update" "$out"
aidc connection list; has "...and the list still shows the others" "lab                  cluster" "$out"
put lab.sync-conflict-20260101-000000-ABCDEFG "$(cat "$SHARED/connection-lab.yaml")"
aidc connection list; hasnt "a copy set aside by sync is no connection" "sync-conflict" "$out"

echo "=== a connection from another machine, with no login here yet ==="
rm -rf "$OWN/work"
aidc connection add work cluster --kubeconfig "$T/work.kc"; eq "its login is given under the same name" 0 "$rc"
has "...and kept here" "work.kc" "$(cat "$OWN/work/settings.yaml")"

echo "=== remove ==="
aidc connection use lab
aidc connection remove lab; eq "removed" 0 "$rc"; has "...its sessions are left" "Its sessions are left alone" "$out"; has "...and the default said" "that is local now" "$out"
[ ! -e "$SHARED/connection-lab.yaml" ] && [ ! -e "$OWN/lab" ] && [ ! -e "$KEEP/lab.yaml" ] && ok "...with all aidc kept for it" || no "...with all aidc kept for it" "$(ls -R "$OWN" "$KEEP")"
[ -f "$T/lab.kc" ] && ok "...not the login file, which is yours" || no "...not the login file, which is yours" ""
mkdir -p "$KEEP/work/storage-keys"; : > "$KEEP/work/storage-keys/k"
aidc connection remove work; eq "one whose storage key is kept here stops first" 1 "$rc"; has "...saying what to run" "aidc storage keys forget --on work" "$out"
aidc connection remove local; has "local stays" "always there" "$out"

echo ""; echo "connections: passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
