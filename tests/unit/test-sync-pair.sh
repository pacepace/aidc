#!/usr/bin/env bash
# Unit tests for `aidc sync pair` (scripts/cmd-sync.sh, scripts/lib/syncthing-local.sh): this
# machine's own Syncthing configured over its REST API (K8S-18): LAN/VPN only, the cluster's pod
# and the other machines under sync.peers as devices, the two folders Send & Receive.
#
# curl, syncthing, docker and kubectl are PATH stubs, and the test refuses to run unless each
# resolves to its stub: with a real curl, `pair` would reconfigure whatever Syncthing answers on
# this host's loopback. HOME and AIDC_SYNCTHING_CONFIG are scratch. Needs yq and jq; skips
# without them.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/sync-pair-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/st"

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

ME=AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA
P1=BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB
P2=CCCCCCC-CCCCCCC-CCCCCCC-CCCCCCC-CCCCCCC-CCCCCCC-CCCCCCC-CCCCCCC
POD=ZZZZZZZ-YYYYYYY-XXXXXXX-WWWWWWW-VVVVVVV-UUUUUUU-TTTTTTT-SSSSSSS

# A Syncthing that remembers what it is sent: each PUT/PATCH body lands in $ST_DIR as
# <kind>.<id>.json and in $ST_LOG as "METHOD path body"; a GET of a folder answers the stored
# one or fails (404), and of the devices, every stored device. It refuses a new folder while
# ~/.claude has no ignore list, as the order pair works in must never let happen.
cat > "$SCRATCH/bin/curl" <<'STUB_CURL'
#!/usr/bin/env bash
method=GET data="" url="" key=""
while [ $# -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift ;;
        --data) data="$2"; shift ;;
        -H) case "$2" in X-API-Key:*) key="${2#X-API-Key: }" ;; esac; shift ;;
        --noproxy|--max-time) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
path="${url#*/rest/}"
printf '%s %s %s\n' "$method" "$path" "$data" >> "$ST_LOG"
printf '%s\n' "$url" >> "$ST_LOG.urls"
[ "${ST_DOWN:-}" = 1 ] && exit 7
[ "$key" = sekrit ] || exit 22
case "$method $path" in
    "GET system/ping") echo '{"ping":"pong"}' ;;
    "GET system/status") printf '{"myID":"%s"}\n' "$ST_ME" ;;
    "GET config/devices") cat "$ST_DIR"/device.*.json 2>/dev/null | jq -s -c . ;;
    "GET db/status?folder=aidc-settings") echo '{"state":"idle","needFiles":1,"errors":0}' ;;
    "POST db/scan?"*) [ "${ST_NO_SCAN:-}" != 1 ] || exit 28 ;;
    "GET config/folders/"*) f="$ST_DIR/folder.${path##*/}.json"; [ -f "$f" ] || exit 22; cat "$f" ;;
    "PUT config/devices/"*) printf '%s' "$data" > "$ST_DIR/device.${path##*/}.json" ;;
    "PUT config/folders/"*) [ "$(tail -1 "$HOME/.claude/.stignore" 2>/dev/null)" = '*' ] || exit 22
        printf '%s' "$data" > "$ST_DIR/folder.${path##*/}.json" ;;
    "PATCH config/folders/"*) f="$ST_DIR/folder.${path##*/}.json"
        jq -c --argjson p "$data" '. + $p' "$f" > "$f.new" && mv "$f.new" "$f" ;;
    "PATCH config/options") printf '%s' "$data" > "$ST_DIR/options.json" ;;
    *) exit 22 ;;
esac
STUB_CURL
printf '#!/bin/sh\necho "syncthing stub: not expected here: $*" >&2\nexit 1\n' > "$SCRATCH/bin/syncthing"
cat > "$SCRATCH/bin/kubectl" <<'STUB_KUBECTL'
#!/bin/sh
[ "${K_DOWN:-}" = 1 ] && exit 1
case "$*" in
    *"get deployment syncthing"*) printf 'syncthing|1' ;;
    *"device-id"*) echo "$K_POD" ;;
esac
exit 0
STUB_KUBECTL
chmod +x "$SCRATCH/bin/curl" "$SCRATCH/bin/syncthing" "$SCRATCH/bin/kubectl"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
for t in curl syncthing; do
    [ "$(command -v "$t")" = "$STUB_TOOLS_DIR/$t" ] \
        || { echo "FAIL: $t on PATH is $(command -v "$t"), not this test's stub; refusing to run"; exit 1; }
done

H="$SCRATCH/home"
cat > "$SCRATCH/st/config.xml" <<'XML'
<configuration version="37">
    <gui enabled="true" tls="false">
        <address>127.0.0.1:18384</address>
        <apikey>sekrit</apikey>
    </gui>
    <options>
        <listenAddress>default</listenAddress>
    </options>
</configuration>
XML
config() {
    cat > "$H/.config/aidc/config.yaml" <<YAML
connection: cluster
kubernetes:
  user: alice
  storage_class: shared
sync:
  peers:
$1
YAML
}
pair() {
    HOME="$H" AIDC_SYNCTHING_CONFIG="$SCRATCH/st/config.xml" ST_LOG="$SCRATCH/st.log" ST_DIR="$SCRATCH/st" \
        ST_ME="$ME" K_POD="$POD" AIDC_SYNC_SETTLE_S="${SETTLE:-0}" "$AIDC_ROOT/scripts/aidc" sync "${VERB:-pair}" "$@" 2>&1
}
folder() { jq -c "$2" "$SCRATCH/st/folder.$1.json"; }

echo "== a first pair: LAN/VPN only, the pod and the other machines, both folders"
config "    - {name: mac, device_id: $ME, address: 10.0.0.1, port: 22001}
    - {name: linux, device_id: $P1, address: 10.0.0.2, cluster_address: 10.9.9.2}
    - {name: laptop, device_id: $P2, address: 10.0.0.3}"
out=$(pair; echo "|$?")
assert_has "exit 0" "|0" "$out"
assert_eq "asked on the GUI address of Syncthing's own config, nowhere else" "http://127.0.0.1:18384" \
    "$(sed 's:/rest/.*::' "$SCRATCH/st.log.urls" | sort -u)"
# Without these a conversation could leave through a public relay or be announced to a
# discovery server.
assert_eq "no discovery, relays, NAT traversal or reports; one TCP listener on this machine's own port" \
    '{"listenAddresses":["tcp://0.0.0.0:22001"],"globalAnnounceEnabled":false,"localAnnounceEnabled":false,"relaysEnabled":false,"natEnabled":false,"urAccepted":-1,"crashReportingEnabled":false}' \
    "$(jq -c . "$SCRATCH/st/options.json")"
assert_eq "another machine: dialed at its address (not the one the cluster dials), never an introducer, no folders accepted for it" \
    "{\"deviceID\":\"$P1\",\"name\":\"linux\",\"addresses\":[\"tcp://10.0.0.2:22000\"],\"compression\":\"metadata\",\"introducer\":false,\"autoAcceptFolders\":false,\"paused\":false}" \
    "$(jq -c . "$SCRATCH/st/device.$P1.json")"
assert_eq "the cluster's pod: it dials in, nothing dials it" '["dynamic"]' "$(jq -c .addresses "$SCRATCH/st/device.$POD.json")"
assert_eq "this machine is not its own device" "no" "$([ -e "$SCRATCH/st/device.$ME.json" ] && echo yes || echo no)"
assert_eq "conversations: ~/.claude/projects, Send & Receive" "[\"$H/.claude/projects\",\"sendreceive\"]" "$(folder aidc-claude-projects '[.path, .type]')"
# Send Only here would keep one machine's skills and output styles from reaching another.
assert_eq "the Claude files: ~/.claude, Send & Receive" "[\"$H/.claude\",\"sendreceive\"]" "$(folder aidc-claude-shared '[.path, .type]')"
want=$(printf '%s\n' "$P1" "$P2" "$POD" | sort | jq -R -s -c 'split("\n") | map(select(length > 0))')
assert_eq "each shared with the two machines and the pod" "$want $want" \
    "$(folder aidc-claude-projects '[.devices[].deviceID]') $(folder aidc-claude-shared '[.devices[].deviceID]')"
# The shared folder is ~/.claude: without its list, credentials would be offered to every device.
assert_eq "the ignore lists are written before any folder is added" "yes" \
    "$([ "$(tail -1 "$H/.claude/.stignore")" = '*' ] && [ -f "$H/.claude/projects/.stignore" ] && echo yes)"
assert_has "this machine's device ID is said" "$ME" "$out"
want=$(printf '%s\n' "$P1" "$P2" | sort | jq -R -s -c 'split("\n") | map(select(length > 0))')
# The cluster runs the sessions: with this folder it could put a repo in admin merge mode.
assert_eq "the git settings: ~/.config/aidc/synced, with the two machines and never the pod" \
    "[\"$H/.config/aidc/synced\",\"sendreceive\",$want]" "$(folder aidc-settings '[.path, .type, [.devices[].deviceID]]')"
assert_eq "...only git.yaml, the connections and the messaging service leave it" '*.sync-conflict-* !/git.yaml !/connection-*.yaml !/messages.yaml *' "$(grep -v '^//' "$H/.config/aidc/synced/.stignore" | paste -sd' ' -)"
# An empty one made here could win over the one another machine is about to send.
assert_eq "...and with no git settings per repo here, none is written" "no" "$([ -e "$H/.config/aidc/synced/git.yaml" ] && echo yes || echo no)"

echo "== the git settings per repo, from this machine's config once"
printf 'git:\n  mode: rules\n  admin_merge: [o/r]\n  repo_modes: {o/x: ask}\n' >> "$H/.config/aidc/config.yaml"
jq -c --arg p "$POD" '.devices += [{deviceID: $p}]' "$SCRATCH/st/folder.aidc-settings.json" > "$SCRATCH/st/f" && mv "$SCRATCH/st/f" "$SCRATCH/st/folder.aidc-settings.json"
out=$(pair; echo "|$?")
assert_eq "git.yaml has the two that are per repo" '{"git":{"admin_merge":["o/r"],"repo_modes":{"o/x":"ask"}}}' \
    "$(yq -o json -I0 '.' "$H/.config/aidc/synced/git.yaml")"
assert_has "...said" "are read from it now" "$out"
assert_eq "...a pod someone gave the folder to is taken off it" "$want" "$(folder aidc-settings '[.devices[].deviceID]')"
echo '{git: {admin_merge: [a/b]}}' > "$H/.config/aidc/synced/git.yaml"
# Without the scan, a name added to the ignore list syncs up to an hour later (seen 2026-12-31).
assert_eq "the Claude folder is scanned after it is shared, so a changed ignore list counts now" "shared scanned" \
    "$(grep -oE '^(PUT|PATCH) config/folders/aidc-claude-shared|^POST db/scan\?folder=aidc-claude-shared' "$SCRATCH/st.log" | sed 's/^P[AU].*/shared/; s/^POST.*/scanned/' | uniq | tail -2 | paste -sd' ' -)"
out=$(ST_NO_SCAN=1 pair); rc=$?
assert_has "a scan that fails is said" "within the hour" "$out"
assert_has "...and the pairing goes on to its end" "this machine's device ID: ${ME}|0" "${out}|${rc}"
assert_has "status says how the folder stands here (the pod never has it)" "synced): idle, 1 files to fetch" "$(VERB=status pair)"
out=$(pair)
assert_eq "one that is there is never written over" '{git: {admin_merge: [a/b]}}' "$(cat "$H/.config/aidc/synced/git.yaml")"
assert_has "...and what this config has that it lacks is named, however early it came" "WARNING: o/x no longer has a git mode of its own (it was ask)" "$out"
# The last machine paired would otherwise replace the first one's: Syncthing keeps the newer file.
rm -f "$H/.config/aidc/synced/git.yaml"
( sleep 2; echo '{git: {admin_merge: [a/b], repo_modes: {O/X: rules}}}' > "$H/.config/aidc/synced/git.yaml" ) &
out=$(SETTLE=15 pair); wait
assert_eq "one another machine sends while pair waits is kept, this config not written" '{git: {admin_merge: [a/b], repo_modes: {O/X: rules}}}' "$(cat "$H/.config/aidc/synced/git.yaml")"
assert_has "...and what this config had that it lacks is named" "WARNING: o/r is no longer in admin merge mode" "$out"
assert_eq "...only that" "1" "$(printf '%s\n' "$out" | grep -c 'WARNING:')"
rm -f "$H/.config/aidc/synced/git.yaml"
config "    - {name: linux, device_id: $P1, address: 10.0.0.2}"
printf 'git:\n  admin_merge: [nope]\n' >> "$H/.config/aidc/config.yaml"
out=$(pair; echo "|$?")
assert_has "a bad entry is refused, not given to every machine" "git.admin_merge: nope is not owner/name" "$out"
assert_eq "...nothing written" "no" "$([ -e "$H/.config/aidc/synced/git.yaml" ] && echo yes || echo no)"

echo "== run again after sync.peers changed, with the cluster not answering"
config "    - {name: mac, device_id: $ME, address: 10.0.0.1, port: 22001}
    - {name: linux, device_id: $P1, address: 10.0.0.9}"
out=$(K_DOWN=1 pair; echo "|$?")
assert_has "exit 0" "|0" "$out"
assert_has "said: paired with the machines only" "paired with your machines only" "$out"
assert_eq "a machine's new address is taken" '["tcp://10.0.0.9:22000"]' "$(jq -c .addresses "$SCRATCH/st/device.$P1.json")"
want=$(printf '%s\n' "$P1" "$POD" | sort | jq -R -s -c 'split("\n") | map(select(length > 0))')
# Dropping the pod because the cluster was unreachable for one run would stop the cluster's sync.
assert_eq "the removed machine leaves the folders; the pod stays though it could not be asked" "$want" \
    "$(folder aidc-claude-projects '[.devices[].deviceID] | sort')"
assert_eq "...and is not deleted as a device" "yes" "$([ -e "$SCRATCH/st/device.$P2.json" ] && echo yes)"

echo "== what pair refuses"
rm -f "$SCRATCH/st/options.json"
out=$(pair --keep-options; echo "|$?")
assert_eq "--keep-options: Syncthing's own options are not sent" "no" "$([ -e "$SCRATCH/st/options.json" ] && echo yes || echo no)"
assert_has "...and it says what that leaves open" "may use them" "$out"
jq -c '.path = "/somewhere/else"' "$SCRATCH/st/folder.aidc-claude-projects.json" > "$SCRATCH/st/f" && mv "$SCRATCH/st/f" "$SCRATCH/st/folder.aidc-claude-projects.json"
out=$(pair; echo "|$?")
# Repointing a folder makes Syncthing see every file of the old path as deleted.
assert_has "a folder of that id at another path is never repointed: an error" "|1" "$out"
assert_has "...naming both paths" "at /somewhere/else, not $H/.claude/projects" "$out"
assert_eq "...and it stays where it was" '"/somewhere/else"' "$(folder aidc-claude-projects .path)"
: > "$SCRATCH/st.log"
out=$(ST_DOWN=1 pair; echo "|$?")
assert_has "no Syncthing answering: an error" "|1" "$out"
assert_has "...that says what to start" "start it" "$out"
assert_eq "...and nothing was sent" "0" "$(grep -c -E '^(PUT|PATCH)' "$SCRATCH/st.log")"
out=$(HOME="$H" AIDC_SYNCTHING_CONFIG="$SCRATCH/st/none.xml" "$AIDC_ROOT/scripts/aidc" sync pair 2>&1; echo "|$?")
assert_has "a named config file that is not there: an error, no other place tried" "which is not a file" "$out"
rm -f "$SCRATCH/st"/folder.*.json "$SCRATCH/st/options.json"
config "    - {name: linux, device_id: $P1, address: 10.0.0.2}"
out=$(pair; echo "|$?")
# A machine nobody lists is dialed by nobody: without the line to add, the pairing looks done
# and never connects.
assert_has "a machine not under sync.peers yet: paired, exit 0" "|0" "$out"
assert_has "...told it is not listed, with the line to add" "device_id: $ME, address:" "$out"
assert_eq "...and it listens on Syncthing's usual port" '["tcp://0.0.0.0:22000"]' "$(jq -c .listenAddresses "$SCRATCH/st/options.json")"
rm -f "$SCRATCH/st"/device.*.json
: > "$SCRATCH/st.log"
config "    - {name: linux, device_id: $P1, address: 10.0.0.2}
    - {name: listed-pod, device_id: $POD, address: 10.0.0.7}"
out=$(pair; echo "|$?")
assert_eq "the pod listed under sync.peers by mistake is never sent as a machine to dial" "0" \
    "$(grep -c "^PUT config/devices/$POD .*tcp://" "$SCRATCH/st.log")"
assert_has "...nor counted as one" "with 1 machine(s) and the cluster" "$out"
# The pod takes no connections: a machine told to dial it would retry an address forever.
assert_eq "...and is the pod it always was: it dials in, nothing dials it" \
    '["aidc-cluster",["dynamic"]]' "$(jq -c '[.name, .addresses]' "$SCRATCH/st/device.$POD.json")"
config "    - {name: far, device_id: $P1, address: 8.8.8.8}"
out=$(pair; echo "|$?")
assert_has "a peer at a public address is refused, as the pod refuses it" "is a public address" "$out"

echo
echo "sync-pair: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
