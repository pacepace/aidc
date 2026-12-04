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
trap cleanup EXIT INT TERM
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
    "inspect aidc-demo-names") [ -f "$D_STATE/names" ] || [ "${D_WITH_NAMES:-}" = 1 ] || exit 1; exit 0 ;;
    "exec -i aidc-demo-names sh -c "*) cat > "$D_STATE/targets"; exit 0 ;;
    "inspect aidc-demo-"*" --format {{.Image}}")
        ct="$2"; role="${ct#aidc-demo-}"
        [ "$role" = dev ] && role=dev-base
        # names runs aidc/forwarder; a session made before it has no names container
        [ "$role" = names ] && { [ -f "$D_STATE/names" ] || [ "${D_WITH_NAMES:-}" = 1 ] || exit 1; role=forwarder; }
        if [ -f "$D_STATE/$role" ]; then cat "$D_STATE/$role"
        elif [ "$role" = squid ] && [ "${D_SQUID_OLD:-}" = 1 ]; then echo "sha256:old-squid"
        elif [ "$role" != dev-base ] && [ "${D_PROXY_NEW:-}" = 1 ]; then echo "sha256:new-${role}"
        else echo "sha256:${D_START:-old}-${role}"; fi; exit 0 ;;
    "compose "*" up -d --force-recreate --no-deps "*)
        [ "${D_COMPOSE_FAIL:-}" = 1 ] && exit 1
        for s in $(printf '%s' "$*" | sed 's/.*--no-deps //'); do
            [ "$s" = dev ] && s=dev-base
            img="$s"; [ "$s" = names ] && img=forwarder
            if [ "$s" = "${D_WRONG_AFTER:-}" ]; then echo "sha256:other-${img}" > "$D_STATE/$s"
            else echo "sha256:new-${img}" > "$D_STATE/$s"; fi
            [ "$s" = names ] && cp "$D_STATE/names" "$D_STATE/forwarder"
        done; exit 0 ;;
    "logs aidc-demo-dev") echo '[aidc-user-main] ready'; exit 0 ;;
    "inspect aidc-demo-squid") exit 0 ;;
    "inspect --format {{.State.Health.Status}} aidc-demo-squid") echo "${D_SQUID_HEALTH:-healthy}"; exit 0 ;;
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
# its own resolver (aidc 2.0.0-beta.13), or with it (D_WITH_NAMES=1).
write_compose() {
    cat > "$COMPOSE" <<'COMPOSE_DOCKER_UPGRADE_u9'
volumes:
  blocklist:
    name: aidc-demo-blocklist
services:
  squid:
    image: aidc/squid:v0.0.1
    environment:
      AIDC_DNS_SERVERS: ""
      AIDC_MCP_DENY: "127.0.0.1:7878"
  refresher:
    image: aidc/refresher:v0.0.1
  policy:
    image: aidc/policy:v0.0.1
  audit:
    image: aidc/audit:v0.0.1
  dev:
    image: aidc/dev-base:v0.0.1
COMPOSE_DOCKER_UPGRADE_u9
    if [ "${D_WITH_NAMES:-}" = 1 ]; then
        bash -c '. "$1/scripts/lib/common.sh"; aidc_compose_add_names "$2" demo v0.0.1 "$1/proxy/compose.yaml.template"' _ "$AIDC_ROOT" "$COMPOSE" \
            || { echo "FAIL: could not write the fixture with names"; exit 1; }
    fi
    chmod 600 "$COMPOSE"
}
export D_LOG="$SCRATCH/docker.log" D_STATE="$SCRATCH/state"
run() {
    : > "$D_LOG"; rm -f "$D_STATE"/*
    (for a in "$@"; do case "$a" in D_WITH_NAMES=1) export D_WITH_NAMES=1 ;; esac; done; write_compose)
    env -i PATH="$SCRATCH/bin:/usr/bin:/bin" HOME="$SCRATCH/home" AIDC_HOST_HOME="$SCRATCH/home" \
        AIDC_SCRIPTS="$AIDC_ROOT/scripts" AIDC_ROOT="$AIDC_ROOT" AIDC_VERSION_TAG="$VER" \
        D_LOG="$D_LOG" D_STATE="$D_STATE" "$@" \
        bash "$AIDC_ROOT/scripts/cmd-upgrade.sh" demo --yes 2>&1 </dev/null
    echo "exit=$?"
}

echo "=== a session on an older version: proxy sidecars first, then the dev container ==="
out=$(run D_WITH_NAMES=1)
assert_has "exit 0" "exit=0" "$out"
assert_eq "the stale sidecars are recreated in one call, before the dev container" \
    "up -d --force-recreate --no-deps squid refresher policy audit names|up -d --force-recreate --no-deps dev" \
    "$(grep -oE 'up -d --force-recreate --no-deps .*' "$D_LOG" | paste -sd'|')"
assert_eq "the compose file pins every proxy image at this version, squid's resolver (aidc/forwarder) too" 5 \
    "$(grep -cE "image: aidc/(squid|refresher|policy|audit|forwarder):${VER}\$" "$COMPOSE")"
assert_has "...and the dev image" "image: aidc/dev-base:${VER}" "$(cat "$COMPOSE")"
assert_has "it says the proxy is on this version" "proxy of demo is on aidc ${VER}" "$out"
assert_has "it says the sidecars are replaced, and that their state is kept" \
    "the proxy sidecars (squid refresher policy audit names) are replaced first" "$out"
assert_has "its relays are told to the new resolver (none here)" "exec -i aidc-demo-names sh -c" "$(cat "$D_LOG")"

echo "=== a session made before squid had its own resolver (owner ruling 2026-12-04) ==="
out=$(run D_PROXY_NEW=1 D_RELAY=1)
assert_has "exit 0" "exit=0" "$out"
assert_eq "squid (told to use it) and the new names service are made, its images current or not" \
    "up -d --force-recreate --no-deps squid names|up -d --force-recreate --no-deps dev" \
    "$(grep -oE 'up -d --force-recreate --no-deps .*' "$D_LOG" | paste -sd'|')"
assert_has "...saying so" "demo's proxy gets its own resolver, so its relays are reached through it too" "$out"
assert_eq "the compose file gains the names service, on this version" \
    "aidc/forwarder:${VER}|aidc-demo-names|service:squid|/usr/local/bin/aidc-names|9.9.9.9 149.112.112.112|names:/var/aidc/names" \
    "$(yq -r '.services.names | [.image, .container_name, .network_mode, .entrypoint[0], .environment.AIDC_RESOLVER_UPSTREAM, .volumes[0]] | join("|")' "$COMPOSE")"
assert_eq "...its volume, and squid told to resolve through it" "aidc-demo-names|127.0.0.1" \
    "$(yq -r '[.volumes.names.name, .services.squid.environment.AIDC_SQUID_RESOLVER] | join("|")' "$COMPOSE")"
assert_eq "...as a new session's compose file has them" \
    "$(awk '/^services:/ { s = 1 } s && /^  names:$/ { p = 1 } p && /^$/ { exit } p' "$AIDC_ROOT/proxy/compose.yaml.template" | sed -e "s|\${AIDC_VERSION_TAG}|${VER}|" -e 's|\${SESSION}|demo|' -e 's|\${RESOLVER_UPSTREAM}|9.9.9.9 149.112.112.112|')" \
    "$(awk '/^services:/ { s = 1 } s && /^  names:$/ { p = 1 } p && /^$/ { exit } p' "$COMPOSE")"
assert_eq "...still 0600" 600 "$(stat -c %a "$COMPOSE" 2>/dev/null || stat -f %Lp "$COMPOSE")"
assert_eq "the session's relays are told to the resolver" "db.example aidc-demo-egressx-db-example" "$(cat "$D_STATE/targets")"
out=$(run D_PROXY_NEW=1 D_WITH_NAMES=1)
assert_eq "a second upgrade adds nothing more" 1 "$(grep -c '^  names:$' <(awk '/^services:/ { s = 1 } s' "$COMPOSE"))"
assert_has "...and the dev container is swapped" "upgraded aidc-demo-dev to aidc/dev-base:${VER}" "$out"

echo "=== the proxy already current: only the dev container moves ==="
out=$(run D_PROXY_NEW=1 D_WITH_NAMES=1)
assert_eq "only the dev container is recreated" "up -d --force-recreate --no-deps dev" \
    "$(grep -oE 'up -d --force-recreate --no-deps .*' "$D_LOG" | paste -sd'|')"
assert_not_has "...nothing said of the proxy" "proxy sidecars" "$out"
assert_eq "...yet the compose file names the sidecars by this version's tag (the same image under a new tag; a later recreate must not need the old tag)" 5 \
    "$(grep -cE "image: aidc/(squid|refresher|policy|audit|forwarder):${VER}\$" "$COMPOSE")"

echo "=== squid made again: names with it (it lives in squid's network namespace) ==="
out=$(run D_PROXY_NEW=1 D_WITH_NAMES=1 D_SQUID_OLD=1)
assert_eq "squid on an old image: squid and names are made again, nothing else" \
    "up -d --force-recreate --no-deps squid names|up -d --force-recreate --no-deps dev" \
    "$(grep -oE 'up -d --force-recreate --no-deps .*' "$D_LOG" | paste -sd'|')"

echo "=== everything already current: nothing to do ==="
out=$(run D_START=new D_WITH_NAMES=1)
assert_has "dev current and every sidecar current: nothing to do" "demo is already on this version's images" "$out"
assert_not_has "...nothing recreated" "force-recreate" "$(cat "$D_LOG")"
assert_eq "...and the compose file names every image by this version's tag all the same" 6 \
    "$(grep -cE "image: aidc/(squid|refresher|policy|audit|forwarder|dev-base):${VER}\$" "$COMPOSE")"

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
assert_has "says which image and what to run" "no local image found for aidc/policy:${VER}; run 'aidc rebuild --backend docker' first" "$out"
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

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
