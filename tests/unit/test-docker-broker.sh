#!/usr/bin/env bash
# Unit tests for the Claude account broker on the Docker backend (scripts/docker/broker.sh,
# scripts/docker/claude.sh; K8S-27, K8S-28): `aidc claude account|broker` reach the container
# aidc-claude-broker; it holds the accounts on a volume only it mounts and is started with nothing
# published and no capability; a session made while it runs gets its own folder of the
# aidc-claude-config volume as its Claude config dir (and no long-lived token), which its audit
# sidecar reads the conversations from, one made while it does not keeps today's way; aidc kill
# forgets the folder.
#
# docker is a PATH stub, and the test refuses to run unless `docker` is that stub: nothing here may
# reach this machine's daemon. HOME holds the config. Needs jq; yq for the compose and settings
# cases.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/docker-broker-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$2', got '$3')"; fi; }
assert_has() {
    case "$3" in *"$2"*) pass "$1" ;;
        *) fail "$1 (no '$2' in:"; printf '%s\n' "$3" | tail -12 | sed 's/^/      /'; echo "    )" ;; esac
}
assert_not_has() {
    case "$3" in *"$2"*) fail "$1 ('$2' present in:"; printf '%s\n' "$3" | tail -12 | sed 's/^/      /'; echo "    )" ;;
        *) pass "$1" ;; esac
}

# docker stub: logs each call (one line, words as given) to $D_LOG.
#   D_DOWN=1           every call fails as an unreachable daemon does
#   D_INSPECT_DOWN=1   only the broker's inspect fails that way (docker info still answers)
#   D_STOP_RC=1        docker stop fails
#   D_BROKER=running|stopped|absent   the broker container (default absent)
#   D_VOLS="a b"       volumes that exist (default none)
#   D_EXEC_RC=1        claude-broker in the container fails
#   D_GITMOUNT=1       the git container running now has its folder of aidc-claude-config
#   D_ENGINE=25.0.3    the Docker Engine's version (default 29.8.0)
#   D_NET_SUBNET=x/n   the broker's network exists, on that subnet (default: it does not exist)
#   D_OTHER_NETS="name=x/n ..."   other Docker networks and their subnets
#   D_NETRM_RC=1       docker network rm fails (a container still on it)
#   D_NET_CREATE_ERR=msg   docker network create fails with that message
#   D_ROUTES='...'     more lines of the Docker host's /proc/net/route (a default route and
#                      docker0 are always there); D_ROUTES_RC=1: the route read fails
# `cp <dir> <ct>:<dest>` keeps the copied folder's config.json at $D_CFG.
cat > "$SCRATCH/bin/docker" <<'STUB_DOCKER_BROKER_q8'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
[ "${D_DOWN:-}" = 1 ] && { echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock" >&2; exit 1; }
a="$*"
case "$a" in
    info*) exit 0 ;;
    "image inspect "*) exit 0 ;;
    "volume inspect "*) case " ${D_VOLS:-} " in *" ${a##* } "*) exit 0 ;; esac; echo "Error: no such volume" >&2; exit 1 ;;
    "volume create "*) exit 0 ;;
    "network inspect "*" aidc-claude-broker-net")
        [ -n "${D_NET_SUBNET:-}" ] && { echo "$D_NET_SUBNET "; exit 0; }
        echo "Error: network aidc-claude-broker-net not found" >&2; exit 1 ;;
    "network inspect "*)
        for n in ${D_OTHER_NETS:-}; do [ "${n%%=*}" = "${a##* }" ] && { echo "${n#*=} "; exit 0; }; done
        echo "Error: network not found" >&2; exit 1 ;;
    "network ls "*)
        [ -n "${D_NET_SUBNET:-}" ] && echo aidc-claude-broker-net
        for n in ${D_OTHER_NETS:-}; do echo "${n%%=*}"; done; exit 0 ;;
    "network rm "*) [ "${D_NETRM_RC:-0}" = 0 ] || echo "Error response from daemon: network has active endpoints" >&2; exit "${D_NETRM_RC:-0}" ;;
    "network create "*)
        [ -n "${D_NET_CREATE_ERR:-}" ] && { echo "$D_NET_CREATE_ERR" >&2; exit 1; }
        exit 0 ;;
    "start aidc-claude-broker") : > "$D_LOG.started"; exit 0 ;;
    "stop "*) [ "${D_STOP_RC:-0}" = 0 ] || echo "Error response from daemon: cannot stop container" >&2; exit "${D_STOP_RC:-0}" ;;
    "rm -f "*|"create "*) exit 0 ;;
    "cp "*) set -- $a; cp "$2/config.json" "$D_CFG"; exit 0 ;;
    "inspect -f {{.State.Running}} aidc-claude-broker")
        [ "${D_INSPECT_DOWN:-}" = 1 ] && { echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock" >&2; exit 1; }
        [ -e "$D_LOG.started" ] && { echo true; exit 0; }
        case "${D_BROKER:-absent}" in
            running) echo true ;; stopped) echo false ;;
            *) echo "Error: No such object: aidc-claude-broker" >&2; exit 1 ;;
        esac; exit 0 ;;
    "inspect -f {{range .Mounts}}"*) [ "${D_GITMOUNT:-}" = 1 ] && echo "aidc-git-home|/home/git aidc-claude-config|/home/git/.claude "; exit 0 ;;
    "exec aidc-claude-broker claude-broker list"*) echo "* work  switch at 90%"; exit "${D_EXEC_RC:-0}" ;;
    "exec aidc-claude-broker claude-broker "*) exit "${D_EXEC_RC:-0}" ;;
    "exec -it "*) exit 0 ;;
    "logs "*) echo "a log line"; exit 0 ;;
    "version -f {{.Server.Version}}") echo "${D_ENGINE:-29.8.0}"; exit 0 ;;
    "run --rm --network host "*"cat aidc/broker:"*" /proc/net/route")
        [ "${D_ROUTES_RC:-0}" = 0 ] || { echo "Error: cannot run" >&2; exit 1; }
        printf 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'
        printf 'eth0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n'
        printf 'docker0\t000011AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n'
        printf '%b' "${D_ROUTES:-}"; exit 0 ;;
    "run --rm "*) echo seeded; exit 0 ;;
esac
echo "docker stub: unexpected: $a" >&2
exit 1
STUB_DOCKER_BROKER_q8
chmod +x "$SCRATCH/bin/docker"

# kubectl answers nothing either: the cases that pick the kubernetes backend print its help only.
printf '#!/bin/sh\necho "kubectl stub: no cluster here" >&2\nexit 1\n' > "$SCRATCH/bin/kubectl"; chmod +x "$SCRATCH/bin/kubectl"
unset KUBECONFIG
export HOME="$SCRATCH/home" PATH="$SCRATCH/bin:$PATH" AIDC_VERSION_TAG=vtest
export D_LOG="$SCRATCH/docker.log" D_CFG="$SCRATCH/copied-config.json"
unset XDG_STATE_HOME AIDC_MCP_STATE_HOST AIDC_HOST_HOME AIDC_MCP_MOUNTS AIDC_BACKEND_FLAG
# docker and kubectl first on PATH are the stubs above, or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
CFG="$HOME/.config/aidc/config.yaml"
run() { : > "$D_LOG"; rm -f "$D_LOG.started"; "$AIDC_ROOT/scripts/aidc" claude "$@" 2>&1 </dev/null; echo "exit=$?"; }
calls() { cat "$D_LOG"; }
line() { grep -F -- "$1" "$D_LOG" | head -n1; }

echo "=== which backend aidc claude talks to (aidc's one rule) ==="
# broker status names the backend it asked; the cluster's, with no cluster here, asks no docker.
printf 'kubernetes: {storage_class: s}\n' > "$CFG"
out=$(run broker status)
assert_has "a cluster that is not the default: Docker's broker" "claude-broker (docker, aidc-claude-broker)" "$out"
out=$(run broker status --on cluster)
assert_not_has "--on cluster: the cluster's" "claude-broker (docker" "$out"
assert_eq "...asking no docker" "" "$(calls)"
printf 'connection: cluster\nkubernetes: {storage_class: s}\n' > "$CFG"
out=$(run broker status --on local)
assert_has "--on local wins over the config" "claude-broker (docker, aidc-claude-broker)" "$out"
out=$(run broker status)
assert_not_has "the config's default connection otherwise" "claude-broker (docker" "$out"
assert_eq "...asking no docker" "" "$(calls)"
: > "$CFG"

echo "=== one front end: the help is the same on both backends ==="
printf 'kubernetes: {storage_class: s}\n' > "$CFG"
dk_help=$(run help) k8s_help=$(run help --on cluster)
assert_eq "aidc claude help reads the same on Docker and on Kubernetes" "$dk_help" "$k8s_help"
assert_has "...naming both brokers" "on Docker the container aidc-claude-broker, on Kubernetes a pod in your namespace" "$dk_help"
assert_has "...and saying account list shows each number's source and age" "usage seen (with its source and age)" "$k8s_help"
: > "$CFG"

echo "=== with no broker ==="
out=$(run account list)
assert_has "account list says how to start one" "aidc claude account add <name> starts it" "$out"
assert_has "...exit 0" "exit=0" "$out"
out=$(run account use work)
assert_has "account use refuses, saying how" "aidc claude broker start" "$out"
assert_not_has "...asking the broker nothing" "exec" "$(calls)"
out=$(D_DOWN=1 run account add work)
assert_has "a docker that does not answer stops add" "docker daemon not reachable" "$out"
assert_not_has "...starting nothing" "create --name" "$(calls)"
out=$(run broker status)
assert_has "broker status says it is not running" "claude-broker (docker, aidc-claude-broker): NOT RUNNING" "$out"

echo "=== --help on every verb is help, never an account name ==="
for v in "account use" "account remove" "account add" "account list" "broker start" "broker stop" "broker logs"; do
    # shellcheck disable=SC2086  # the verb's two words
    out=$(D_BROKER=running run $v --help)
    assert_has "aidc claude ${v} --help prints the help" "account use <name>" "$out"
    assert_not_has "...and runs nothing in the broker" "claude-broker" "$(calls)"
done

echo "=== without yq the broker starts on its defaults, but never drops a hard limit without a word ==="
for key in stop_at '"stop_at"'; do
    printf 'claude_accounts:\n  - {name: work, %s: 80}\n' "$key" > "$CFG"
    out=$(AIDC_NO_YQ=1 run account add work)
    assert_has "${key}, which it cannot read: refused, naming what is missing" "reading it needs yq" "$out"
done
printf 'claude_accounts:\n  - {name: work, switch_at: 80}   # no stop_at\n' > "$CFG"
out=$(AIDC_NO_YQ=1 run account add work)
assert_has "none set: it starts as before" "exit=0" "$out"
: > "$CFG"

echo "=== account add starts the broker, then Claude's own login in it ==="
if command -v yq >/dev/null 2>&1; then
    printf 'claude_accounts:\n  - {name: work}\n  - {name: personal, stop_at: 80%%}\n' > "$CFG"
    out=$(run account add work)
    assert_has "a hard limit that cannot be read is refused, naming the account" "the stop_at of personal is not a whole number from 1 to 100" "$out"
    assert_not_has "...and no broker is made without it" "create --name aidc-claude-broker" "$(calls)"
    printf 'claude_accounts:\n  - {name: work, switch_at: 80, stop_at: 85}\n  - {name: personal}\nclaude_account_switch: wait\n' > "$CFG"
fi
out=$(run account add work)
assert_has "it succeeds" "exit=0" "$out"
for v in aidc-claude-accounts aidc-claude-config; do
    assert_has "the volume ${v} is made when missing" "volume create --label aidc.claude=volume ${v}" "$(calls)"
done
seed=$(line 'run --rm')
assert_has "the volumes' step runs as root with no network and a chown's capabilities only" \
    "run --rm --network none --user 0:0 --cap-drop ALL --cap-add CHOWN --cap-add FOWNER --security-opt no-new-privileges" "$seed"
assert_has "...giving both to the broker's user, closed to others" "chown 1000:1000 /accounts /config && chmod 0700 /accounts /config" "$(calls)"
mk=$(line 'create --name aidc-claude-broker')
assert_has "the broker is its own container, on its own network, resolving through Quad9" \
    "--network aidc-claude-broker-net --dns 9.9.9.9 --dns 149.112.112.112" "$mk"
assert_has "with no capability and no privilege gain" "--cap-drop ALL --security-opt no-new-privileges" "$mk"
for bad in --privileged "-p " --publish docker.sock "--network host" --cap-add "aidc-git" "/home/" ".config/aidc"; do
    assert_not_has "...and nothing like ${bad}" "$bad" "$mk"
done
assert_has "the accounts' volume is its alone, at the cluster's path" "-v aidc-claude-accounts:/var/lib/claude-broker" "$mk"
assert_has "the sessions' folders' volume whole" "-v aidc-claude-config:/var/aidc/claude-config" "$mk"
assert_has "the program is told where they are, as in a cluster" \
    "-e BROKER_HOME=/var/lib/claude-broker -e BROKER_ACCESS=/var/aidc/claude-config -e BROKER_CONFIG=/etc/claude-broker/config.json" "$mk"
assert_has "the image is the cluster's broker image, at this version" "aidc/broker:$(tr -d '[:space:]' < "$AIDC_ROOT/VERSION")" "$mk"
assert_has "it comes back after a reboot until stopped" "--restart unless-stopped" "$mk"
assert_has "its settings are copied in before it starts" "cp " "$(calls)"
if command -v yq >/dev/null 2>&1; then
    assert_eq "the settings are the user's claude_accounts and claude_account_switch" \
        '{"accounts":[{"name":"work","switch_at":80,"stop_at":85},{"name":"personal","switch_at":90}],"switch":"wait"}' "$(jq -c . "$D_CFG")"
else
    echo "  SKIP: yq not installed (settings)"
fi
assert_has "then Claude's own login runs in it, on this terminal" "exec -it -e TERM=" "$(line 'claude-broker login work')"
: > "$CFG"

echo "=== the broker's network: a fixed subnet, never one of Docker's pools ==="
out=$(run broker start)
assert_has "broker start succeeds" "exit=0" "$out"
assert_has "the network is made on the default subnet, inside 172.16.0.0/12, labelled" \
    "network create --label aidc.claude=network --subnet 172.29.254.0/24 aidc-claude-broker-net" "$(calls)"
out=$(D_NET_SUBNET=172.29.254.0/24 run broker start)
assert_not_has "a network already on that subnet is kept" "network rm" "$(calls)"
assert_not_has "...and not made again" "network create" "$(calls)"
out=$(D_NET_SUBNET=192.168.16.0/20 run broker start)
assert_has "a network on a pool Docker picked is made again" "exit=0" "$out"
assert_has "...saying so" "is on 192.168.16.0/20, not 172.29.254.0/24 (claude_broker_subnet); making it again" "$out"
order=$(grep -E '^(rm -f aidc-claude-broker|network rm aidc-claude-broker-net|network create |create --name aidc-claude-broker)' "$D_LOG" | cut -d' ' -f1-3 | paste -sd'|' -)
assert_eq "...the container removed, the network removed, made on the subnet, then the container made" \
    "rm -f aidc-claude-broker|network rm aidc-claude-broker-net|network create --label|rm -f aidc-claude-broker|create --name aidc-claude-broker" "$order"
out=$(D_NET_SUBNET=" " run broker start)
assert_has "a network with no IPv4 subnet is moved too, said plainly" "is on no IPv4 subnet, not 172.29.254.0/24" "$out"
out=$(D_NET_SUBNET=192.168.16.0/20 D_NETRM_RC=1 run broker start)
assert_has "a network that cannot be removed stops the start" "could not remove the network aidc-claude-broker-net to put it on 172.29.254.0/24" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_not_has "...making nothing" "create --name" "$(calls)"
out=$(D_OTHER_NETS="aidc-s1_net=172.29.0.0/16 other=172.20.0.0/16" run broker start)
assert_has "a subnet another Docker network holds is refused, naming the setting and that network" \
    "the broker's subnet 172.29.254.0/24 (claude_broker_subnet in your aidc config) overlaps the Docker network aidc-s1_net (172.29.0.0/16)" "$out"
assert_not_has "...and only that one" "other (" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_not_has "...never falling back on Docker's pools" "network create" "$(calls)"
assert_not_has "...nor making the broker" "create --name" "$(calls)"
assert_has "the routes are read on the machine Docker runs on, by a container with no capability" \
    "run --rm --network host --cap-drop ALL --security-opt no-new-privileges --entrypoint cat aidc/broker:" "$(calls)"
# 10.23.23.0/24 and 172.29.0.0/16 (little-endian, as the kernel writes them)
routes='zt0\t0017170A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\nwg0\t00001DAC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n'
out=$(D_ROUTES="$routes" run broker start)
assert_has "a subnet a route of Docker's machine covers (its LAN, a VPN) is refused, naming the route" \
    "overlaps the route 172.29.0.0/16 on wg0" "$out"
assert_not_has "...not a route elsewhere" "10.23.23.0" "$out"
assert_not_has "...nor Docker's default route or its own bridges" "on eth0" "$out"
assert_not_has "...making nothing" "network create" "$(calls)"
out=$(D_NET_SUBNET=192.168.16.0/20 D_ROUTES="$routes" run broker start)
assert_has "a network to be moved onto a taken subnet is refused before anything is removed" "overlaps the route 172.29.0.0/16 on wg0" "$out"
assert_not_has "...the old network kept" "network rm" "$(calls)"
assert_not_has "...and the broker's container" "rm -f aidc-claude-broker" "$(calls)"
out=$(D_ROUTES_RC=1 run broker start)
assert_has "routes that cannot be read are said" "could not read the routes of the machine Docker runs on; ranges are checked against Docker's networks only" "$out"
assert_has "...and the start goes on" "exit=0" "$out"
out=$(D_NET_CREATE_ERR="Error response from daemon: something else" run broker start)
assert_has "any other create failure is said with docker's words and the setting" \
    "could not create the network aidc-claude-broker-net on 172.29.254.0/24 (claude_broker_subnet in your aidc config): Error response from daemon: something else" "$out"
printf 'claude_broker_subnet: 172.30.7.0/24\n' > "$CFG"
out=$(D_NET_SUBNET=172.29.254.0/24 run broker start)
assert_has "claude_broker_subnet chooses the subnet; a network on the old one is made again" \
    "network create --label aidc.claude=network --subnet 172.30.7.0/24 aidc-claude-broker-net" "$(calls)"
for bad in 172.30.7.0 172.30.7.0/33 172.30.7.0/31 10.0.0.0/7 172.30.300.0/24 fd00::/64 "172.30.7.0/24x" 172.030.7.0/24 172.30.7.0/024; do
    printf 'claude_broker_subnet: "%s"\n' "$bad" > "$CFG"
    out=$(run broker start)
    assert_has "claude_broker_subnet ${bad} is refused, saying so" "claude_broker_subnet: ${bad} is not an IPv4 network in CIDR form" "$out"
    assert_eq "...before anything is made (docker is only asked whether it answers)" "info" "$(calls)"
done
printf 'claude_broker_subnet: 172.30.7.5/24\n' > "$CFG"
out=$(run broker start)
assert_has "a host address is refused, naming the network meant" "claude_broker_subnet: 172.30.7.5/24 is not a network's own address; did you mean 172.30.7.0/24?" "$out"
: > "$CFG"

echo "=== with the broker running ==="
out=$(D_BROKER=running run account use work)
assert_has "account use reaches the broker" "exec aidc-claude-broker claude-broker use work" "$(calls)"
out=$(D_BROKER=running run account use work s1)
assert_has "account use <name> <session>: that session alone, on to the broker" "exec aidc-claude-broker claude-broker use work s1" "$(calls)"
out=$(D_BROKER=running run account use work s1 extra)
assert_has "...one session at a time" "usage: aidc claude account use <name> [<session>]" "$out"
out=$(D_BROKER=running run account remove work)
assert_has "account remove too" "exec aidc-claude-broker claude-broker remove work" "$(calls)"
out=$(D_BROKER=running run account list --json)
assert_has "account list passes --json on" "exec aidc-claude-broker claude-broker list --json" "$(calls)"
out=$(D_BROKER=running run broker status)
assert_has "broker status: running, with the accounts" "claude-broker (docker, aidc-claude-broker): RUNNING" "$out"
assert_has "...the list indented" "  * work" "$out"
out=$(D_BROKER=running run broker stop)
assert_has "broker stop stops the container (volumes and container kept)" "stop aidc-claude-broker" "$(calls)"
assert_not_has "...removing nothing" "volume rm" "$(calls)"
assert_has "...and exits 0" "exit=0" "$out"
out=$(D_BROKER=stopped run broker stop)
assert_has "broker stop of a stopped broker succeeds" "exit=0" "$out"
assert_not_has "...stopping nothing" "stop aidc-claude-broker" "$(calls)"
out=$(D_BROKER=absent run broker stop)
assert_has "broker stop with no broker at all succeeds" "exit=0" "$out"
out=$(D_BROKER=running D_STOP_RC=1 run broker stop)
assert_has "a refused docker stop fails broker stop" "exit=1" "$out"
assert_has "...saying docker could not stop it" "docker could not stop the Claude account broker (aidc-claude-broker)" "$out"
out=$(D_INSPECT_DOWN=1 run broker stop)
assert_has "a docker that does not answer about the broker fails broker stop, never says it stopped" "exit=1" "$out"
assert_has "...saying whether it runs cannot be told" "cannot tell whether the Claude account broker runs, so it was not stopped: docker did not answer" "$out"
assert_not_has "...and trying no stop" "stop aidc-claude-broker" "$(calls)"
out=$(D_DOWN=1 run broker stop)
assert_has "a docker daemon that does not answer at all fails broker stop" "exit=1" "$out"
stop_direct() {
    ( AIDC_SCRIPTS="$AIDC_ROOT/scripts"
      # shellcheck source=../../scripts/docker/broker.sh
      . "$AIDC_ROOT/scripts/docker/broker.sh"
      dk_broker_stop 2>&1; echo "rc=$?" )
}
out=$(D_DOWN=1 stop_direct)
assert_has "dk_broker_stop itself returns 1 when docker does not answer" "rc=1" "$out"
assert_has "...saying why" "docker did not answer: Cannot connect to the Docker daemon" "$out"
assert_eq "dk_broker_stop of an absent broker returns 0" "rc=0" "$(D_BROKER=absent stop_direct)"
out=$(D_BROKER=running run broker logs --follow)
assert_has "broker logs --follow follows its log" "logs -f aidc-claude-broker" "$(calls)"
out=$(D_DOWN=1 run account list)
assert_has "a docker that does not answer is said, never 'not running'" "docker daemon not reachable" "$out"

echo "=== a new session: the broker's folder when it runs, today's way otherwise ==="
ready() {
    ( : > "$D_LOG"; rm -f "$D_LOG.started"
      AIDC_SCRIPTS="$AIDC_ROOT/scripts"
      # shellcheck source=../../scripts/docker/broker.sh
      . "$AIDC_ROOT/scripts/docker/broker.sh"
      dk_claude_session_ready s1 2>"$SCRATCH/ready.err"
      printf '%s|%s|%s|%s|%s|%s\n' "$DK_CLAUDE_VIA" "$CLAUDE_BROKER" "$CLAUDE_CONFIG_MOUNT" "$(printf '%s' "$CLAUDE_CONFIG_VOLUME_DECL" | paste -sd'~' -)" \
          "$AUDIT_CLAUDE_CONFIG_MOUNT" "$AUDIT_CLAUDE_PROJECTS" )
}
got=$(D_BROKER=running ready)
assert_eq "with the broker running, the session uses it" "broker|1" "$(printf '%s' "$got" | cut -d'|' -f1-2)"
assert_has "its folder is readied and given the active account's credentials before it starts" \
    "exec aidc-claude-broker claude-broker session s1" "$(calls)"
assert_has "its Claude config dir is its own folder of the volume, at the path CLAUDE_CONFIG_DIR names" \
    "{type: volume, source: claude-config, target: /home/vscode/.claude, volume: {subpath: s1}}" "$got"
assert_has "the volume is declared external (aidc kill never removes it with the session)" \
    "  claude-config:~    name: aidc-claude-config~    external: true" "$got"
assert_has "the audit sidecar mounts the same folder, read-only, at a path of its own" \
    "{type: volume, source: claude-config, target: /var/aidc/claude-config, read_only: true, volume: {subpath: s1}}" "$got"
assert_eq "...and reads the conversations from its projects/ (where this session's Claude writes them)" \
    "/var/aidc/claude-config/projects" "$(printf '%s' "$got" | cut -d'|' -f6)"
assert_eq "with none running, today's way (its own login, or the token)" "none|||||" "$(D_BROKER=absent ready)"
assert_eq "...stopped too" "none|||||" "$(D_BROKER=stopped ready)"
assert_eq "a broker that does not answer for it leaves it on today's way (no folder to mount)" "none|||||" "$(D_BROKER=running D_EXEC_RC=1 ready)"
assert_has "...saying so" "did not answer for s1" "$(cat "$SCRATCH/ready.err")"
assert_eq "a docker that does not answer: today's way" "none|||||" "$(D_DOWN=1 ready)"
assert_eq "an engine older than 26 (no volume subpath) leaves it on today's way" "none|||||" "$(D_BROKER=running D_ENGINE=25.0.3 ready)"
assert_has "...saying why" "needs 26 or later" "$(cat "$SCRATCH/ready.err")"
assert_not_has "...without making its folder" "claude-broker session" "$(calls)"

cleanup() {
    ( : > "$D_LOG"; rm -f "$D_LOG.started"
      AIDC_SCRIPTS="$AIDC_ROOT/scripts"
      # shellcheck source=../../scripts/docker/broker.sh
      . "$AIDC_ROOT/scripts/docker/broker.sh"
      DK_CLAUDE_VIA="$1"
      dk_claude_create_cleanup s1 "$2" "$3" 2>/dev/null )
}
D_VOLS=aidc-claude-config D_BROKER=running cleanup broker 1 0
assert_has "a create that failed before compose started forgets the folder the broker made" "claude-broker forget s1" "$(calls)"
D_VOLS=aidc-claude-config D_BROKER=running cleanup broker 1 1
assert_eq "...not once compose was asked (its containers may hold it: aidc kill's)" "" "$(calls)"
D_VOLS=aidc-claude-config D_BROKER=running cleanup broker 0 1
assert_eq "...nor a create that succeeded" "" "$(calls)"
D_VOLS=aidc-claude-config D_BROKER=running cleanup none 1 0
assert_eq "...nor a session the broker does not manage" "" "$(calls)"
assert_has "aidc create sets the trap after readying, and marks compose started before asking it" \
    "trap 'dk_claude_create_cleanup \"\$NAME\" \"\$?\" \"\$AIDC_COMPOSE_STARTED\"' EXIT" "$(cat "$AIDC_ROOT/scripts/cmd-create.sh")"
assert_eq "...in that order" "yes" "$(awk '/^trap .dk_claude_create_cleanup/{t=NR} /^AIDC_COMPOSE_STARTED=1/{c=NR} /compose -p "\$PROJECT" -f "\$COMPOSE_OUT" up -d/{u=NR} END{print (t && c && u && t < c && c < u) ? "yes" : "no"}' "$AIDC_ROOT/scripts/cmd-create.sh")"

if command -v yq >/dev/null 2>&1; then
    render() {
        env SESSION=s1 PROFILE=multi REPO_PATH=/r WORKSPACE_PATH=/r AUDIT_DIR=/a HOST_CLAUDE_PROJECT_DIR=/p \
            ENCODED_REPO=-r AIDC_VERSION_TAG=v0 "$@" bash "$AIDC_ROOT/proxy/compose-render.sh" < "$AIDC_ROOT/proxy/compose.yaml.template"
    }
    # The compose pieces exactly as dk_claude_session_ready sets them with the broker running.
    pieces() {
        ( : > "$D_LOG"; rm -f "$D_LOG.started"
          AIDC_SCRIPTS="$AIDC_ROOT/scripts"
          # shellcheck source=../../scripts/docker/broker.sh
          . "$AIDC_ROOT/scripts/docker/broker.sh"
          D_BROKER=running dk_claude_session_ready s1 2>/dev/null
          printf '%s\0' "CLAUDE_BROKER=$CLAUDE_BROKER" "CLAUDE_CONFIG_MOUNT=$CLAUDE_CONFIG_MOUNT" \
              "CLAUDE_CONFIG_VOLUME_DECL=$CLAUDE_CONFIG_VOLUME_DECL" \
              "AUDIT_CLAUDE_CONFIG_MOUNT=$AUDIT_CLAUDE_CONFIG_MOUNT" "AUDIT_CLAUDE_PROJECTS=$AUDIT_CLAUDE_PROJECTS" )
    }
    mapfile -d '' broker_env < <(pieces)
    y=$(render "${broker_env[@]}")
    assert_eq "compose: the dev container mounts the session's folder at /home/vscode/.claude" "claude-config /home/vscode/.claude s1" \
        "$(printf '%s' "$y" | yq '.services.dev.volumes[] | select(type == "!!map") | .source + " " + .target + " " + .volume.subpath')"
    assert_eq "...over dev-home, which stays the home" "1" "$(printf '%s' "$y" | yq '[.services.dev.volumes[] | select(. == "dev-home:/home/vscode:rw")] | length')"
    assert_eq "...from the external volume" "aidc-claude-config true" "$(printf '%s' "$y" | yq '.volumes["claude-config"] | .name + " " + (.external | tostring)')"
    assert_eq "...and tells the entrypoint the broker manages it" "1" "$(printf '%s' "$y" | yq '.services.dev.environment.AIDC_CLAUDE_BROKER')"
    assert_eq "the audit sidecar mounts the same folder read-only at /var/aidc/claude-config" "claude-config /var/aidc/claude-config s1 true" \
        "$(printf '%s' "$y" | yq '.services.audit.volumes[] | select(type == "!!map") | .source + " " + .target + " " + .volume.subpath + " " + (.read_only | tostring)')"
    assert_eq "...and takes the conversations from its projects/, not dev-home's" "/var/aidc/claude-config/projects" \
        "$(printf '%s' "$y" | yq '.services.audit.environment.AIDC_AUDIT_CLAUDE_PROJECTS')"
    assert_eq "...dev-home stays mounted for the shell history" "1" "$(printf '%s' "$y" | yq '[.services.audit.volumes[] | select(. == "dev-home:/var/aidc/dev-home:ro")] | length')"
    assert_eq "no other service mounts it" "0" "$(printf '%s' "$y" | yq '[.services | to_entries[] | select(.key != "dev" and .key != "audit") | .value.volumes[]? | select(type == "!!map")] | length')"
    y=$(render)
    assert_eq "without the broker: the audit sidecar mounts no folder and reads dev-home's .claude/projects" \
        "0|/var/aidc/dev-home/.claude/projects" \
        "$(printf '%s' "$y" | yq '[.services.audit.volumes[] | select(type == "!!map")] | length')|$(printf '%s' "$y" | yq '.services.audit.environment.AIDC_AUDIT_CLAUDE_PROJECTS')"
    assert_eq "without the broker: no folder, no volume, AIDC_CLAUDE_BROKER empty" "0|null|" \
        "$(printf '%s' "$y" | yq '[.services.dev.volumes[] | select(type == "!!map")] | length')|$(printf '%s' "$y" | yq '.volumes["claude-config"]')|$(printf '%s' "$y" | yq '.services.dev.environment.AIDC_CLAUDE_BROKER')"
else
    echo "  SKIP: yq not installed (compose rendering)"
fi
cr=$(cat "$AIDC_ROOT/scripts/cmd-create.sh")
assert_has "aidc create asks the broker before choosing a way in" 'dk_claude_session_ready "$NAME"' "$cr"
assert_has "...and hands no long-lived token on to a session the broker manages (it would override its credentials)" \
    'if [ "$DK_CLAUDE_VIA" = broker ]; then
    if [ -f "$AIDC_CLAUDE_TOKEN_FILE" ]; then
        info "auth: your long-lived token is not handed on' "$cr"

echo "=== aidc kill forgets the session's folder ==="
forget() {
    ( : > "$D_LOG"; rm -f "$D_LOG.started"
      AIDC_SCRIPTS="$AIDC_ROOT/scripts"
      # shellcheck source=../../scripts/docker/broker.sh
      . "$AIDC_ROOT/scripts/docker/broker.sh"
      dk_claude_session_forget s1 2>/dev/null; echo "rc=$?" )
}
out=$(forget)
assert_eq "with no broker volume, nothing is asked past it" "volume inspect aidc-claude-config" "$(calls)"
out=$(D_VOLS=aidc-claude-config D_BROKER=running forget)
assert_has "a running broker forgets it, under its lock" "exec aidc-claude-broker claude-broker forget s1" "$(calls)"
assert_not_has "...nothing else needed" "run --rm" "$(calls)"
out=$(D_VOLS=aidc-claude-config D_BROKER=absent forget)
rm_line=$(line 'run --rm')
assert_has "with none running, a one-shot root container with no network removes it" \
    "run --rm --network none --user 0:0 --cap-drop ALL --cap-add DAC_OVERRIDE --security-opt no-new-privileges -v aidc-claude-config:/config" "$rm_line"
assert_has "...that folder only" "--entrypoint /bin/rm aidc/broker:vtest -rf -- /config/s1" "$rm_line"
out=$(D_VOLS=aidc-claude-config D_BROKER=running D_EXEC_RC=1 forget)
assert_has "what the broker cannot remove, the one-shot does" "-rf -- /config/s1" "$(calls)"
assert_has "a failure never fails the kill" "rc=0" "$out"
kl=$(cat "$AIDC_ROOT/scripts/cmd-kill.sh")
assert_has "aidc kill calls it" 'dk_claude_session_forget "$NAME"' "$kl"

echo "=== the git agent ==="
uses() {
    ( AIDC_SCRIPTS="$AIDC_ROOT/scripts"
      # shellcheck source=../../scripts/docker/broker.sh
      . "$AIDC_ROOT/scripts/docker/broker.sh"
      dk_git_uses_broker && echo yes || echo no )
}
assert_eq "it moves to the broker when the broker runs" "yes" "$(D_BROKER=running uses)"
assert_eq "it stays moved while the broker is stopped (its history is in its folder)" "yes" "$(D_BROKER=stopped D_GITMOUNT=1 uses)"
assert_eq "it keeps its home's Claude otherwise" "no" "$(D_BROKER=absent uses)"
assert_eq "...and on an engine older than 26" "no" "$(D_BROKER=running D_ENGINE=24.0.7 uses)"
ready_git() {
    ( : > "$D_LOG"; rm -f "$D_LOG.started"
      AIDC_SCRIPTS="$AIDC_ROOT/scripts"
      # shellcheck source=../../scripts/docker/broker.sh
      . "$AIDC_SCRIPTS/docker/broker.sh"
      dk_git_claude_ready 2>/dev/null; echo "rc=$?" )
}
out=$(D_BROKER=running ready_git)
assert_has "its folder is made as root with no network, given to the agent with the broker's group, 0770" \
    "chown 2000:1000 \"\$d\" && chmod 0770 \"\$d\"" "$(calls)"
assert_has "...filled once as the agent, with no capabilities, from its home's Claude config (read-only)" \
    "run --rm --network none --user 2000:2000 --cap-drop ALL --security-opt no-new-privileges -v aidc-git-home:/seed:ro --mount type=volume,src=aidc-claude-config,dst=/claude-config-own,volume-subpath=git" "$(calls)"
assert_has "...its history included, once" ".aidc-seeded" "$(calls)"
# Run the fill for real (GNU tar, as the gitctl image's) on scratch folders: the 0770 the root
# step gave the folder survives, or the broker (group 1000) cannot write the agent's credentials
# ("mktemp: Permission denied") until the next aidc git start; a home's .claude is 0755.
sd="$SCRATCH/seedrun"; mkdir -p "$sd/seed/.claude" "$sd/own"; chmod 0755 "$sd/seed/.claude"; chmod 0770 "$sd/own"
: > "$sd/seed/.claude/history.jsonl"
( AIDC_SCRIPTS="$AIDC_ROOT/scripts"
  # shellcheck source=../../scripts/docker/broker.sh
  . "$AIDC_SCRIPTS/docker/broker.sh"
  sh -c "$(printf '%s' "$DK_GIT_CLAUDE_SEED_SCRIPT" | sed -e "s#/claude-config-own#$sd/own#g" -e "s#/seed/#$sd/seed/#g")" ) >/dev/null 2>&1
# shellcheck source=lib/linux-only.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/linux-only.sh"
if linux_only "the fill run for real (GNU tar on another system changes the folder's mode)"; then
assert_eq "...and filling it keeps the folder 0770, its history copied" "770 yes" \
    "$(stat -c %a "$sd/own") $([ -e "$sd/own/history.jsonl" ] && echo yes || echo no)"
fi
assert_has "...then the broker writes its credentials" "exec aidc-claude-broker claude-broker session git" "$(calls)"
lib=$(cat "$AIDC_ROOT/scripts/docker/lib.sh")
assert_has "the git container mounts that folder as its Claude config dir" \
    'claude=(--mount "type=volume,src=${DK_CLAUDE_CONFIG_VOLUME},dst=/home/git/.claude,volume-subpath=${DK_BROKER_GIT_FOLDER}")' "$lib"
assert_has "...and is handed no long-lived token then" 'if dk_git_uses_broker; then' "$lib"

echo ""
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
