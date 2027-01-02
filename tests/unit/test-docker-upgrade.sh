#!/usr/bin/env bash
# Unit test: `aidc upgrade` on Docker (scripts/cmd-upgrade.sh) moves a session onto this
# version's images, its proxy sidecars too (owner ruling 2026-12-03: one command makes a
# session current), and refuses a tainted session (a recreated dev container would come back
# out of its freeze).
#
# docker is a stub that keeps, per container, the image it runs (in $D_STATE): `compose up`
# moves the services it is given onto this version's images. No Docker, no cluster.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/docker-upgrade-$$"
PASS=0
FAIL=0
cleanup() { rm -rf "$SCRATCH"; }
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.local/state/aidc/sessions" "$SCRATCH/state"
VER=$(head -n1 "$AIDC_ROOT/VERSION" | tr '+' '_')

assert_has() {
    case "$3" in *"$2"*) echo "  PASS: $1"; PASS=$((PASS + 1)) ;;
    *) echo "  FAIL: $1 (no '$2' in:"; printf '%s\n' "$3" | tail -15 | sed 's/^/      /'; echo "    )"; FAIL=$((FAIL + 1)) ;; esac
}
assert_not_has() {
    case "$3" in *"$2"*) echo "  FAIL: $1 ('$2' present)"; FAIL=$((FAIL + 1)) ;;
    *) echo "  PASS: $1"; PASS=$((PASS + 1)) ;; esac
}
assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}

# docker stub. Logs every call to $D_LOG. Plays:
#   exec aidc-demo-policy test -f /var/state/tainted   D_TAINTED=1 there; D_POLICY_DOWN=1 no answer
#   inspect aidc-demo-<role> --format {{.Image}}       $D_STATE/<role>, else sha256:old-<role>
#                                                       (new for every sidecar with D_PROXY_NEW=1,
#                                                       for every container with D_START=new)
#   image inspect aidc/<role>:<tag> --format {{.Id}}    sha256:new-<role> (none for D_NO_IMAGE)
#   compose ... up -d --force-recreate --no-deps <svc>  each service onto sha256:new-<svc> (onto
#                                                       another for D_WRONG_AFTER=<svc>)
#   logs aidc-demo-dev                                  the ready line
#   inspect --format {{.State.Health.Status}} aidc-demo-squid   ${D_SQUID_HEALTH:-healthy}
cat > "$SCRATCH/bin/docker" <<'STUB_DOCKER_UPGRADE_u9'
#!/bin/sh
printf '%s\n' "$*" >> "$D_LOG"
case "$*" in
    info*) exit 0 ;;
    "exec aidc-demo-policy test -f /var/state/tainted")
        [ "${D_POLICY_DOWN:-}" = 1 ] && { echo 'Error response from daemon: container is not running' >&2; exit 1; }
        [ "${D_TAINTED:-}" = 1 ] && exit 0; exit 1 ;;
    "image inspect aidc/"*)
        ref="$3"; role="${ref#aidc/}"; role="${role%%:*}"
        [ "$role" = "${D_NO_IMAGE:-}" ] && exit 1
        echo "sha256:new-${role}"; exit 0 ;;
    # squid's environment: its own resolver once it has been made (again) by this version
    "inspect aidc-demo-squid --format {{range .Config.Env}}{{println .}}{{end}}")
        { [ -f "$D_STATE/squid" ] || [ "${D_WITH_RESOLVER:-}" = 1 ]; } && echo AIDC_SQUID_SELF_RESOLVER=1; exit 0 ;;
    "exec -i -u 0 aidc-demo-squid perl -e "*) cat > "$D_STATE/targets"; exit 0 ;;
    "inspect aidc-demo-"*" --format {{.Image}}")
        ct="$2"; role="${ct#aidc-demo-}"
        [ "$role" = dev ] && role=dev-base
        if [ -f "$D_STATE/$role" ]; then cat "$D_STATE/$role"
        elif [ "$role" != dev-base ] && [ "${D_PROXY_NEW:-}" = 1 ]; then echo "sha256:new-${role}"
        else echo "sha256:${D_START:-old}-${role}"; fi; exit 0 ;;
    "compose "*" up -d --force-recreate --no-deps "*)
        [ "${D_COMPOSE_FAIL:-}" = 1 ] && exit 1
        for s in $(printf '%s' "$*" | sed 's/.*--no-deps //'); do
            [ "$s" = dev ] && s=dev-base
            if [ "$s" = "${D_WRONG_AFTER:-}" ]; then echo "sha256:other-${s}" > "$D_STATE/$s"
            else echo "sha256:new-${s}" > "$D_STATE/$s"; fi
        done; exit 0 ;;
    "logs aidc-demo-dev") echo '[aidc-user-main] ready'; exit 0 ;;
    "inspect aidc-demo-squid") exit 0 ;;
    "inspect --format {{.State.Health.Status}} aidc-demo-squid") echo "${D_SQUID_HEALTH:-healthy}"; exit 0 ;;
    # The session's networks (D_NETS_OLD=1: on ranges Docker picked; D_NETS_NEW=1: on the pool's;
    # else not readable). Taken down by `compose down`, made again from the compose file by a
    # whole `compose up -d`, carrying its aidc.instance label (dropped for D_DROP_LABEL=1).
    "network inspect -f {{range .IPAM.Config}}{{.Subnet}} {{end}} aidc-demo-"*)
        for net; do :; done
        # (D_V6=1: dual-stack, an IPv6 subnet beside the IPv4 one, which is not aidc's to place)
        [ -n "${D_NETS_NEW:-}" ] && { echo "172.29.5.0/24 ${D_V6:+fd00:1::/64 }"; exit 0; }
        [ -n "${D_NETS_OLD:-}" ] || exit 1
        [ -f "$D_STATE/down" ] && { echo "Error: network ${net} not found" >&2; exit 1; }
        if [ -f "$D_STATE/moved" ]; then
            awk -v n="$net" '$0 == "    name: " n { f = 1; next } f && /- subnet:/ { print $3 " "; exit }' "$D_COMPOSE"
        elif [ "$net" = aidc-demo-net ]; then echo "192.168.16.0/20 "
        else echo "192.168.32.0/20 "; fi; exit 0 ;;
    "network inspect -f {{with index .Labels"*" aidc-demo-net")
        [ -n "${D_NETS_OLD:-}${D_NETS_NEW:-}" ] || exit 1
        if [ -f "$D_STATE/moved" ]; then
            l=$(sed -n 's/^      aidc.instance: "\(.*\)"$/\1/p' "$D_COMPOSE")
            if [ -n "$l" ] && [ -z "${D_DROP_LABEL:-}" ]; then echo "$l"; else echo id-new; fi
        else echo id-old; fi; exit 0 ;;
    "network ls "*) [ -f "$D_STATE/down" ] || { echo aidc-demo-net; echo aidc-demo-egress; }; echo other; exit 0 ;;
    "network inspect -f {{range .IPAM.Config}}{{.Subnet}} {{end}} other") echo "172.29.0.0/22 "; exit 0 ;;
    "network inspect aidc-demo-"*" --format "*) exit 0 ;;
    "network inspect aidc-demo-"*) [ -f "$D_STATE/down" ] && exit 1; exit 0 ;;
    "network disconnect "*|"network rm "*) exit 0 ;;
    # a live relay joined to a network (D_CONNECT_FAIL=1: refused)
    "network connect "*) [ "${D_CONNECT_FAIL:-}" = 1 ] && { echo "Error: endpoint refused" >&2; exit 1; }; exit 0 ;;
    "run --rm --network host "*) printf 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'; exit 0 ;;
    "compose "*" down") [ "${D_DOWN_FAIL:-}" = 1 ] && { echo "Error: cannot stop" >&2; exit 1; }
        # whether aidc-mcp had been told the network is moving when it went
        [ -f "$HOME/.local/state/aidc-mcp/moving/demo" ] && : > "$D_STATE/marked-at-down"
        : > "$D_STATE/down"; exit 0 ;;
    "compose "*" up -d")
        [ "${D_UP_FAIL:-}" = 1 ] && { echo "Error: pool overlaps" >&2; exit 1; }
        rm -f "$D_STATE/down"; : > "$D_STATE/moved"
        for s in squid refresher policy audit dev-base; do echo "sha256:new-${s}" > "$D_STATE/$s"; done; exit 0 ;;
    "ps "*"fwd"*) exit 0 ;;
    "ps -a --filter label=aidc.session=demo --filter label=aidc.egress "*)
        [ -z "${D_RELAY:-}" ] || echo "aidc-demo-egressx-db-example|adhoc|db.example|10.0.0.5|5432|running"; exit 0 ;;
    ps*) echo 0123456789ab; exit 0 ;;
esac
exit 1
STUB_DOCKER_UPGRADE_u9
printf '#!/bin/sh\necho "kubectl stub: no cluster here" >&2\nexit 1\n' > "$SCRATCH/bin/kubectl"
chmod +x "$SCRATCH/bin/docker" "$SCRATCH/bin/kubectl"
# docker and kubectl first on PATH are the stubs above, or the test refuses to run; the cases run
# under env -i with that PATH, checked again below.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
[ "$(env -i PATH="$SCRATCH/bin:/usr/bin:/bin" sh -c 'command -v docker')" = "$SCRATCH/bin/docker" ] \
    && [ "$(env -i PATH="$SCRATCH/bin:/usr/bin:/bin" sh -c 'command -v kubectl')" = "$SCRATCH/bin/kubectl" ] \
    || { echo "FAIL: docker or kubectl is not the stub; refusing to run"; exit 1; }

COMPOSE="$SCRATCH/home/.local/state/aidc/sessions/demo.yaml"
# A session's compose file as aidc renders it, cut to what upgrade reads: from before squid had
# its own resolver (aidc 2.0.0-beta.13), or with it (D_WITH_RESOLVER=1).
write_compose() {
    cat > "$COMPOSE" <<'COMPOSE_DOCKER_UPGRADE_u9'
name: aidc-demo
networks:
  default:
    name: aidc-demo-net
    driver: bridge
    internal: true
  egress:
    name: aidc-demo-egress
    driver: bridge

volumes:
  blocklist:
    name: aidc-demo-blocklist
services:
  squid:
    image: aidc/squid:v0.0.1
    environment:
      AIDC_DNS_SERVERS: ""
      AIDC_MCP_DENY: "127.0.0.1:7878"
    volumes:
      - blocklist:/etc/squid:rw
      - squid-log:/var/log/squid
    healthcheck:
      test: ["CMD", "/usr/local/bin/healthcheck.sh"]
  refresher:
    image: aidc/refresher:v0.0.1
  policy:
    image: aidc/policy:v0.0.1
  audit:
    image: aidc/audit:v0.0.1
  dev:
    image: aidc/dev-base:v0.0.1
    environment:
      AIDC_CLAUDE_RESUME: "true"
      AIDC_BACKEND: "docker"
COMPOSE_DOCKER_UPGRADE_u9
    if [ "${D_WITH_RESOLVER:-}" = 1 ]; then
        bash -c '. "$1/scripts/lib/common.sh"; aidc_compose_add_resolver "$2"' _ "$AIDC_ROOT" "$COMPOSE" \
            || { echo "FAIL: could not write the fixture with the resolver"; exit 1; }
    fi
    chmod 600 "$COMPOSE"
}
export D_LOG="$SCRATCH/docker.log" D_STATE="$SCRATCH/state"
run() {
    : > "$D_LOG"; rm -f "$D_STATE"/*
    (for a in "$@"; do case "$a" in D_WITH_RESOLVER=1) export D_WITH_RESOLVER=1 ;; esac; done; write_compose)
    env -i PATH="$SCRATCH/bin:/usr/bin:/bin" HOME="$SCRATCH/home" \
        AIDC_SCRIPTS="$AIDC_ROOT/scripts" AIDC_ROOT="$AIDC_ROOT" AIDC_VERSION_TAG="$VER" \
        D_LOG="$D_LOG" D_STATE="$D_STATE" D_COMPOSE="$COMPOSE" "$@" \
        bash "$AIDC_ROOT/scripts/cmd-upgrade.sh" demo --yes 2>&1 </dev/null
    echo "exit=$?"
}

echo "=== a session on an older version: proxy sidecars first, then the dev container ==="
out=$(run D_WITH_RESOLVER=1)
assert_has "it says the inner Docker's images and volumes go" "images and volumes are DELETED" "$out"
assert_has "exit 0" "exit=0" "$out"
assert_eq "the stale sidecars are recreated in one call, before the dev container" \
    "up -d --force-recreate --no-deps squid refresher policy audit|up -d --force-recreate --no-deps dev" \
    "$(grep -oE 'up -d --force-recreate --no-deps .*' "$D_LOG" | paste -sd'|')"
assert_eq "the compose file pins every proxy image at this version" 4 \
    "$(grep -cE "image: aidc/(squid|refresher|policy|audit):${VER}\$" "$COMPOSE")"
assert_has "...and the dev image" "image: aidc/dev-base:${VER}" "$(cat "$COMPOSE")"
assert_has "it says the proxy is on this version" "proxy of demo is on aidc ${VER}" "$out"
assert_has "it says the sidecars are replaced, and that their state is kept" \
    "the proxy sidecars (squid refresher policy audit) are replaced first" "$out"
assert_has "its relays are told to squid's resolver (none here)" "exec -i -u 0 aidc-demo-squid perl -e" "$(cat "$D_LOG")"

assert_not_has "no messaging service is set: no word of messages" "MESSAGES" "$(cat "$COMPOSE")"

echo "=== a messaging service is set since the session was made (docs/guide/messages.md) ==="
mkdir -p "$SCRATCH/home/.config/aidc/synced"; echo 'url: https://messages.example' > "$SCRATCH/home/.config/aidc/synced/messages.yaml"
out=$(run D_WITH_RESOLVER=1)
assert_eq "its Claude comes back with the hooks and tools, so that it can join" 1 \
    "$(yq '.services.dev.environment.AIDC_MESSAGES' "$COMPOSE")"
assert_eq "...beside what it had, and in no other container" "true docker 1" \
    "$(yq '.services.dev.environment.AIDC_CLAUDE_RESUME, .services.dev.environment.AIDC_BACKEND' "$COMPOSE" | paste -sd' ') $(grep -c AIDC_MESSAGES "$COMPOSE")"
assert_eq "...in the file still 0600" 600 "$(stat -c %a "$COMPOSE" 2>/dev/null || stat -f %Lp "$COMPOSE")"
again() { env -i PATH="$SCRATCH/bin:/usr/bin:/bin" HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '. "$AIDC_SCRIPTS/lib/messages.sh"; aidc_compose_set_messages "$1"' _ "$COMPOSE"; }
rm "$SCRATCH/home/.config/aidc/synced/messages.yaml"; again
assert_eq "no service any more: the line stays and says so" "" "$(yq '.services.dev.environment.AIDC_MESSAGES' "$COMPOSE")"
printf 'services: {}\n' > "$COMPOSE"; echo 'url: https://messages.example' > "$SCRATCH/home/.config/aidc/synced/messages.yaml"
if again; then assert_eq "a file aidc did not render is refused" refused taken; else assert_eq "a file aidc did not render is refused, and left as it is" "services: {}" "$(cat "$COMPOSE")"; fi
rm -r "$SCRATCH/home/.config/aidc/synced"

echo "=== a session made before squid had its own resolver (owner ruling 2026-12-04) ==="
out=$(run D_PROXY_NEW=1 D_RELAY=1)
assert_has "exit 0" "exit=0" "$out"
assert_eq "squid is made again to run its resolver, its image current or not" \
    "up -d --force-recreate --no-deps squid|up -d --force-recreate --no-deps dev" \
    "$(grep -oE 'up -d --force-recreate --no-deps .*' "$D_LOG" | paste -sd'|')"
assert_has "...saying so" "demo's proxy gets its own resolver, so its relays are reached through it too" "$out"
assert_eq "squid's service gains it as a new session's has it" \
    '{"env":{"AIDC_SQUID_RESOLVER":"127.0.0.1","AIDC_SQUID_SELF_RESOLVER":"1","AIDC_RESOLVER_UPSTREAM":"9.9.9.9 149.112.112.112"},"sysctls":{"net.ipv4.ip_unprivileged_port_start":"0"},"vol":"names:/var/aidc/names","names":"aidc-demo-names"}' \
    "$(yq -o=json -I=0 '{"env": (.services.squid.environment | with_entries(select(.key | test("RESOLVER")))), "sysctls": .services.squid.sysctls, "vol": (.services.squid.volumes[] | select(test("^names:"))), "names": .volumes.names.name}' "$COMPOSE")"
tmpl=$(awk '/^  squid:$/ { s = 1; next } s && /^  [a-z]/ { exit } s' "$AIDC_ROOT/proxy/compose.yaml.template")
assert_eq "...the same lines the template gives squid" "" \
    "$(for l in 'AIDC_SQUID_RESOLVER: "127.0.0.1"' 'AIDC_SQUID_SELF_RESOLVER: "1"' 'net.ipv4.ip_unprivileged_port_start: "0"' '- names:/var/aidc/names'; do printf '%s\n' "$tmpl" | grep -F -- "$l" >/dev/null || echo "template lacks: $l"; grep -qF -- "$l" "$COMPOSE" || echo "upgrade lacks: $l"; done)"
assert_eq "...still 0600" 600 "$(stat -c %a "$COMPOSE" 2>/dev/null || stat -f %Lp "$COMPOSE")"
assert_eq "the session's relays are told to the resolver" "db.example aidc-demo-egressx-db-example" "$(cat "$D_STATE/targets")"
out=$(run D_PROXY_NEW=1 D_WITH_RESOLVER=1)
assert_eq "a second upgrade adds nothing more" 1 "$(grep -c 'AIDC_SQUID_SELF_RESOLVER' "$COMPOSE")"
assert_has "...and the dev container is swapped" "upgraded aidc-demo-dev to aidc/dev-base:${VER}" "$out"

echo "=== the proxy already current: only the dev container moves ==="
out=$(run D_PROXY_NEW=1 D_WITH_RESOLVER=1)
assert_eq "only the dev container is recreated" "up -d --force-recreate --no-deps dev" \
    "$(grep -oE 'up -d --force-recreate --no-deps .*' "$D_LOG" | paste -sd'|')"
assert_not_has "...nothing said of the proxy" "proxy sidecars" "$out"
assert_eq "...yet the compose file names the sidecars by this version's tag (the same image under a new tag; a later recreate must not need the old tag)" 4 \
    "$(grep -cE "image: aidc/(squid|refresher|policy|audit):${VER}\$" "$COMPOSE")"

echo "=== everything already current: nothing to do ==="
out=$(run D_START=new D_WITH_RESOLVER=1)
assert_has "dev current and every sidecar current: nothing to do" "demo is already on this version's images" "$out"
assert_not_has "...nothing recreated" "force-recreate" "$(cat "$D_LOG")"
assert_eq "...and the compose file names every image by this version's tag all the same" 5 \
    "$(grep -cE "image: aidc/(squid|refresher|policy|audit|dev-base):${VER}\$" "$COMPOSE")"

echo "=== a tainted session is refused ==="
out=$(run D_TAINTED=1)
assert_has "tainted: refused, saying what to do" "demo is tainted: it gets nothing new" "$out"
assert_has "...exit 1" "exit=1" "$out"
assert_not_has "...nothing recreated" "force-recreate" "$(cat "$D_LOG")"
out=$(run D_POLICY_DOWN=1)
assert_has "a taint that cannot be read is never clean: refused" "cannot tell whether demo is tainted (Error response from daemon: container is not running)" "$out"
assert_not_has "...nothing recreated" "force-recreate" "$(cat "$D_LOG")"

echo "=== a proxy image missing here: refused before anything changes ==="
out=$(run D_NO_IMAGE=policy)
assert_has "says which image and what to run" "no local image found for aidc/policy:${VER}; run 'aidc rebuild --on local' first" "$out"
assert_not_has "...nothing recreated" "force-recreate" "$(cat "$D_LOG")"
assert_has "...the compose file untouched" "image: aidc/policy:v0.0.1" "$(cat "$COMPOSE")"

echo "=== squid does not come back healthy: the dev container is left as it is ==="
out=$(run D_SQUID_HEALTH=unhealthy)
assert_has "says the session has no network, and where to look" \
    "aidc-demo-squid is unhealthy on aidc ${VER}, so the session has no network; its dev container is left as it is" "$out"
assert_not_has "...no dev swap" "--no-deps dev" "$(cat "$D_LOG")"
assert_has "...exit 1" "exit=1" "$out"
out=$(run)
assert_has "healthy: waited for, then the dev container" "waiting for aidc-demo-squid to report healthy" "$out"

echo "=== a sidecar that comes back on another image: the dev container is left as it is ==="
out=$(run D_WRONG_AFTER=policy)
assert_has "says which and on what" "aidc-demo-policy came back on sha256:other-policy, not aidc/policy:${VER}; its dev container is left as it is" "$out"
assert_not_has "...no dev swap" "--no-deps dev" "$(cat "$D_LOG")"

echo "=== the sidecars cannot be recreated: the dev container is left as it is ==="
out=$(run D_COMPOSE_FAIL=1)
assert_has "says so" "docker compose could not recreate demo's proxy sidecars" "$out"
assert_not_has "...no dev swap" "--no-deps dev" "$(cat "$D_LOG")"

echo "=== networks on ranges Docker picked move to the pool (owner ruling 2026-12-11) ==="
out=$(run D_NETS_OLD=1 D_WITH_RESOLVER=1)
assert_has "exit 0" "exit=0" "$out"
assert_has "it says the whole session goes down and comes back, before asking" \
    "its networks move off the ranges Docker picked (which can cover your LAN)" "$out"
assert_eq "down (which takes its networks), then the whole session up: no subset recreate" \
    "compose down|compose up -d" \
    "$(grep -E ' down$| up -d$|^network rm |--no-deps' "$D_LOG" | sed -E 's/^compose .* (down|up -d)$/compose \1/' | paste -sd'|')"
net=$(awk '$0 == "    name: aidc-demo-net" { f = 1; next } f && /- subnet:/ { print $3; exit }' "$COMPOSE")
eg=$(awk '$0 == "    name: aidc-demo-egress" { f = 1; next } f && /- subnet:/ { print $3; exit }' "$COMPOSE")
case "$net $eg" in
    172.29.*/24\ 172.29.*/24) [ "$net" != "$eg" ] && echo "  PASS: both networks get their own /24 of the pool ($net, $eg)" && PASS=$((PASS + 1)) ;;
    *) echo "  FAIL: the compose file's ranges are '$net' '$eg'"; FAIL=$((FAIL + 1)) ;;
esac
case "$net $eg" in *172.29.0.*|*172.29.1.*|*172.29.2.*|*172.29.3.*) echo "  FAIL: a range another network holds was picked ($net $eg)"; FAIL=$((FAIL + 1)) ;; esac
assert_has "the session network keeps the identity aidc-mcp knows it by" 'aidc.instance: "id-old"' "$(cat "$COMPOSE")"
assert_has "it says where they are now" "demo's networks are on ${net} and ${eg}" "$out"
assert_has "...the dev container on this version" "upgraded aidc-demo-dev to aidc/dev-base:${VER}" "$out"
assert_has "...after squid is healthy" "waiting for aidc-demo-squid to report healthy" "$out"
assert_eq "...the compose file still 0600" 600 "$(stat -c %a "$COMPOSE" 2>/dev/null || stat -f %Lp "$COMPOSE")"
out=$(run D_NETS_OLD=1 D_START=new D_WITH_RESOLVER=1)
assert_has "images already current: the networks still move" "demo's networks are on " "$out"
assert_not_has "...not 'nothing to do'" "already on this version's images" "$out"
assert_eq "aidc-mcp was told the network is moving before it went (not taken for a kill)" yes \
    "$([ -f "$D_STATE/marked-at-down" ] && echo yes || echo no)"
assert_eq "...and told it is over once it is back" no \
    "$([ -e "$SCRATCH/home/.local/state/aidc-mcp/moving/demo" ] && echo yes || echo no)"
out=$(run D_NETS_OLD=1 D_RELAY=1 D_WITH_RESOLVER=1)
assert_has "a live relay is joined to the new egress network (NET-15: it survives the upgrade)" \
    "network connect aidc-demo-egress aidc-demo-egressx-db-example" "$(cat "$D_LOG")"
assert_has "...and to the session network under the name it is reached by" \
    "network connect --alias db.example aidc-demo-net aidc-demo-egressx-db-example" "$(cat "$D_LOG")"
assert_has "...after the session is back" "exit=0" "$out"
assert_eq "...in that order: up, then the joins" "compose up -d|network connect|network connect" \
    "$(grep -E ' up -d$|^network connect ' "$D_LOG" | sed -E 's/^compose .* up -d$/compose up -d/; s/^(network connect).*/\1/' | paste -sd'|')"
assert_has "...it says so" "demo's live relays are on its new networks" "$out"
assert_has "the confirmation says the live relays come along" "its live TCP relays (aidc egress) are joined to the new networks" "$out"
out=$(run D_NETS_OLD=1 D_RELAY=1 D_CONNECT_FAIL=1 D_WITH_RESOLVER=1)
assert_has "a relay that cannot join is said, naming it and the way back" \
    "its live relays to db.example could not join them (above): aidc egress demo rm, then add each again" "$out"
assert_has "...exit 1" "exit=1" "$out"
out=$(run D_NETS_NEW=1 D_V6=1 D_START=new D_WITH_RESOLVER=1)
assert_has "a dual-stack network in the pool is not moved (its IPv6 range is not aidc's to place)" \
    "demo is already on this version's images" "$out"
assert_not_has "...nothing taken down" " down" "$(cat "$D_LOG")"
out=$(run D_NETS_NEW=1 D_START=new D_WITH_RESOLVER=1)
assert_has "networks already on the pool and images current: nothing to do" "demo is already on this version's images" "$out"
assert_not_has "...nothing taken down" " down" "$(cat "$D_LOG")"
out=$(run D_NETS_NEW=1 D_WITH_RESOLVER=1)
assert_not_has "networks already on the pool: an ordinary upgrade, nothing taken down" " down" "$(cat "$D_LOG")"
out=$(run D_NETS_OLD=1 D_DROP_LABEL=1 D_WITH_RESOLVER=1)
assert_has "a network that comes back without its identity is said, naming the consequence" \
    "aidc-demo-net came back without its identity (id-old); aidc's MCP server will take demo for a new session" "$out"
assert_has "...exit 1" "exit=1" "$out"
out=$(run D_NETS_OLD=1 D_UP_FAIL=1 D_WITH_RESOLVER=1)
assert_has "a session that cannot come back says how to bring it back" \
    "docker compose could not bring demo up on its new ranges (Error: pool overlaps); once fixed: docker compose -p aidc-demo -f ${COMPOSE} up -d" "$out"
out=$(run D_NETS_OLD=1 D_DOWN_FAIL=1 D_WITH_RESOLVER=1)
assert_has "a session that cannot be taken down says so" "docker compose could not take demo down" "$out"
assert_not_has "...removing no network" "network rm" "$(cat "$D_LOG")"
out=$(run D_NETS_OLD=1 D_TAINTED=1)
assert_has "a tainted session is refused before any of it" "demo is tainted: it gets nothing new" "$out"
assert_not_has "...nothing taken down" " down" "$(cat "$D_LOG")"

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
