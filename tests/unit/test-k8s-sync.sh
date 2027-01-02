#!/usr/bin/env bash
# Unit tests for the user's Syncthing pod in the cluster (K8S-18, Q-K11: LAN/VPN only): `aidc sync
# start|stop|status|push-settings` (scripts/k8s/sync.sh) and its manifests (manifests.sh,
# k8s_render_sync, k8s_render_sync_config, k8s_sync_config_xml). This machine's side is
# tests/unit/test-claude-sync.sh.
#
# kubectl is a PATH stub; HOME holds the config. Needs yq and jq; skips without them.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-sync-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/home/.claude"

for t in yq jq; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done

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
        *"$needle"*) echo "  FAIL: $desc ('$needle' in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

ID1=ABCDEFG-HIJKLMN-OPQRSTU-VWXYZ23-4567ABC-DEFGHIJ-KLMNOPQ-RSTUVWX
cat > "$SCRATCH/bin/kubectl" <<'STUB_K8S_SYNC_t2'
#!/bin/sh
printf '%s\n' "$*" >> "$K_LOG"
case "$*" in
    *"get runtimeclass"*) echo '{"scheduling":{"nodeSelector":{"kubernetes.io/hostname":"n1"}}}' ;;
    *"get deployment syncthing"*) [ "${K_RUNNING:-}" = 1 ] && printf 'syncthing|1'; [ "${K_STARTING:-}" = 1 ] && printf 'syncthing|0' ;;
    *"get statefulset -l app=dev"*) [ -z "${K_SESSIONS:-}" ] || printf "$K_SESSIONS" ;;
    *"-dev-0 -c dev -- su vscode"*)
        # a session's own settings.json: K_SESSDIR/<session> holds "<sha>|<marker>" to answer a
        # read; a write is kept as K_SESSDIR/<session>.written
        for a in "$@"; do case "$a" in *-dev-0) sess="${a%-dev-0}" ;; esac; done
        [ "$sess" != "${K_FAIL_SESSION:-}" ] || exit 1
        case "$*" in
            *"exec -i"*) [ "$sess" != "${K_FAIL_WRITE:-}" ] || exit 1; cat > "$K_SESSDIR/${sess}.written" ;;
            *) cat "$K_SESSDIR/${sess}" ;;
        esac ;;
    *"get pvc disk"*storageClassName*) printf '%s' "${K_DISK_CLASS:-}" ;;
    *"get configmap storage-state"*) printf '%s %s' "${K_STORAGE_KEY:-}" "$(date +%s)" ;;
    *"get pvc syncthing"*requests.storage*) printf '%s' "${K_CLAIM:-shared-disk|Bound|10Gi}" ;;
    *"get storageclass"*allowVolumeExpansion*) printf '%s' "${K_EXPAND:-true}" ;;
    *"-- df -P"*) printf 'F 1K U A Use M\nx 1 1 1 %s%% /v\n' "${K_DF:-12}" ;;
    *"get pvc syncthing"*) [ "${K_NO_CLAIM:-}" = 1 ] || echo "persistentvolumeclaim/syncthing" ;;
    *"apply -f -"*) { echo '---'; cat; } >> "$K_APPLIED" ;;
    *"device-id"*) echo "ZZZZZZZ-YYYYYYY-XXXXXXX-WWWWWWW-VVVVVVV-UUUUUUU-TTTTTTT-SSSSSSS" ;;
    *"test -e"*) printf '%s' "${K_MISSING:-}" ;;
    *"exec deployment/syncthing -c syncthing -- sh -c"*"settings.template.from"*)
        # the cluster's template: "<sha>|<the machine that pushed it>"
        [ -z "${K_FAIL_TEMPLATE:-}" ] || exit 1
        [ "${K_TEMPLATE:-}" = empty ] || printf '%s\n' "${K_TEMPLATE:-none|none}" ;;
    *"exec deployment/syncthing -c syncthing -- sh -c"*)
        if [ "${K_CONNECTED:-}" = 1 ]; then
            # indented over several lines, as Syncthing itself answers
            printf '{\n  "connections": {\n    "%s": {\n      "connected": true\n    }\n  }\n}\n' "$K_ID"
        else
            printf '{"connections":{"%s":{"connected":false,"address":""}}}\n' "$K_ID"
        fi
        printf '{"state":"idle","errors":0,"pullErrors":0,"needFiles":0}\n{"state":"idle","errors":2,"pullErrors":0}\n' ;;
    *"exec -i deployment/syncthing"*) cat > "$K_PUSHED.$(printf '%s' "$*" | md5sum | cut -c1-6)" ;;
esac
exit 0
STUB_K8S_SYNC_t2
chmod +x "$SCRATCH/bin/kubectl"
cat > "$SCRATCH/bin/getent" <<'GETENT_K8S_SYNC_t2'
#!/bin/sh
case "$2" in
    mac.lan) echo "192.168.1.20    STREAM mac.lan" ;;
    public.example) echo "203.0.113.9   STREAM public.example" ;;
esac
GETENT_K8S_SYNC_t2
chmod +x "$SCRATCH/bin/getent"
printf '#!/bin/sh\nprintf "%%s\\n" "${K_HOST:-here}"\n' > "$SCRATCH/bin/hostname"
chmod +x "$SCRATCH/bin/hostname"

export HOME="$SCRATCH/home" K_LOG="$SCRATCH/kubectl.log" K_APPLIED="$SCRATCH/applied.yaml" \
    K_PUSHED="$SCRATCH/pushed" PATH="$SCRATCH/bin:$PATH"
# docker and kubectl first on PATH are stubs, or the test refuses to run (tests/unit/lib/stub-tools.sh).
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
CFG="$HOME/.config/aidc/config.yaml"
write_config() {
    cat > "$CFG" <<CFG_K8S_SYNC_t2
connection: cluster
kubernetes:
  context: lab
  user: alice
  storage_class: shared-disk
  session_storage_class: scratch
sync:
  peers:
$1
CFG_K8S_SYNC_t2
}
write_config "    - {name: mac, device_id: ${ID1}, address: mac.lan}
    - {name: wsl, device_id: ${ID1}, address: 100.64.0.7, port: 22001}"
run() { : > "$K_APPLIED"; : > "$K_LOG"; ("$AIDC_ROOT/scripts/aidc" sync "$@" 2>&1 </dev/null); echo "exit=$?"; }
q() { yq -N ea "$1" -o=json -I=0 "$K_APPLIED"; }
dep() { q "[select(.kind == \"Deployment\")] | .[-1] | $1"; }

echo "=== aidc sync start ==="
out=$(K_NO_CLAIM=1 run start)
assert_has "exit 0" "exit=0" "$out"
assert_eq "it applies its identity's claim, its settings, its policy and its Deployment" \
    "PersistentVolumeClaim/syncthing ConfigMap/syncthing-config NetworkPolicy/syncthing Deployment/syncthing" \
    "$(yq -N e 'select(.kind != null) | [.kind, .metadata.name] | join("/")' "$K_APPLIED" | paste -sd' ' -)"
assert_eq "its identity is on the user's retained class" '"shared-disk"' \
    "$(q 'select(.kind == "PersistentVolumeClaim") | .spec.storageClassName')"
out=$(K_DISK_CLASS=aidc-u-alice K_STORAGE_KEY=open run start)
assert_eq "for encrypted storage its temporary files are in memory, on every start" '["Memory"]' "$(dep '[.spec.template.spec.volumes[] | select(.name == "tmp") | .emptyDir.medium]')"
out=$(K_DISK_CLASS=aidc-u-alice K_STORAGE_KEY=locked run start)
assert_has "locked, it says so" "aidc storage unlock" "$out"
assert_eq "...and starts nothing" "" "$(grep 'kind: Deployment' "$K_APPLIED")"
out=$(K_NO_CLAIM=1 run start)
pol() { q "[select(.kind == \"NetworkPolicy\")] | .[-1] | $1"; }
assert_eq "nothing may connect to it" "[]" "$(pol '.spec.ingress')"
assert_eq "it may reach only the user's machines, each on its own port (a name resolved here)" \
    '[["192.168.1.20/32",22000],["100.64.0.7/32",22001]]' \
    "$(pol '[.spec.egress[] | [.to[0].ipBlock.cidr, .ports[0].port]]')"
xml=$(q 'select(.kind == "ConfigMap") | .data."config.xml"' | jq -r .)
for o in globalAnnounceEnabled localAnnounceEnabled relaysEnabled natEnabled crashReportingEnabled; do
    assert_has "$o off (LAN/VPN only, Q-K11)" "<${o}>false</${o}>" "$xml"
done
assert_has "usage reporting refused" "<urAccepted>-1</urAccepted>" "$xml"
assert_has "its GUI only on its own loopback" "<address>127.0.0.1:8384</address>" "$xml"
assert_has "each machine dialled at its address" "<address>tcp://192.168.1.20:22000</address>" "$xml"
assert_has "conversations and memory both ways: the disk's .claude/projects" 'folder id="aidc-claude-projects" label="Claude conversations (aidc)" path="/var/syncthing/projects" type="sendreceive"' "$xml"
assert_has "the Claude files a Claude loads, from the machines only: Receive Only here" 'folder id="aidc-claude-shared" label="Claude files from your machines (aidc)" path="/var/syncthing/shared" type="receiveonly"' "$xml"
assert_eq "...each shared with the machines" "2" "$(printf '%s\n' "$xml" | grep -c "<device id=\"${ID1}\"></device>" | awk '{print ($1 >= 2) ? 2 : $1}')"
assert_eq "each folder's ignore list is its sync set" "yes" \
    "$( . "$AIDC_ROOT/scripts/lib/claude-sync.sh"; [ "$(q 'select(.kind == "ConfigMap") | .data."projects.stignore"' | jq -r .)" = "$(aidc_sync_stignore_projects)" ] \
        && [ "$(q 'select(.kind == "ConfigMap") | .data."shared.stignore"' | jq -r .)" = "$(aidc_sync_stignore_shared)" ] && echo yes)"
pod() { dep ".spec.template.spec | $1"; }
assert_eq "no API token, no service links, no DNS" '[false,false,"None"]' \
    "$(pod '[.automountServiceAccountToken, .enableServiceLinks, .dnsPolicy]')"
assert_eq "it runs as the session user (the history's owner), read-only, with nothing" \
    '{"runAsUser":1000,"runAsGroup":1000,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' \
    "$(pod '.containers[0].securityContext')"
assert_eq "it mounts its identity and the two synced folders of the disk only" \
    '[{"name":"config","mountPath":"/var/syncthing/config"},{"name":"disk","mountPath":"/var/syncthing/projects","subPath":".claude/projects"},{"name":"disk","mountPath":"/var/syncthing/shared","subPath":".claude-shared"},{"name":"tmp","mountPath":"/tmp"}]' \
    "$(pod '.containers[0].volumeMounts')"
assert_eq "the disk's .claude is made first, as the session user, before any mount of it" \
    '["claude-dir",{"runAsUser":1000,"runAsGroup":1000}]' "$(pod '[.initContainers[0].name, .initContainers[0].securityContext]')"
assert_has "the pinned Syncthing image" '"docker.io/syncthing/syncthing:' "$(pod '.containers[0].image | tojson')"
assert_has "a changed setting takes effect: the pod is restarted" "rollout restart deployment/syncthing" "$(cat "$K_LOG")"

assert_eq "its volume is 10Gi: its index of a busy month's conversations filled 1Gi" '"10Gi"' \
    "$(q 'select(.kind == "PersistentVolumeClaim") | .spec.resources.requests.storage')"
grown() { grep 'patch pvc syncthing' "$K_LOG" | sed 's/.*"storage":"\([^"]*\)".*/\1/'; }
out=$(K_CLAIM='shared-disk|Bound|1Gi' run start)
assert_eq "a smaller one made by an older aidc grows to it" "10Gi" "$(grown)"
assert_has "...and says so" "Syncthing claim grows from 1Gi to 10Gi" "$out"
out=$(run start); assert_eq "one of that size is left alone" "" "$(grown)"
out=$(K_CLAIM='shared-disk|Bound|20Gi' run start); assert_eq "...and a larger one: never shrunk" "" "$(grown)"
cp "$HOME/.config/aidc/config.yaml" "$SCRATCH/cfg"; yq -i '.kubernetes.sync_size = "20.5Gi"' "$HOME/.config/aidc/config.yaml"
out=$(run start); assert_eq "a size with a fraction is read" "20.5Gi" "$(grown)"
yq -i '.kubernetes.sync_size = "lots"' "$HOME/.config/aidc/config.yaml"
out=$(run start); assert_has "...and one that cannot be is said" "cannot compare it with the size asked for (lots)" "$out"
mv "$SCRATCH/cfg" "$HOME/.config/aidc/config.yaml"
out=$(K_CLAIM='shared-disk|Pending|1Gi' run start); assert_eq "one not bound yet is not asked to grow (the cluster refuses that)" "" "$(grown)"
out=$(K_CLAIM='shared-disk|Bound|1Gi' K_EXPAND=false run start)
assert_eq "a class that cannot grow it is not asked to" "" "$(grown)"
assert_has "...it says so" "stays 1Gi: its storage class (shared-disk)" "$out"
assert_has "...and starts all the same" "exit=0" "$out"

echo "=== peers it refuses ==="
write_config "    - {name: far, device_id: ${ID1}, address: public.example}"
out=$(run start)
assert_has "a machine at a public address (no relays, no internet: Q-K11)" "is a public address" "$out"
assert_eq "...nothing applied" "" "$(cat "$K_APPLIED")"
write_config "    - {name: mac, device_id: nope, address: 192.168.1.20}"
out=$(run start)
assert_has "a device ID that is not one" "is not a Syncthing device ID" "$out"
write_config "    - {name: mac, device_id: ${ID1}}"
out=$(run start)
assert_has "a machine with no address" "no address" "$out"
# A machine the cluster reaches on another network than the user's machines reach each other
# on: dialing its machine-side address from the pod would never connect.
write_config "    - {name: mac, device_id: ${ID1}, address: 192.168.1.20, cluster_address: 10.8.0.20}"
out=$(K_NO_CLAIM=1 run start)
assert_eq "a peer with a cluster_address: the pod may reach that one, not its machine-side address" \
    '[["10.8.0.20/32",22000]]' "$(pol '[.spec.egress[] | [.to[0].ipBlock.cidr, .ports[0].port]]')"
assert_has "...and dials it" "<address>tcp://10.8.0.20:22000</address>" "$(q 'select(.kind == "ConfigMap") | .data."config.xml"' | jq -r .)"
out=$(K_RUNNING=1 K_ID="$ID1" run status)
assert_has "...and status names the address the pod dials" "peer:       mac 10.8.0.20 ${ID1}" "$out"
assert_eq "...while another machine is given the machine-side one (what aidc sync pair dials)" \
    "mac ${ID1} 192.168.1.20 22000" "$(env HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" AIDC_ROOT="$AIDC_ROOT" bash "$AIDC_ROOT/scripts/k8s/sync.sh" peers 2>&1)"
write_config "    - {name: mac, device_id: ${ID1}, cluster_address: 10.8.0.20}"
out=$(run start)
assert_has "a cluster_address alone is not enough: the other machines need an address" "no address" "$out"
write_config "    - {name: mac, device_id: ${ID1}, address: 192.168.1.20}"

echo "=== status, stop, push-settings ==="
out=$(K_RUNNING=1 K_ID="$ID1" run status)
assert_has "status gives the pod's device ID, to pair the machines with" "device ID:  ZZZZZZZ-YYYYYYY" "$out"
assert_has "...each peer as Syncthing sees it: a pairing that never connects says so" "peer:       mac 192.168.1.20 ${ID1}: NOT CONNECTED" "$out"
assert_has "...each folder's state and errors" "aidc-claude-shared: idle, 2 ERRORS (aidc sync logs)" "$out"
out=$(K_RUNNING=1 K_CONNECTED=1 K_ID="$ID1" run status)
assert_has "...and a connected one" "${ID1}: connected" "$out"
assert_has "...a folder in step" "aidc-claude-projects: idle" "$out"
assert_has "...and how full its volume is" "its volume: 12% used" "$out"
out=$(K_RUNNING=1 K_DF=93 K_ID="$ID1" run status)
assert_has "...with a warning before it is full, and what to do" "93% used (WARNING: sync stops when it is full; raise kubernetes.sync_size, then aidc sync start)" "$out"
out=$(K_STARTING=1 run status)
assert_has "status while it does not come up: its volume may be full, and what to do" "its volume may be full: raise kubernetes.sync_size, then aidc sync start (now 10Gi)" "$out"
out=$(K_RUNNING=1 run stop)
assert_has "stop removes its Deployment and policy (identity and history kept)" \
    "delete deployment,networkpolicy -l app=syncthing" "$(cat "$K_LOG")"
rm -f "$HOME/.claude/settings.json"
: > "$K_LOG"
out=$(K_RUNNING=1 run push-settings)
assert_has "push-settings with no settings.json here says nothing was pushed" "nothing pushed" "$out"
assert_not_has "...and copies nothing" "settings.template.json" "$(cat "$K_LOG")"
printf '{"statusLine":{"type":"command","command":"~/.claude/statusline.sh"},"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"/opt/aidc/.devcontainer/claude-lease.sh hook"}]}],"SessionEnd":[{"hooks":[{"type":"command","command":"mine"}]}]}}' > "$HOME/.claude/settings.json"
printf '#!/bin/sh\necho mine\n' > "$HOME/.claude/statusline.sh"
rm -f "$K_PUSHED".*
out=$(K_RUNNING=1 run push-settings)
assert_has "push-settings copies settings.json as the template new sessions start from" "settings.template.json" "$(cat "$K_LOG")"
assert_has "...and the status line script" "statusline.sh" "$(cat "$K_LOG")"
assert_eq "what was sent is this machine's" "2" "$(cat "$K_PUSHED".* | grep -c -e '"model": "opus"' -e 'echo mine')"
tmpl=$(for f in "$K_PUSHED".*; do jq -c 'select(type == "object")' "$f" 2>/dev/null; done)
assert_eq "...the template without the hooks aidc sync setup added (this machine's paths), its own kept" \
    '{"SessionEnd":[{"hooks":[{"type":"command","command":"mine"}]}]}' "$(printf '%s' "$tmpl" | jq -c .hooks)"
# The script Claude Code's own /statusline writes, named as it names it: this form was skipped
# unsaid, and every cluster session's line stayed empty (2026-12-31). It is synced, not copied:
# written into the receive-only folder too, the two would be a conflict.
# shellcheck disable=SC2016  # the literal $HOME a settings file holds
line() { jq -n --arg c "$1" '{model: "opus", statusLine: {type: "command", command: $c}}' > "$HOME/.claude/settings.json"; rm -f "$K_PUSHED".*; : > "$K_LOG"; }
copied() { cat "$K_PUSHED".* | grep -c 'echo mine'; }
printf '#!/bin/sh\necho mine\n' > "$HOME/.claude/statusline-command.sh"
# shellcheck disable=SC2016
line 'bash $HOME/.claude/statusline-command.sh'
out=$(K_RUNNING=1 run push-settings)
assert_eq "the synced status line script is said and not copied" "yes 0" "$(case "$out" in *"status line: statusline-command.sh (synced"*) echo yes ;; esac) $(copied)"
assert_has "...one that has not arrived is named" "not in the cluster yet: ~/.claude/statusline-command.sh" \
    "$(K_RUNNING=1 K_MISSING="statusline-command.sh" run push-settings)"
# shellcheck disable=SC2016
line 'sh $HOME/.claude/statusline.sh'
out=$(K_RUNNING=1 run push-settings)
assert_eq "another script directly under ~/.claude is copied, however its path is written" "1" "$(copied)"
printf 'sekrit\n' > "$HOME/.claude/.credentials.json"
# shellcheck disable=SC2088,SC2016
for bad in '~/.claude/.credentials.json' '~/.claude/scripts/line.sh' '~/.claude/gone.sh' '~/bin/line' '~/.claude/settings.json' '/Users/someone/.claude/line.sh'; do
    line "sh $bad"
    out=$(K_RUNNING=1 run push-settings)
    assert_has "a status line naming $bad: the settings go" "exit=0" "$out"
    assert_has "...said to stay empty" "WARNING: the status line stays empty in cluster sessions" "$out"
    assert_eq "...and only the template is copied" "1 0" "$(set -- "$K_PUSHED".*; echo $#) $(cat "$K_PUSHED".* | grep -c sekrit)"
done
rm -f "$HOME/.claude/.credentials.json" "$HOME/.claude/statusline-command.sh"
# A hook runs in a session as written: one whose script the cluster does not have fails every
# call it guards (seen 2026-12-14: a pushed PreToolUse hook stopped every Bash call).
mkdir -p "$HOME/.claude/hooks" "$HOME/.claude/scripts" "$HOME/bin"
printf '#!/bin/sh\n' > "$HOME/.claude/hooks/guard.py"; printf '#!/bin/sh\n' > "$HOME/.claude/scripts/local.sh"
hooks_json() {   # <command>...: a settings.json whose PreToolUse hooks are these commands
    local c; { printf '{"model":"opus","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":['
        local sep=""; for c in "$@"; do printf '%s{"type":"command","command":%s}' "$sep" "$(jq -n --arg c "$c" '$c')"; sep=","; done
        printf ']}]}}'; } > "$HOME/.claude/settings.json"
}
pushed_hooks() { for f in "$K_PUSHED".*; do jq -c 'select(type == "object") | [.hooks.PreToolUse[]?.hooks[]?.command]' "$f" 2>/dev/null; done; }
# shellcheck disable=SC2088  # the literal ~ a settings file holds
hooks_json 'python3 ~/.claude/hooks/guard.py' "python3 ${HOME}/.claude/hooks/guard.py --strict" 'jq -e .tool_name'
rm -f "$K_PUSHED".*; : > "$K_LOG"
out=$(K_RUNNING=1 run push-settings)
assert_has "hooks whose scripts the shared folder carries are pushed" "exit=0" "$out"
assert_eq "...this machine's Claude dir written as the session's (~/.claude), a bare command as it is" \
    '["python3 ~/.claude/hooks/guard.py","python3 ~/.claude/hooks/guard.py --strict","jq -e .tool_name"]' "$(pushed_hooks)"
assert_not_has "...and nothing is said to be missing when the cluster has the script" "not in the cluster yet" "$out"
out=$(K_RUNNING=1 K_MISSING="hooks/guard.py" run push-settings)
assert_has "a script the sync has not brought to the cluster yet is named" "not in the cluster yet: ~/.claude/hooks/guard.py" "$out"
# shellcheck disable=SC2088,SC2016  # the literal ~ and $HOME a settings file holds
for bad in '~/.claude/scripts/local.sh' '~/.claude/hooks/gone.py' "${HOME}/bin/tool" '/Users/someone/bin/tool' '$HOME/bin/tool'; do
    hooks_json 'python3 ~/.claude/hooks/guard.py' "sh $bad"
    rm -f "$K_PUSHED".*; : > "$K_LOG"
    out=$(K_RUNNING=1 run push-settings)
    assert_has "a hook naming $bad stops the push" "exit=1" "$out"
    assert_has "...named, with its event" "the PreToolUse hook \"sh $bad\" cannot run in a cluster session" "$out"
    assert_not_has "...and nothing is copied" "settings.template.json" "$(cat "$K_LOG")"
done
out=$(K_RUNNING=1 run push-settings --skip-hooks)
assert_has "--skip-hooks pushes without it" "exit=0" "$out"
assert_has "...saying which hook was left out and why" 'left out of the template: the PreToolUse hook "sh $HOME/bin/tool": it names $HOME/bin/tool, which is on this machine only' "$out"
assert_eq "...the hooks that can run kept" '["python3 ~/.claude/hooks/guard.py"]' "$(pushed_hooks)"
# A hook is left out by where it is, never by its text: one whose command runs over lines was
# said to be left out and pushed all the same.
hooks_json 'python3 ~/.claude/hooks/guard.py' "$(printf 'sh /Users/someone/bin/tool \\\n\t--flag')"
rm -f "$K_PUSHED".*
out=$(K_RUNNING=1 run push-settings --skip-hooks)
assert_has "a hook whose command runs over lines is named as left out" 'left out of the template: the PreToolUse hook "sh /Users/someone/bin/tool' "$out"
assert_eq "...and is left out" '["python3 ~/.claude/hooks/guard.py"]' "$(pushed_hooks)"
hooks_json 'sh /Users/someone/bin/tool'
rm -f "$K_PUSHED".*
out=$(K_RUNNING=1 run push-settings --skip-hooks)
assert_eq "a template left with no hook has no hooks key" "null" "$(for f in "$K_PUSHED".*; do jq -c 'select(type == "object") | .hooks' "$f" 2>/dev/null; done)"
# A running session keeps the settings.json it was given: a template pushed later reaches it only
# when the user says so (seen 2026-12-16: a setting removed on the laptop and pushed stayed in a
# running session).
export K_SESSDIR="$SCRATCH/sessions"; mkdir -p "$K_SESSDIR"
printf '{"model":"opus"}' > "$HOME/.claude/settings.json"; rm -f "$HOME/.claude/statusline.sh"
rm -f "$K_PUSHED".*
out=$(K_RUNNING=1 run push-settings --no-sessions)
want=$(for f in "$K_PUSHED".*; do jq -e 'type == "object"' "$f" >/dev/null 2>&1 && sha256sum < "$f" | cut -c1-64; done)
assert_eq "with no session running, nothing is said to differ" 1 "$(printf '%s' "$out" | grep -c "every running session's settings.json is this template")"
old=$(printf 'old' | sha256sum | cut -c1-64); other=$(printf 'other' | sha256sum | cut -c1-64)
printf '%s|%s\n' "$want" "$want" > "$K_SESSDIR/current"
printf '%s|%s\n' "$old" "$old" > "$K_SESSDIR/behind"
printf '%s|%s\n' "$old" "$other" > "$K_SESSDIR/edited"
printf '%s|none\n' "$old" > "$K_SESSDIR/early"
printf 'none|none\n' > "$K_SESSDIR/bare"
export K_SESSIONS='current\t1\nbehind\t1\nedited\t1\nearly\t1\nbare\t1\nstopped\t0\n'
rm -f "$K_SESSDIR"/*.written
out=$(K_RUNNING=1 run push-settings --no-sessions)
assert_has "--no-sessions: exit 0" "exit=0" "$out"
assert_has "a session's copy unchanged since aidc copied it is listed as such" "behind: its settings.json is not this template (not changed in the session since aidc copied it)" "$out"
assert_has "one changed in the session is listed, saying the template would replace those changes" "edited: its settings.json is not this template (CHANGED IN THE SESSION" "$out"
assert_has "one copied before aidc kept the copy's hash says that cannot be told" "early: its settings.json is not this template (copied before aidc kept a record" "$out"
assert_has "one with no settings.json says so" "bare: its settings.json is not this template (it has none)" "$out"
assert_not_has "a session already on the template is not listed" "current:" "$out"
assert_has "...the count is of those that differ" "4 running session(s) keep their own settings.json" "$out"
assert_not_has "a stopped session is not read" "stopped-dev-0" "$(cat "$K_LOG")"
assert_has "it is read as the session user" "exec behind-dev-0 -c dev -- su vscode -s /bin/sh -c" "$(cat "$K_LOG")"
assert_has "...and the way to write them is named" "aidc sync push-settings --sessions" "$out"
assert_eq "...and nothing is written" "" "$(ls "$K_SESSDIR"/*.written 2>/dev/null)"
out=$(K_RUNNING=1 run push-settings)
assert_has "asked with no terminal, it does not ask and writes nothing" "not a terminal, so not asked" "$out"
assert_eq "..." "" "$(ls "$K_SESSDIR"/*.written 2>/dev/null)"
out=$(K_RUNNING=1 run push-settings --sessions)
assert_has "--sessions: exit 0" "exit=0" "$out"
assert_eq "it writes the template into each session that differs, and no other" "bare behind early edited" \
    "$(cd "$K_SESSDIR" && ls *.written | sed 's/\.written$//' | paste -sd' ' -)"
assert_eq "...what it writes is the template pushed" "$want" "$(sha256sum < "$K_SESSDIR/edited.written" | cut -c1-64)"
assert_has "...saying the session's Claude reads it at its next start" "behind: written; its Claude reads it at its next start (aidc restart behind)" "$out"
rm -f "$K_SESSDIR"/*.written
out=$(K_RUNNING=1 K_FAIL_SESSION=edited run push-settings --sessions)
assert_has "a session whose copy could not be read is named and left as it is" "could not read edited's settings.json; it is left as it is" "$out"
assert_eq "...the others are written" "bare behind early" "$(cd "$K_SESSDIR" && ls *.written | sed 's/\.written$//' | paste -sd' ' -)"
rm -f "$K_SESSDIR"/*.written
printf '#!/bin/sh\necho mine\n' > "$HOME/.claude/statusline.sh"
printf '{"model":"opus","statusLine":{"type":"command","command":"~/.claude/statusline.sh"}}' > "$HOME/.claude/settings.json"
out=$(K_RUNNING=1 K_FAIL_WRITE=behind run push-settings --sessions)
assert_has "a session that cannot be written is named, and push-settings fails" "behind: could not write its settings.json; it is left as it was" "$out"
assert_has "..." "exit=1" "$out"
assert_eq "...the others are written (this template has a status line, so none is on it)" "bare current early edited" "$(cd "$K_SESSDIR" && ls *.written | sed 's/\.written$//' | paste -sd' ' -)"
assert_has "...and it stops nothing before it: the status line script is pushed" "statusline.sh" "$(cat "$K_LOG")"
rm -f "$HOME/.claude/statusline.sh"

# The session side, run here as written with the session's folder moved into scratch: the copy
# kept, the new one in place with its hash, the read giving both.
sd="$SCRATCH/vscode-claude"; mkdir -p "$sd"
sess_sh() { sed "s|d=/home/vscode/.claude|d=${sd}|" <<<"$1"; }
read_sh=$(sess_sh "$(sed -n "s/^SYNC_SETTINGS_READ='\(.*\)'$/\1/p" "$AIDC_ROOT/scripts/k8s/sync.sh")")
write_sh=$(sess_sh "$(sed -n "s/^SYNC_SETTINGS_WRITE='\(.*\)'$/\1/p" "$AIDC_ROOT/scripts/k8s/sync.sh")")
assert_eq "a session with no copy reads as none" "none|none" "$(sh -c "$read_sh")"
printf '{"mine":1}\n' > "$sd/settings.json"
printf '{"new":1}\n' | sh -c "$write_sh"
assert_eq "the write puts the template in place" '{"new":1}' "$(cat "$sd/settings.json")"
assert_eq "...keeps the session's copy" '{"mine":1}' "$(cat "$sd/settings.json.aidc-before")"
assert_eq "...private to the session user" "600" "$(stat -c %a "$sd/settings.json" 2>/dev/null || stat -f %Lp "$sd/settings.json")"
n=$(printf '{"new":1}\n' | sha256sum | cut -c1-64)
assert_eq "...and the read gives the copy's hash and the one aidc recorded, the same" "${n}|${n}" "$(sh -c "$read_sh")"
printf 'elsewhere\n' > "$SCRATCH/target"; rm -f "$sd/settings.json.aidc-before"; ln -s "$SCRATCH/target" "$sd/settings.json.aidc-before"
printf '{"newer":1}\n' | sh -c "$write_sh"
assert_eq "a link left under the kept copy's name is replaced, never written through" "elsewhere" "$(cat "$SCRATCH/target")"
manifest_cmd=$(AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '. "$1/scripts/k8s/lib.sh"; . "$1/scripts/k8s/manifests.sh"; _k8s_claude_shared_cmd' _ "$AIDC_ROOT" 2>&1)
assert_has "a new session's first copy records its hash, so a later push can tell the session's own changes" \
    'sha256sum < "$d/settings.json" | cut -c1-64 > "$d/.aidc-settings-from-template"' "$manifest_cmd"
unset K_SESSIONS

# The template is one machine's own settings.json: a push from another machine replaces it only
# when the user says so (seen 2026-12-16: a push from a machine set up for another project
# replaced the template and, with --sessions, a running session's copy). A machine is its own
# id, kept in its aidc config dir; its host name is only the label.
printf '{"model":"opus"}' > "$HOME/.claude/settings.json"
rm -f "$HOME/.config/aidc/machine-id" "$K_PUSHED".*; : > "$K_LOG"
out=$(K_RUNNING=1 run push-settings --no-sessions)
assert_has "a cluster with no template takes this machine's" "exit=0" "$out"
ME=$(cat "$HOME/.config/aidc/machine-id" 2>/dev/null)
assert_eq "...this machine's id is made once and kept" "32" "${#ME}"
assert_has "...the origin is recorded beside the template" "settings.template.from" "$(grep 'exec -i deployment/syncthing' "$K_LOG")"
assert_has "...as this machine's id and host name" "sh ${ME} here" "$(grep 'exec -i deployment/syncthing' "$K_LOG")"
assert_has "...and says so, by name" "the template new cluster sessions start from (pushed from here)" "$out"
want=$(for f in "$K_PUSHED".*; do jq -e 'type == "object"' "$f" >/dev/null 2>&1 && sha256sum < "$f" | cut -c1-64; done)
: > "$K_LOG"; K_RUNNING=1 run push-settings --no-sessions >/dev/null
assert_eq "...the same id on the next push" "$ME" "$(cat "$HOME/.config/aidc/machine-id")"
printf 'garbage\n' > "$HOME/.config/aidc/machine-id"; K_RUNNING=1 run push-settings --no-sessions >/dev/null
assert_eq "an id file that is not one is made again" "32" "$(tr -d '\n' < "$HOME/.config/aidc/machine-id" | wc -c | tr -d ' ')"
rm -f "$HOME/.config/aidc/machine-id"; mkdir "$HOME/.config/aidc/machine-id"; : > "$K_LOG"
out=$(K_RUNNING=1 run push-settings --no-sessions)
assert_has "when this machine's id cannot be kept, nothing is pushed" "exit=1" "$out"
assert_has "...saying why" "machine-id (this machine's id for the settings template)" "$out"
assert_not_has "..." "exec -i deployment/syncthing" "$(cat "$K_LOG")"
rmdir "$HOME/.config/aidc/machine-id"
printf '%s\n' "$ME" > "$HOME/.config/aidc/machine-id"
old=$(printf 'old' | sha256sum | cut -c1-64)
OTHER=ffffffffffffffffffffffffffffffff
export K_SESSIONS='behind\t1\n'
printf '%s|%s\n' "$old" "$old" > "$K_SESSDIR/behind"
rm -f "$K_SESSDIR"/*.written
for from in "${OTHER} other" "none" "legacyname"; do
    : > "$K_LOG"
    out=$(K_RUNNING=1 K_TEMPLATE="${old}|${from}" run push-settings --sessions)
    assert_has "a different template pushed from '${from}' is not replaced without asking" "exit=1" "$out"
    assert_not_has "...nothing is copied" "exec -i deployment/syncthing" "$(cat "$K_LOG")"
    assert_eq "...nor written into any session, --sessions or not" "" "$(ls "$K_SESSDIR"/*.written 2>/dev/null)"
done
out=$(K_RUNNING=1 K_TEMPLATE="${old}|${OTHER} other" run push-settings)
assert_has "the refusal names both machines and the way past it" "nothing pushed: the cluster's template was pushed from other, not from this machine (here), and differs from this machine's settings.json. Push from that machine, or replace it with this machine's: aidc sync push-settings --replace-template" "$out"
out=$(K_RUNNING=1 K_TEMPLATE="${old}|${OTHER} here" run push-settings)
assert_has "another machine with this machine's host name is another machine" "pushed from another machine also named here, not from this machine (here)" "$out"
out=$(K_RUNNING=1 K_TEMPLATE="${old}|none" run push-settings)
assert_has "a template pushed before its origin was kept says so" "pushed from a machine aidc did not record (pushed before it kept the origin)" "$out"
for t in "${old}|${ME} here" "${old}|${ME} renamed" "${want}|${OTHER} other" "${want}|none"; do
    : > "$K_LOG"
    out=$(K_RUNNING=1 K_TEMPLATE="$t" run push-settings --no-sessions)
    assert_has "replaced without asking: '${t#*|}' (this machine, by id, whatever its name; or the same content)" "exit=0" "$out"
    assert_has "..." "exec -i deployment/syncthing" "$(cat "$K_LOG")"
done
: > "$K_LOG"
out=$(K_RUNNING=1 K_TEMPLATE="${old}|${OTHER} other" run push-settings --replace-template --sessions)
assert_has "--replace-template replaces another machine's template" "exit=0" "$out"
assert_has "...saying whose it was" "the cluster's template was pushed from other; replacing it with here's (--replace-template)" "$out"
assert_eq "...and the sessions step goes on as asked" "behind" "$(cd "$K_SESSDIR" && ls *.written | sed 's/\.written$//' | paste -sd' ' -)"
rm -f "$K_SESSDIR"/*.written
for t in fail "|" empty; do
    : > "$K_LOG"
    if [ "$t" = fail ]; then out=$(K_RUNNING=1 K_FAIL_TEMPLATE=1 run push-settings)
    else out=$(K_RUNNING=1 K_TEMPLATE="$t" run push-settings); fi
    assert_has "when the cluster's template cannot be read ('${t}'), nothing is pushed" "nothing pushed: could not read which machine pushed the cluster's template" "$out"
    assert_not_has "..." "exec -i deployment/syncthing" "$(cat "$K_LOG")"
done
out=$(K_RUNNING=1 K_FAIL_TEMPLATE=1 run push-settings --replace-template --no-sessions)
assert_has "...unless --replace-template" "exit=0" "$out"
# At a terminal both questions are asked; util-linux script gives the run one, fed from a pipe
# (the BSD script on macOS takes its input on a timing, so these run on Linux only).
if script -qec true /dev/null >/dev/null 2>&1; then
    tty_run() {   # <answers> <push-settings args>...: the run at a terminal, answering in order
        local ans="$1"; shift
        : > "$K_LOG"
        printf '%b' "$ans" | script -qec "$(printf '%q ' "$AIDC_ROOT/scripts/aidc" sync push-settings "$@")" /dev/null 2>&1 | tr -d '\r'
    }
    out=$(K_RUNNING=1 K_TEMPLATE="${old}|${OTHER} other" tty_run 'n\n')
    assert_has "at a terminal, another machine's template is asked about" "The cluster's template was pushed from other, not from this machine (here)" "$out"
    assert_has "...no leaves it" "nothing pushed: the cluster's template is left as other pushed it" "$out"
    assert_not_has "..." "exec -i deployment/syncthing" "$(cat "$K_LOG")"
    out=$(K_RUNNING=1 K_TEMPLATE="${old}|${OTHER} other" tty_run 'y\nn\n')
    assert_has "...yes replaces it" "the template new cluster sessions start from (pushed from here)" "$out"
    assert_has "..." "exec -i deployment/syncthing" "$(cat "$K_LOG")"
    assert_has "...then the running sessions are asked about" "Write the template into these 1 session(s)?" "$out"
    assert_has "...and no to that leaves them" "left as they are" "$out"
    assert_eq "..." "" "$(ls "$K_SESSDIR"/*.written 2>/dev/null)"
    out=$(K_RUNNING=1 K_TEMPLATE="${old}|${ME} here" tty_run 'y\n')
    assert_not_has "this machine's own template is not asked about" "The cluster's template was pushed from" "$out"
    assert_has "...yes to the sessions writes them" "behind: written" "$out"
    assert_eq "..." "behind" "$(cd "$K_SESSDIR" && ls *.written | sed 's/\.written$//' | paste -sd' ' -)"
    rm -f "$K_SESSDIR"/*.written
else
    echo "  SKIP: the questions at a terminal (needs util-linux script)"
fi
unset K_SESSIONS

# The cluster side of it, run here as written with the shared folder moved into scratch.
tf="$SCRATCH/shared"; mkdir -p "$tf"
tmpl_sh() { sed "s|f=/var/syncthing/shared|f=${tf}|" <<<"$1"; }
tread_sh=$(tmpl_sh "$(sed -n "s/^SYNC_TEMPLATE_READ='\(.*\)'$/\1/p" "$AIDC_ROOT/scripts/k8s/sync.sh")")
twrite_sh=$(tmpl_sh "$(sed -n "s/^SYNC_TEMPLATE_WRITE='\(.*\)'$/\1/p" "$AIDC_ROOT/scripts/k8s/sync.sh")")
assert_eq "a cluster with no template reads as none" "none|none" "$(sh -c "$tread_sh")"
printf '{"t":1}\n' > "$tf/settings.template.json"
assert_eq "one pushed before the origin was kept reads with no origin" "$(printf '{"t":1}\n' | sha256sum | cut -c1-64)|none" "$(sh -c "$tread_sh")"
printf '{"t":2}\n' | sh -c "$twrite_sh" sh box1
assert_eq "the write puts the template in place" '{"t":2}' "$(cat "$tf/settings.template.json")"
assert_eq "...and the read gives its hash and the machine that pushed it" "$(printf '{"t":2}\n' | sha256sum | cut -c1-64)|box1" "$(sh -c "$tread_sh")"
assert_eq "...leaving no temporary file" "settings.template.from settings.template.json" "$(ls -A "$tf" | paste -sd' ' -)"

out=$(K_RUNNING=1 run push-settings --bogus)
assert_has "an unknown argument is refused" "unknown argument" "$out"
out=$(run push-settings)
assert_has "with no pod running it says so" "aidc sync start" "$out"

echo "=== this machine's side, through the dispatcher ==="
out=$(run setup)
assert_has "setup writes the ignore list" "wrote ${HOME}/.claude/.stignore" "$out"
assert_eq "...the sync set" "*" "$(tail -1 "$HOME/.claude/.stignore")"
assert_has "...and says what is next" "aidc sync status" "$out"

echo
echo "k8s sync: passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
