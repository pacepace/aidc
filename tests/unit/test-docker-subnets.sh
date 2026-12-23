#!/usr/bin/env bash
# Unit tests for the ranges of the networks aidc makes on Docker (scripts/docker/subnets.sh; owner
# ruling 2026-12-11): a /24 of docker_network_pool is free only when no Docker network, no route
# of the machine Docker runs on and not claude_broker_subnet overlaps it; the settings are checked;
# a network's identity is its aidc.instance label, else its id; and aidc upgrade's edit of a
# session's compose file (aidc_compose_set_subnets, scripts/lib/common.sh) gives both networks
# their ranges and the session network its identity.
#
# docker is a PATH stub, and the test refuses to run unless `docker` is that stub: nothing here may
# reach this machine's daemon. HOME holds the config.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/docker-subnets-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$2', got '$3')"; fi; }
assert_has() {
    case "$3" in *"$2"*) pass "$1" ;;
        *) fail "$1 (no '$2' in:"; printf '%s\n' "$3" | tail -12 | sed 's/^/      /'; echo "    )" ;; esac
}

# docker stub: logs each call to $D_LOG.
#   D_NETS="name=subnet[,subnet] ..."   the Docker networks (a name with no = has no subnet)
#   D_LABEL_<name with - as _>=x        that network's aidc.instance label
#   D_ROUTES='...'  more lines of the Docker host's /proc/net/route; D_ROUTES_RC=1 its read fails
cat > "$SCRATCH/bin/docker" <<'STUB_DOCKER_SUBNETS_k4'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
a="$*"
case "$a" in
    "network ls "*) for n in ${D_NETS:-}; do echo "${n%%=*}"; done; exit 0 ;;
    "network inspect -f {{with index .Labels"*)
        name=${a##* }; v="D_LABEL_$(printf '%s' "$name" | tr -- '-' '_')"
        for n in ${D_NETS:-}; do
            [ "${n%%=*}" = "$name" ] || continue
            if [ -n "${!v:-}" ]; then echo "${!v}"; else echo "id-of-${name}"; fi; exit 0
        done
        echo "Error: network ${name} not found" >&2; exit 1 ;;
    "network inspect "*)
        name=${a##* }
        for n in ${D_NETS:-}; do
            [ "${n%%=*}" = "$name" ] || continue
            case "$n" in *=*) echo "$(printf '%s' "${n#*=}" | tr ',' ' ') " ;; *) echo "" ;; esac; exit 0
        done
        echo "Error: network ${name} not found" >&2; exit 1 ;;
    "run --rm --network host "*" /proc/net/route")
        [ "${D_ROUTES_RC:-0}" = 0 ] || { echo "Error: cannot run" >&2; exit 1; }
        printf 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'
        printf 'eth0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n'
        printf 'br-abc\t00001DAC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n'
        printf '%b' "${D_ROUTES:-}"; exit 0 ;;
esac
echo "docker stub: unexpected: $a" >&2
exit 1
STUB_DOCKER_SUBNETS_k4
chmod +x "$SCRATCH/bin/docker"

export HOME="$SCRATCH/home" PATH="$SCRATCH/bin:$PATH" AIDC_VERSION_TAG=vtest D_LOG="$SCRATCH/docker.log"
export AIDC_SCRIPTS="$AIDC_ROOT/scripts"
unset XDG_STATE_HOME AIDC_MCP_STATE_HOST AIDC_HOST_HOME AIDC_MCP_MOUNTS
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
CFG="$HOME/.config/aidc/config.yaml"
# shellcheck source=../../scripts/docker/subnets.sh
. "$AIDC_ROOT/scripts/docker/subnets.sh"
# One call in a subshell, stderr with stdout, then its exit status.
call() { : > "$D_LOG"; ( "$@" ) 2>&1; echo "exit=$?"; }
pick() { call dk_pick_subnets "$@" | grep -v '^exit=' | grep -v '^\[aidc\]' | sort | paste -sd' ' -; }

echo "=== the settings ==="
: > "$CFG"
assert_eq "docker_network_pool defaults to 172.29.0.0/16" "172.29.0.0/16" "$(dk_network_pool)"
printf 'docker_network_pool: 172.30.0.0/23\n' > "$CFG"
assert_eq "...or is the user's" "172.30.0.0/23" "$(dk_network_pool)"
for bad in 172.30.0.0/25 172.30.0.0/7 172.030.0.0/16 fd00::/48 nonsense; do
    printf 'docker_network_pool: "%s"\n' "$bad" > "$CFG"
    out=$(call dk_network_pool)
    assert_has "docker_network_pool ${bad} is refused" "docker_network_pool: ${bad} is not an IPv4 network in CIDR form, a /8 to a /24" "$out"
    assert_has "...exit 1" "exit=1" "$out"
done
# The broker's range is read here, not in broker.sh, so aidc upgrade (which loads only this
# file) keeps sessions off the same range the broker is made on.
assert_eq "claude_broker_subnet defaults to 172.29.254.0/24, without broker.sh loaded" "172.29.254.0/24" "$(dk_broker_subnet)"
printf 'claude_broker_subnet: 172.30.9.0/24\n' > "$CFG"
assert_eq "...or is the user's" "172.30.9.0/24" "$(dk_broker_subnet)"
assert_eq "...and keeps every other network off it" "172.30.8.0/24" \
    "$(printf 'claude_broker_subnet: 172.30.9.0/24\ndocker_network_pool: 172.30.8.0/23\n' > "$CFG"; D_NETS="" pick 1 img)"
printf 'docker_network_pool: 172.30.1.0/16\n' > "$CFG"
assert_has "a pool given by a host address is refused, naming the network meant" \
    "did you mean 172.30.0.0/16?" "$(call dk_network_pool)"
: > "$CFG"

echo "=== picking free /24s ==="
got=$(D_NETS="bridge=172.17.0.0/16 other=172.29.0.0/22" pick 3 aidc/squid:vtest)
assert_eq "three distinct /24s are picked" "3" "$(printf '%s' "$got" | tr ' ' '\n' | sort -u | grep -c .)"
for s in $got; do
    case "$s" in 172.29.0.0/24|172.29.1.0/24|172.29.2.0/24|172.29.3.0/24) fail "${s} lies in another Docker network (172.29.0.0/22)" ;; esac
    case "$s" in 172.29.254.0/24) fail "${s} is claude_broker_subnet's" ;; esac
    if dk_subnet_within "$s" 172.29.0.0/16; then pass "${s} is in the pool"; else fail "${s} is not in the pool"; fi
done
assert_has "the routes are read on the machine Docker runs on, by a container with no capability" \
    "run --rm --network host --cap-drop ALL --security-opt no-new-privileges --entrypoint cat aidc/squid:vtest /proc/net/route" "$(cat "$D_LOG")"
printf 'docker_network_pool: 172.30.0.0/22\n' > "$CFG"
# 172.30.1.0/24 a VPN route; 172.30.2.0/24 a Docker network; 172.30.3.0/24 left
routes='wg0\t00011EAC\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n'
assert_eq "a /24 a route covers, or a Docker network, is skipped; Docker's own bridges and the default route are not routes here" \
    "172.30.0.0/24 172.30.3.0/24" "$(D_ROUTES="$routes" D_NETS="n=172.30.2.0/24" pick 2 img)"
out=$(D_ROUTES="$routes" D_NETS="n=172.30.2.0/24" call dk_pick_subnets 3 img)
assert_has "a pool with too few left is refused, naming the setting" \
    "docker_network_pool 172.30.0.0/22 has no free /24 left for 3 network(s)" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_eq "the networks being moved do not count as taken" \
    "172.30.0.0/24 172.30.2.0/24 172.30.3.0/24" "$(D_ROUTES="$routes" D_NETS="n=172.30.2.0/24" pick 3 img n)"
printf 'docker_network_pool: 172.30.0.0/23\nclaude_broker_subnet: 172.30.0.0/24\n' > "$CFG"
assert_eq "claude_broker_subnet is never picked, made or not" "172.30.1.0/24" "$(pick 1 img)"
printf 'docker_network_pool: 172.30.0.0/24\nclaude_broker_subnet: 172.30.0.0/24\n' > "$CFG"
assert_has "...even when it is all the pool has" "has no free /24 left for 1 network(s)" "$(call dk_pick_subnets 1 img)"
printf 'docker_network_pool: 172.30.0.0/23\n' > "$CFG"
out=$(D_ROUTES_RC=1 call dk_pick_subnets 1 img)
assert_has "routes that cannot be read are said" "could not read the routes of the machine Docker runs on" "$out"
assert_has "...and the pick goes on" "exit=0" "$out"
firsts=""
for _ in 1 2 3 4 5 6 7 8; do
    printf 'docker_network_pool: 172.29.0.0/16\n' > "$CFG"
    firsts="${firsts} $(pick 1 img)"
done
if [ "$(printf '%s' "$firsts" | tr ' ' '\n' | sort -u | grep -c .)" -gt 1 ]; then
    pass "the search starts at a random /24, so creates made at once rarely collide"
else
    fail "eight picks all chose${firsts}"
fi
: > "$CFG"

echo "=== reading a network ==="
assert_eq "its subnets, as words" "172.29.4.0/24 fd00::/64" "$(D_NETS="n=172.29.4.0/24,fd00::/64" dk_network_subnets n)"
assert_eq "...none" "" "$(D_NETS="n" dk_network_subnets n)"
out=$(D_NETS="" call dk_network_subnets n)
assert_has "...a network that is not there" "exit=1" "$out"
assert_eq "its identity: the id" "id-of-aidc-s-net" "$(D_NETS="aidc-s-net=x" dk_network_identity aidc-s-net)"
assert_eq "...or the aidc.instance label a moved one carries" "old-id" \
    "$(D_NETS="aidc-s-net=x" D_LABEL_aidc_s_net=old-id dk_network_identity aidc-s-net)"
assert_eq "its IPv4 subnets only (a dual-stack daemon adds an IPv6 one)" "172.29.4.0/24" \
    "$(D_NETS="n=172.29.4.0/24,fd00::/64" dk_network_ipv4 n)"
if D_NETS="n=172.29.4.0/24,fd00::/64" dk_network_off_pool n 172.29.0.0/16; then
    fail "a dual-stack network in the pool taken as off it (moved on every upgrade)"
else pass "a dual-stack network in the pool is not off it"; fi
if D_NETS="n=192.168.16.0/20,fd00::/64" dk_network_off_pool n 172.29.0.0/16; then pass "one on a range Docker picked is"
else fail "192.168.16.0/20 not taken as off 172.29.0.0/16"; fi
if D_NETS="n" dk_network_off_pool n 172.29.0.0/16; then fail "a network showing no range taken as off the pool"
else pass "one showing no range is not (nothing to go on)"; fi
if D_NETS="" dk_network_off_pool n 172.29.0.0/16; then fail "a missing network taken as off the pool"
else pass "nor one that is not there"; fi
if dk_subnet_within 172.29.4.0/24 172.29.0.0/16; then pass "a /24 inside the pool is within it"; else fail "172.29.4.0/24 not within 172.29.0.0/16"; fi
if dk_subnet_within 192.168.16.0/20 172.29.0.0/16; then fail "192.168.16.0/20 taken as within 172.29.0.0/16"; else pass "a range Docker picked is not"; fi
if dk_subnet_within 172.29.0.0/15 172.29.0.0/16; then fail "a wider range taken as within"; else pass "nor one wider than the pool"; fi

echo "=== aidc upgrade's edit of a session's compose file ==="
f="$SCRATCH/compose.yaml"
cat > "$f" <<'COMPOSE_SAMPLE_k4'
name: aidc-s1
networks:
  # NET-14: comment
  default:
    name: aidc-s1-net
    driver: bridge
    internal: true

  # Carries real egress.
  egress:
    name: aidc-s1-egress
    driver: bridge
    ipam:
      config:
        - subnet: 10.9.9.0/24
  extnet0:
    name: shared-db
    external: true

volumes:
  blocklist:
    name: aidc-s1-blocklist
services:
  dev:
    networks:
      - default
COMPOSE_SAMPLE_k4
chmod 600 "$f"
out=$(call aidc_compose_set_subnets "$f" s1 172.29.3.0/24 172.29.4.0/24 old-id)
assert_has "it succeeds" "exit=0" "$out"
want=$(cat <<'COMPOSE_WANT_k4'
name: aidc-s1
networks:
  # NET-14: comment
  default:
    name: aidc-s1-net
    ipam:
      config:
        - subnet: 172.29.3.0/24
    labels:
      aidc.instance: "old-id"
    driver: bridge
    internal: true

  # Carries real egress.
  egress:
    name: aidc-s1-egress
    ipam:
      config:
        - subnet: 172.29.4.0/24
    driver: bridge
  extnet0:
    name: shared-db
    external: true

volumes:
  blocklist:
    name: aidc-s1-blocklist
services:
  dev:
    networks:
      - default
COMPOSE_WANT_k4
)
assert_eq "both networks get their ranges, the session's its identity; an old ipam block is replaced, the rest kept" "$want" "$(cat "$f")"
assert_eq "...the file stays 0600" "600" "$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f")"
out=$(call aidc_compose_set_subnets "$f" s1 172.29.5.0/24 172.29.6.0/24 old-id)
assert_eq "done again, it replaces, never adds a second block" "1" "$(grep -c 'ipam:' <(sed -n '/name: aidc-s1-net/,/egress:/p' "$f"))"
assert_has "...with the new range" "- subnet: 172.29.5.0/24" "$(cat "$f")"
printf 'name: x\nservices: {}\n' > "$SCRATCH/other.yaml"
out=$(call aidc_compose_set_subnets "$SCRATCH/other.yaml" s1 172.29.3.0/24 172.29.4.0/24 old-id)
assert_has "a file without the session's networks is refused" "exit=1" "$out"
assert_eq "...and left as it was" "$(printf 'name: x\nservices: {}')" "$(cat "$SCRATCH/other.yaml")"
assert_eq "create renders the same block" "$(printf '    ipam:\n      config:\n        - subnet: 172.29.3.0/24')" "$(aidc_compose_ipam_block 172.29.3.0/24)"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
