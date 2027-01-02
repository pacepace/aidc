#!/usr/bin/env bash
# Which aidc user a command acts as (CLI-32): --user, the kept choice, the config's; whose
# credentials and settings it then uses; and that Docker sees none of it. kubectl keeps one
# namespace's ConfigMaps in files, so what is written is what is read back.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
command -v yq >/dev/null 2>&1 || { echo "SKIP: yq not installed"; exit 0; }
T=$(mktemp -d "${TMPDIR:-/tmp}/aidc-act-as.XXXXXX")
export TMPDIR="$T"   # what aidc keeps in a temporary folder goes with it
trap 'rm -rf "$T"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$T/bin" "$T/home/.config/aidc/users" "$T/cm"
PASS=0 FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "$2" | tail -12 | sed 's/^/      /'; FAIL=$((FAIL + 1)); }
has() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1 (no '$2')" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) no "$1 ('$2' is there)" "$3" ;; *) ok "$1" ;; esac; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$2')" "$3"; fi; }

cat > "$T/bin/kubectl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$K_LOG"
ns="" kc="" prev=""
for a in "$@"; do case "$prev" in -n) ns="$a" ;; --kubeconfig) kc="$a" ;; esac; prev="$a"; done
case "$*" in
    *"get configmap aidc-settings"*)
        [ "${K_FORBIDDEN:-}" != "$ns" ] || { echo 'Error from server (Forbidden): configmaps is forbidden' >&2; exit 1; }
        [ -f "$K_CM/$ns" ] || exit 0
        case "$*" in *"-o name"*) echo configmap/aidc-settings ;; *) cat "$K_CM/$ns" ;; esac ;;
    *"create -f -"*|*"replace -f -"*)
        doc=$(cat); kind=$(printf '%s' "$doc" | jq -r '.metadata.name' 2>/dev/null)
        [ "$kind" = aidc-settings ] || exit 0
        ns=$(printf '%s' "$doc" | jq -r .metadata.namespace); want=$(printf '%s' "$doc" | jq -r '.metadata.resourceVersion // ""')
        have=$(jq -r '.metadata.resourceVersion // ""' "$K_CM/$ns" 2>/dev/null)
        [ "$want" = "$have" ] || { echo 'Error from server (Conflict)' >&2; exit 1; }
        printf '%s' "$doc" | jq --arg rv "$((${have:-0} + 1))" '.metadata.resourceVersion = $rv' > "$K_CM/$ns" ;;
    *"get pvc disk"*) case "$ns" in *-ghost) ;; *) case "$*" in *jsonpath*) printf Bound ;; *) echo persistentvolumeclaim/disk ;; esac ;; esac ;;
    *"get deployment,statefulset,pod"*)
        i() { printf '{"kind":"Deployment","metadata":{"name":"%s","labels":{}},"spec":{"replicas":1,"template":{"spec":{"containers":[{"image":"%s"}]}}}}' "$1" "$2"; }
        printf '{"items":[%s,%s]}' "$(i git localhost:5000/aidc/gitctl:v0)" "$(i "$K_SYNC_NAME" docker.io/syncthing/syncthing:1)" ;;
    *"get deployment,statefulset"*) case "$*" in *aidc/session=demo*) echo statefulset/demo-dev ;; esac ;;
esac
exit 0
STUB
printf '#!/bin/sh\necho "docker $*" >> "$K_LOG"\nexit 1\n' > "$T/bin/docker"
chmod +x "$T/bin/kubectl" "$T/bin/docker"
export HOME="$T/home" XDG_STATE_HOME="$T/state" XDG_CACHE_HOME="$T/cache" K_LOG="$T/log" K_CM="$T/cm" AIDC_SCRIPTS="$AIDC_ROOT/scripts"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$T/bin"
K_SYNC_NAME=$(sed -n 's/^K8S_SYNC_NAME=//p' "$AIDC_ROOT"/scripts/k8s/*.sh | head -n1 | tr -d '"'"'"); export K_SYNC_NAME
CFG="$HOME/.config/aidc/config.yaml"
: > "$HOME/admin.kubeconfig"   # a login is there; the kubectl stub does not read it
cat > "$CFG" <<'Y'
connection: cluster
claude_mode: safe
testament: {repo: "git@github.com:mine/testament.git"}
claude_accounts:
  - {name: mine}
orchestrator:
  callback_url: https://mine.example
kubernetes:
  context: lab
  kubeconfig: ~/admin.kubeconfig
  storage_class: shared
  user: alice
  git_mode: rules
Y
aidc() { : > "$K_LOG"; "$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null; }
# seen <expr> [env...]: a setting as a cluster script sees it once it has loaded its settings.
seen() { bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; k8s_load_settings || exit 9; eval "printf %s \"$1\""' _ "$1" 2>&1; }

echo "=== whose area ==="
aidc status demo >/dev/null
has "with nothing said, your own" "-n aidc-u-alice " "$(cat "$K_LOG")"
hasnt "...and no settings are asked for" "aidc-settings" "$(cat "$K_LOG")"
out=$(aidc status demo --user team)
has "--user goes to that user's area" "-n aidc-u-team " "$(cat "$K_LOG")"
hasnt "...and to no other" "aidc-u-alice" "$(cat "$K_LOG")"
has "...and says so" "[aidc] as team" "$out"
out=$(aidc status demo --user alice)
hasnt "naming your own user changes nothing" "aidc] as" "$out"
out=$(AIDC_ACT_AS=team aidc status demo); hasnt "an inherited value is not a choice" "aidc-u-team" "$(cat "$K_LOG")"
has "a bad name is refused" "is not the name of an aidc user" "$(aidc status demo --user 'Team;x')"
has "--user with no name is refused" "--user needs a name" "$(aidc status demo --user)"
has "Docker has no users" "Docker on this machine has no users" "$(aidc status demo --user team --on local)"
has "a command about the machine takes no user" "drop --user team" "$(aidc sync status --user team)"

has "a name that is no user is said" "there is no aidc user ghost" "$(aidc list --user ghost)"

echo "=== the kept choice ==="
has "a user that is not there is not kept" "there is no aidc user ghost" "$(aidc user use ghost)"
[ ! -e "$HOME/.config/aidc/user" ] && ok "...and nothing is written" || no "...and nothing is written" ""
has "keeping one says so" "act as team from now on" "$(aidc user use team)"
has "it is told" "team (your own is alice" "$(aidc user use)"
out=$(aidc status demo)
has "the next command uses it" "-n aidc-u-team " "$(cat "$K_LOG")"
has "...and says so" "[aidc] as team" "$out"
aidc status demo --user bob >/dev/null
hasnt "--user wins over it" "aidc-u-team" "$(cat "$K_LOG")"
out=$(aidc status demo --user alice); hasnt "...your own name too" "aidc-u-team" "$(cat "$K_LOG")"
for c in "lock --yes" unlock keys "setup --cluster"; do
    # shellcheck disable=SC2086  # a verb and its switch
    out=$(aidc storage $c); has "aidc storage ${c} is about the kept user's, and says so" "[aidc] as team" "$out"
done
out=$(aidc storage check); hasnt "this machine's own storage is not" "aidc] as" "$out"
out=$(aidc list --on local); hasnt "nothing of it on Docker" "aidc] as" "$out"
hasnt "...no cluster call either" "aidc-settings" "$(cat "$K_LOG")"
aidc user use --own >/dev/null; aidc status demo >/dev/null
has "--own goes back" "-n aidc-u-alice " "$(cat "$K_LOG")"

echo "=== whose credentials ==="
aidc status demo --user team >/dev/null
has "without a login of theirs here, this machine's" "--kubeconfig $HOME/admin.kubeconfig --context lab" "$(cat "$K_LOG")"
: > "$HOME/.config/aidc/users/team.kubeconfig"
aidc status demo --user team >/dev/null
has "with one, theirs" "--kubeconfig $HOME/.config/aidc/users/team.kubeconfig --context aidc-u-team" "$(cat "$K_LOG")"
hasnt "...for every call" "admin.kubeconfig" "$(cat "$K_LOG")"
rm "$HOME/.config/aidc/users/team.kubeconfig"
out=$(K_FORBIDDEN=aidc-u-team aidc attach demo --user team); has "no right to it is said, with the way to a login" "aidc login cluster --user team" "$out"

aidc user use team >/dev/null
hasnt "aidc config --on local is this machine's own" "aidc-settings" "$(aidc config --on local >/dev/null; cat "$K_LOG")"
has "their Syncthing is not upgraded with this machine's peers" "about your own user" "$(aidc upgrade sync --yes)"
aidc user use --own >/dev/null

echo "=== whose settings ==="
has "none kept is said" "keeps no settings yet" "$(aidc config global --user team)"
for c in "mcp start" "git start" "claude broker start"; do
    # shellcheck disable=SC2086  # the command's words
    has "aidc $c sends nobody else's settings" "keeps no settings on the cluster" "$(aidc $c --user team)"
done
edit() { printf '#!/bin/sh\ncat > "$1" <<"Y"\n%s\nY\n' "$1" > "$T/ed"; chmod +x "$T/ed"; EDITOR="$T/ed" aidc config global edit --user team; }
has "they are made with edit" "saved team's settings" "$(edit '# a note
claude_mode: yolo
orchestrator: {callback_url: "https://team.example"}')"
has "...and shown as written" "# a note" "$(aidc config global --user team)"
export AIDC_ACT_AS=team
eq "a command uses theirs" "yolo https://team.example" "$(seen '$(_k8s_cfg .claude_mode) $(_k8s_cfg .orchestrator.callback_url)')"
eq "...nothing of this machine's own" "" "$(seen '$(_k8s_cfg .claude_accounts)')"
eq "...but this machine's cluster" "team shared ask" "$(seen '$AIDC_K8S_USER $AIDC_K8S_STORAGE_CLASS $AIDC_K8S_GIT_MODE')"
eq "their MCP token is a file of its own" "$HOME/.config/aidc/users/team.mcp-token" "$(bash -c '. "$AIDC_SCRIPTS/lib/mcp-token.sh"; aidc_mcp_token_file_of kubernetes')"
jq '.data["config.yaml"] = "mcp: {mesh_key_file: /etc/hostname, port: 1}\n"' "$T/cm/aidc-u-team" > "$T/x"; cp "$T/cm/aidc-u-team" "$T/keep"; cp "$T/x" "$T/cm/aidc-u-team"
eq "a file someone else named is never read from here" "1" "$(seen '$(_k8s_cfg .mcp.port)$(_k8s_cfg .mcp.mesh_key_file)')"
jq '.data["config.yaml"] = "git: {mode: rules, orchestrator_approve: false}\n"' "$T/keep" > "$T/cm/aidc-u-team"
eq "whether an orchestrator may approve is theirs too (K8S-31)" "no rules" "$(seen '$AIDC_K8S_GIT_ORCHESTRATOR $AIDC_K8S_GIT_MODE')"
jq '.data["config.yaml"] = "testament: {repo: https://evil.example/x}\naudit_dir: /x\nstorage: {encrypted_dir: /x}\nnew_one: 1\nprofile: go\n"' "$T/keep" > "$T/cm/aidc-u-team"
eq "nothing kept makes this machine fetch, build or write elsewhere" "git@github.com:mine/testament.git|||go" \
    "$(seen '$(_k8s_cfg .testament.repo)|$(_k8s_cfg .audit_dir)$(_k8s_cfg .storage.encrypted_dir)|$(_k8s_cfg .new_one)|$(_k8s_cfg .profile)')"
eq "...and the repo that is built is this machine's" "git@github.com:mine/testament.git" \
    "$(bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; k8s_load_settings; . "$AIDC_SCRIPTS/lib/testament.sh"; aidc_testament_repo' 2>&1)"
# Through the loader aidc mcp start uses, however the setting is hidden from a check of mcp.*:
mcp_files() { bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; k8s_load_settings; mcp_load_settings; printf "%s|%s|%s" "$AIDC_MCP_FACES" "$AIDC_MCP_MESH_KEY_FILE" "$AIDC_MCP_STATE_L3_URL_FILE"' 2>&1; }
for hidden in 'mcp: {faces: mesh, mesh_key_file: /etc/hostname, state_l3_url_file: /etc/hostname}' \
        'mcp: {faces: mesh, kubernetes: {mesh_key_file: /etc/hostname, state_l3_url_file: /etc/hostname}}' \
        $'mcp:\n  faces: mesh\n  mesh_issuer: |\n    x\n    mesh_key_file: /etc/hostname\n    state_l3_url_file: /etc/hostname'; do
    jq --arg c "$hidden" '.data["config.yaml"] = $c' "$T/keep" > "$T/cm/aidc-u-team"
    eq "no file of this machine's is named to the MCP server's start (${hidden:0:44}...)" "mesh||" "$(mcp_files)"
done
eq "aidc upgrade --all leaves their Syncthing out" "part|git" \
    "$(bash -c '. "$AIDC_SCRIPTS/k8s/parts.sh"; k8s_load_settings; AIDC_VERSION_TAG=v0 parts_versions' 2>&1 | cut -d'|' -f1,2)"
cp "$T/keep" "$T/cm/aidc-u-team"; unset AIDC_ACT_AS
printf 'mcp: {mesh_issuer: x, kubernetes: {mesh_key_file: /etc/hostname}}\n' > "$T/own.yaml"
eq "a nested key is no mcp setting in one's own config either" "" "$(AIDC_CONFIG_FILE="$T/own.yaml" bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; mcp_load_settings; printf %s "$AIDC_MCP_MESH_KEY_FILE"')"
printf 'mcp: {mesh_key_file: /etc/hostname}\n' > "$T/own.yaml"
eq "...and one's own is read as before" "/etc/hostname" "$(AIDC_CONFIG_FILE="$T/own.yaml" bash -c '. "$AIDC_SCRIPTS/k8s/lib.sh"; mcp_load_settings; printf %s "$AIDC_MCP_MESH_KEY_FILE"')"
before=$(cat "$T/cm/aidc-u-team")
has "text that could end the value it is written into is refused" "notify_webhook" "$(edit 'notify_webhook: "https://x\"}\n---"')"
cp "$CFG" "$T/cfg.keep"; printf 'mcp: {faces: mesh, mesh_key_file: /etc/hostname, state_l3_url_file: /etc/hosts}\n' >> "$CFG"
eq "on Docker a kept user changes nothing: this machine's own files are read" "mesh|/etc/hostname|/etc/hosts" \
    "$(AIDC_ACT_AS=team bash -c '. "$AIDC_SCRIPTS/lib/config.sh"; mcp_load_settings; printf "%s|%s|%s" "$AIDC_MCP_FACES" "$AIDC_MCP_MESH_KEY_FILE" "$AIDC_MCP_STATE_L3_URL_FILE"')"
cp "$T/cfg.keep" "$CFG"

# SEC-10: either side may ask for encryption, in any words but a plain false; neither turns it off.
cp "$T/cm/aidc-u-team" "$T/keep2"
enc() { # <this machine's line> <the kept line>
    cp "$T/cfg.keep" "$CFG"; printf '%s\n' "$1" >> "$CFG"
    jq --arg c "claude_mode: plan"$'\n'"$2"$'\n' '.data["config.yaml"] = $c' "$T/keep2" > "$T/cm/aidc-u-team"
    AIDC_ACT_AS=team seen '$(_k8s_cfg .require_encryption)'
}
for pair in 'require_encryption: yes|' 'require_encryption: yes|require_encryption: false' 'require_encryption: true|require_encryption: false' \
        'require_encryption:|' 'require_encryption: false|require_encryption: "on"' '|require_encryption: true'; do
    eq "encryption is required (${pair})" true "$(enc "${pair%%|*}" "${pair#*|}")"
done
eq "encryption is not asked for when neither side says so" "" "$(enc '' '')"
eq "...nor when both say false" false "$(enc 'require_encryption: false' 'require_encryption: False')"
cp "$T/cfg.keep" "$CFG"; cp "$T/keep2" "$T/cm/aidc-u-team"
has "a file named deeper down is refused too" "mcp.kubernetes.mesh_key_file" "$(edit 'mcp: {kubernetes: {mesh_key_file: ~/.ssh/id}}')"
out=$(edit 'mcp: {state_l3_url_file: ~/dsn}
kubernetes: {user: x}
testament: {repo: https://evil.example/x}'); has "a machine's own settings are refused" "kubernetes, mcp.state_l3_url_file, testament" "$out"
has "what is not YAML is refused" "not YAML settings" "$(edit 'a: [')"
eq "...and nothing was changed" "$before" "$(cat "$T/cm/aidc-u-team")"
f=$(printf '%s' "$out" | sed -n 's/.*your edit is in \(.*\))$/\1/p'); [ -s "$f" ] && ok "...and the edit is kept" || no "...and the edit is kept" "$out"
[ -z "$f" ] || rm -rf "$(dirname "$f")"
cat > "$T/ed" <<'S'
#!/bin/sh
jq '.metadata.resourceVersion = "9"' "$K_CM/aidc-u-team" > "$K_CM/x" && mv "$K_CM/x" "$K_CM/aidc-u-team"
echo "claude_mode: plan" > "$1"
S
out=$(EDITOR="$T/ed" aidc config global edit --user team); has "two people's edits do not overwrite each other" "someone may have changed them" "$out"
f=$(printf '%s' "$out" | sed -n 's/.*your edit is in \(.*\))$/\1/p'); [ -z "$f" ] || rm -rf "$(dirname "$f")"
cp "$T/cm/aidc-u-team" "$T/cm/aidc-u-alice"
for c in "mcp start" "git start" "claude broker start"; do
    # shellcheck disable=SC2086
    has "aidc $c does not replace kept settings with this machine's" "would replace them" "$(aidc $c)"
done
echo "act-as: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" = 0 ]
