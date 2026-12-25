#!/usr/bin/env bash
# Unit tests for `aidc create` (Docker) --cpu, --memory, --cpu-limit, --memory-limit and --gpu:
# the kubernetes backend's flags with its meaning, on the dev service's compose deploy.resources
# (requests are reservations, limits limits, --gpu one NVIDIA device request), the quantities
# checked as the cluster checks them (lib/quantity.sh) before anything is made. Without the flags
# the session is as before them: no deploy block at all.
#
# Runs the whole create through the CLI: docker is a PATH stub that answers as a host with the
# images built and a session coming up healthy and ready, and keeps the compose file `compose up`
# was given. kubectl is a stub that fails. HOME is a scratch folder.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/docker-create-size-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/home/code/proj"

for t in yq jq envsubst; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done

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

# docker stub: logs each call to $D_LOG; `compose ... -f <file> up` copies <file> to $D_COMPOSE.
# `info --format {{.NCPU}}` answers $D_NCPU (32 unless a test says). No session exists, every image and volume does, squid is healthy and the dev container ready.
cat > "$SCRATCH/bin/docker" <<'STUB_C01_DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
a="$*"
case "$a" in
    "info --format {{.NCPU}}") echo "${D_NCPU:-32}"; exit 0 ;;
    info*) exit 0 ;;
    "ps "*) exit 0 ;;
    "inspect aidc-"*"-dev"|"network inspect "*) exit 1 ;;
    "image inspect "*|"volume inspect "*) exit 0 ;;
    "inspect --format {{.State.Health.Status}} "*) echo healthy; exit 0 ;;
    "inspect aidc-demo-squid --format {{range .Config.Env}}{{println .}}{{end}}") echo AIDC_SQUID_SELF_RESOLVER=1; exit 0 ;;
    "logs "*) echo '[aidc-user-main] ready (tmux running, sleeping forever)'; exit 0 ;;
    "compose version"*) echo "Docker Compose version v2.40.0"; exit 0 ;;
    compose*" up "*|compose*" up")
        prev=""; for w in "$@"; do [ "$prev" = -f ] && cp "$w" "$D_COMPOSE"; prev="$w"; done; exit 0 ;;
esac
exit 0
STUB_C01_DOCKER
chmod +x "$SCRATCH/bin/docker"

export HOME="$SCRATCH/home" XDG_STATE_HOME="$SCRATCH/home/.local/state" TMPDIR="$SCRATCH/tmp"
export D_LOG="$SCRATCH/docker.log" D_COMPOSE="$SCRATCH/compose.yaml"
mkdir -p "$TMPDIR"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
# The scratchpad bridge would claim a folder under the real /tmp: off. The audit dir in scratch.
cat > "$HOME/.config/aidc/config.yaml" <<CFG_C01_SIZE
audit_dir: ${SCRATCH}/audit
share_scratchpad: false
taint_response: log
CFG_C01_SIZE

run() {
    : > "$D_LOG"; rm -f "$D_COMPOSE"
    (cd "$HOME/code/proj" && "$AIDC_ROOT/scripts/aidc" create demo --backend docker "$@" 2>&1 </dev/null)
    echo "exit=$?"
}
dev() { yq -o=json -I=0 ".services.dev${1}" "$D_COMPOSE"; }

echo "=== no size flags: the session is as before them ==="
out=$(run)
assert_has "the create completes" "Session 'demo' created." "$out"
assert_eq "the dev service has no deploy block" "null" "$(dev '.deploy')"
assert_not_has "...and nothing is said of a size" "  size:" "$out"
assert_eq "...nor of a GPU" "0" "$(grep -c 'nvidia' "$D_COMPOSE")"
# The template with and without its size line renders the same document when no size is given.
render() {
    env AIDC_VERSION_TAG=v0 SESSION=s PROFILE=multi REPO_PATH=/r WORKSPACE_PATH=/r AUDIT_DIR=/a \
        HOST_CLAUDE_PROJECT_DIR=/h ENCODED_REPO=-r bash "$AIDC_ROOT/proxy/compose-render.sh" | yq -o=json -I=0 .
}
assert_eq "the template's size line renders to nothing without the flags" \
    "$(grep -v 'DEV_RESOURCES_BLOCK' "$AIDC_ROOT/proxy/compose.yaml.template" | render)" \
    "$(render < "$AIDC_ROOT/proxy/compose.yaml.template")"

echo "=== a repo's config cannot add to the compose file (SEC-11) ==="
mkdir -p "$HOME/code/proj/.aidc"
for key in claude_mode claude_resume profile; do
    printf '%s: "multi\\"\\n    volumes: [\\"/:/host\\"]\\n    x-y: \\"z"\n' "$key" > "$HOME/code/proj/.aidc/config.yaml"
    out=$(run)
    assert_has "${key} with lines of its own: refused, naming it" "${key} holds a value it cannot have" "$out"
    assert_eq "...and nothing is made" "no" "$([ -e "$D_COMPOSE" ] && echo yes || echo no)"
done
printf 'claude_mode: plan\n' > "$HOME/code/proj/.aidc/config.yaml"
out=$(run); assert_eq "an ordinary value still applies" '"plan"' "$(dev '.environment.AIDC_CLAUDE_MODE')"
rm -rf "$HOME/code/proj/.aidc"

echo "=== the git name arrives, on macOS too ==="
# With macOS's wc, which pads its count: a check comparing it as text dropped every name there.
printf '#!/bin/sh\nprintf "%%8s\\n" "$(%s "$@")"\n' "$(command -v wc)" > "$SCRATCH/bin/wc"; chmod +x "$SCRATCH/bin/wc"
out=$(GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0="Zoë O'Neil" GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=z@example.com run)
rm -f "$SCRATCH/bin/wc"
assert_eq "as written" "\"Zoë O'Neil\"" "$(dev '.environment.AIDC_GIT_USER_NAME')"
assert_has "...and create says so" "git identity: Zoë O'Neil" "$out"

out=$(GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=Host GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=h@example.com run --git-name "Ann \"A\" O'Neil" --git-email=ann@example.com)
assert_eq "--git-name and --git-email go before the machine's own" "\"Ann \\\"A\\\" O'Neil\" \"ann@example.com\"" \
    "$(dev '.environment.AIDC_GIT_USER_NAME') $(dev '.environment.AIDC_GIT_USER_EMAIL')"
for bad in "--git-name=Ann" "--git-email=a@b" "--git-name=<> --git-email=a@b" "--git-name=Ann --git-email=nobody" "--git-name=Ann --git-email=a@b@c"; do
    # shellcheck disable=SC2086  # flags
    out=$(run $bad); assert_has "refused: ${bad}" "[aidc] error: --git-" "$out"
    assert_eq "...before anything is made" "no" "$([ -e "$D_COMPOSE" ] && echo yes || echo no)"
done

echo "=== --conversation: the conversation the session takes up first ==="
out=$(run)
assert_eq "without it none is named" "" "$(dev '.environment.AIDC_CLAUDE_CONVERSATION' | tr -d '"')"
out=$(run --conversation latest)
assert_has "latest with none of this repo here: refused" "no conversation of this repo" "$out"
assert_eq "...before anything is made" "no" "$([ -e "$D_COMPOSE" ] && echo yes || echo no)"
CONV_DIR="$HOME/.claude/projects/$(printf '%s' "$(cd "$HOME/code/proj" && pwd -P)" | LC_ALL=C sed 's/[^a-zA-Z0-9]/-/g')"
mkdir -p "$CONV_DIR"; printf '{"type":"user"}\n' > "$CONV_DIR/c-1.jsonl"
out=$(run --conversation latest)
assert_eq "latest: this machine's newest of the repo, with its size" "c-1:16" \
    "$(dev '.environment.AIDC_CLAUDE_CONVERSATION' | tr -d '"')"
out=$(run --conversation c-1 --no-resume)
assert_has "with --no-resume: refused" "say opposite things" "$out"
rm -rf "$CONV_DIR"

echo "=== the session's settings: this machine's, without aidc sync's hooks (its aidc is not there) ==="
printf '{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"aidc sync lease-hook"}]},{"hooks":[{"type":"command","command":"echo mine"}]}]}}' > "$HOME/.claude/settings.json"
rm -rf "$SCRATCH/audit"; run >/dev/null
assert_eq "the user's own hook and the rest are kept" '{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo mine"}]}]}}' \
    "$(find "$SCRATCH/audit" -name claude-settings-seed.json -exec jq -c . {} +)"
rm -f "$HOME/.claude/settings.json"

echo "=== a CPU request is a weight, a memory request a reservation, limits are limits ==="
out=$(run --cpu 2 --memory 8Gi --cpu-limit 16 --memory-limit=32Gi)
assert_has "the create completes" "Session 'demo' created." "$out"
assert_eq "--memory is the reservation" '{"memory":"8589934592"}' \
    "$(dev '.deploy.resources.reservations')"
assert_eq "--cpu 2 is the weight of two CPUs (Docker keeps no CPU reservation outside swarm)" "2048" \
    "$(dev '.cpu_shares')"
assert_eq "--cpu-limit and --memory-limit the limits" '{"cpus":"16","memory":"34359738368"}' \
    "$(dev '.deploy.resources.limits')"
assert_has "the size is said" "size: cpu 2, up to 16; memory 8Gi, up to 32Gi" "$out"
assert_eq "only the dev service is sized" "dev" \
    "$(yq '.services | to_entries | map(select(.value.deploy != null)) | .[].key' "$D_COMPOSE" | paste -sd, -)"
out=$(run --cpu=500m --memory 512Mi)
assert_eq "requests alone: the memory reservation, and no limit" \
    '{"resources":{"reservations":{"memory":"536870912"}}}' "$(dev '.deploy')"
assert_eq "...and half a CPU's weight" "512" "$(dev '.cpu_shares')"
out=$(run --cpu 1m)
assert_eq "a CPU request alone: only the weight, never below Docker's floor of 2" "2" "$(dev '.cpu_shares')"
assert_eq "...and no deploy block" "null" "$(dev '.deploy')"
out=$(run --cpu-limit 1.5)
assert_eq "a limit alone: a limit, and no reservation" '{"resources":{"limits":{"cpus":"1.5"}}}' "$(dev '.deploy')"
assert_eq "...and no weight" "null" "$(dev '.cpu_shares')"

echo "=== --gpu: one NVIDIA device request ==="
out=$(run --gpu)
assert_has "the create completes" "Session 'demo' created." "$out"
assert_eq "one nvidia device with the gpu capability" '[{"driver":"nvidia","count":1,"capabilities":["gpu"]}]' \
    "$(dev '.deploy.resources.reservations.devices')"
assert_has "...said, with what the host needs" "gpu: one (NVIDIA; the host needs the NVIDIA Container Toolkit)" "$out"
out=$(run --gpu --memory 1Gi)
assert_eq "beside a memory reservation" '{"memory":"1073741824","devices":[{"driver":"nvidia","count":1,"capabilities":["gpu"]}]}' \
    "$(dev '.deploy.resources.reservations')"

echo "=== refused before anything is made, as on the cluster ==="
for args in "--cpu 2x" "--memory 512K" "--memory 8m" "--cpu-limit 0" "--memory-limit lots"; do
    # shellcheck disable=SC2086  # the flag and its value, two words
    out=$(run $args)
    assert_has "${args}: refused as not a quantity, naming the flag" "${args} is not a quantity" "$out"
    assert_has "...and create stops" "exit=1" "$out"
    assert_eq "...before docker is asked anything" "" "$(cat "$D_LOG")"
done
out=$(run --cpu 4 --cpu-limit 2)
assert_has "a request above its limit is refused" "the cpu request (--cpu 4) is above its limit (--cpu-limit 2)" "$out"
assert_eq "...before docker is asked anything" "" "$(cat "$D_LOG")"
out=$(D_NCPU=8 run --cpu-limit 16)
assert_has "a CPU limit above the daemon's CPUs is refused, naming the flag and the bound" \
    "--cpu-limit 16 is above the 8 CPUs Docker has on this host" "$out"
assert_has "...and create stops" "exit=1" "$out"
assert_eq "...having asked docker only for its CPU count" "info --format {{.NCPU}}" "$(cat "$D_LOG")"
out=$(D_NCPU=8 run --cpu-limit 8)
assert_has "a CPU limit of all the daemon's CPUs is taken" "Session 'demo' created." "$out"
out=$(run --cpu-limit 5m)
assert_has "a CPU limit below 10m is refused, naming the flag and the bound" \
    "--cpu-limit 5m is below the least Docker takes (10m" "$out"
assert_has "...and create stops" "exit=1" "$out"
assert_eq "...before docker is asked anything" "" "$(cat "$D_LOG")"
out=$(run --cpu-limit 10m)
assert_eq "a CPU limit of 10m is taken, as compose's 0.01" '{"cpus":"0.01"}' "$(dev '.deploy.resources.limits')"
out=$(run --memory 2Gi --memory-limit 1Gi)
assert_has "the same for memory" "the memory request (--memory 2Gi) is above its limit (--memory-limit 1Gi)" "$out"
out=$(run --cpu)
assert_has "a flag with no value is refused" "--cpu needs a value" "$out"
out=$(run --memory --gpu)
assert_has "...and one followed by another flag" "--memory needs a value" "$out"
out=$(cd "$HOME/code/proj" && "$AIDC_ROOT/scripts/aidc" create --help --backend docker 2>&1)
assert_has "the help names the flags" "[--cpu N] [--memory Q] [--cpu-limit N] [--memory-limit Q] [--gpu]" "$out"
assert_has "...and says what a GPU needs on the host" "NVIDIA Container Toolkit" "$out"


echo "=== a declared relay to this machine, and squid's resolver ==="
# self.example.org is this machine (127.0.1.1 in /etc/hosts), which sends from 10.0.23.7 (getent and
# ip stubs, ahead of the rest of PATH for this run only).
mkdir -p "$SCRATCH/lo-bin"
printf '#!/bin/sh\n[ "$2" = self.example.org ] && echo "127.0.1.1 STREAM self.example.org"\n' > "$SCRATCH/lo-bin/getent"
printf '#!/bin/sh\ncase "$*" in "-4 route get "*) echo "$4 via 10.0.23.1 dev eth0 src 10.0.23.7 uid 1000" ;; esac\n' > "$SCRATCH/lo-bin/ip"
chmod +x "$SCRATCH/lo-bin/getent" "$SCRATCH/lo-bin/ip"
stub_uname_linux "$SCRATCH/lo-bin"
out=$(PATH="$SCRATCH/lo-bin:$PATH" run --egress-tcp self.example.org:443)
assert_has "a declared relay to a name for this machine (loopback in /etc/hosts): made, not refused" "exit=0" "$out"
assert_has "...to this machine's own address" "TCP:10.0.23.7:443" "$(yq -r '.services["egress-self-example-org"].command[0]' "$D_COMPOSE")"
assert_eq "squid runs its own resolver and resolves through it" "127.0.0.1|1|9.9.9.9 149.112.112.112|0|names:/var/aidc/names" \
    "$(yq -r '.services.squid | [.environment.AIDC_SQUID_RESOLVER, .environment.AIDC_SQUID_SELF_RESOLVER, .environment.AIDC_RESOLVER_UPSTREAM, .sysctls["net.ipv4.ip_unprivileged_port_start"], (.volumes[] | select(test("^names:")))] | join("|")' "$D_COMPOSE")"
assert_has "the session's relays are told to it once squid is up" "exec -i -u 0 aidc-demo-squid perl -e" "$(cat "$D_LOG")"
out=$(run --dns 10.0.0.53)
assert_eq "with the session's own DNS servers, the resolver passes other names to Docker's DNS (which holds them)" "127.0.0.11" \
    "$(yq -r '.services.squid.environment.AIDC_RESOLVER_UPSTREAM' "$D_COMPOSE")"

echo
echo "docker create size: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
