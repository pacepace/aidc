#!/usr/bin/env bash
# Unit tests for `aidc egress` replacing a live relay (scripts/cmd-egress.sh, NET-15).
#
# Adding or removing a port re-makes the host's live relay, and the old one has to go
# first (one relay per host name). What must hold when that goes wrong:
#   - anything checkable beforehand (the audit dir) is checked BEFORE the old relay is
#     removed, so a failure there changes nothing;
#   - if the new relay still fails to start, the error names the ports that were
#     relayed and are now lost, and passes docker's own error through.
# A real daemon cannot be made to fail on cue, so docker is a fake on PATH that answers
# the few calls cmd-egress makes and logs each one.
#
# Hygiene: scratch under tests/scratch, removed on exit. No Docker, no network.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/egress-live-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home"
# docker and kubectl first on PATH are stubs (the fake docker below), or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"

eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc (want '$want', got '$got')"; FAIL=$((FAIL + 1))
    fi
}
has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: $desc (no '$needle' in: $hay)"; FAIL=$((FAIL + 1)) ;;
    esac
}
hasnt() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  FAIL: $desc ('$needle' in: $hay)"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

# The fake: session s1 exists, its host 10.1.2.3 has a live relay on $FAKE_PORTS, the audit
# dir is $FAKE_AUDIT (empty = cannot be found), and `network connect` fails.
cat > "$SCRATCH/bin/docker" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in
    info) exit 0 ;;
    ps)
        case "$*" in
            *label=aidc.egress*) printf 'aidc-s1-egressx-%s|adhoc|%s|%s|%s|running\n' "$(printf %s "$FAKE_HOST" | tr . -)" "$FAKE_HOST" "$FAKE_IP" "$FAKE_PORTS" ;;
            *) printf 'abc123\n' ;;
        esac ;;
    inspect)
        case "$*" in
            *aidc-s1-audit*) printf '%s' "$FAKE_AUDIT" ;;
            *"aidc-s1-squid --format {{range .Config.Env}}"*) [ "${FAKE_NO_NAMES:-}" = 1 ] || echo AIDC_SQUID_SELF_RESOLVER=1 ;;
            *aidc-mcp*) exit 1 ;;
            *) exit 0 ;;
        esac ;;
    image) exit 0 ;;
    run) printf 'newid\n' ;;
    rm) exit 0 ;;
    network)
        [ "${FAKE_JOIN_OK:-}" = 1 ] && exit 0
        printf 'Error response from daemon: fake join failure\n' >&2
        exit 1 ;;
    exec) [ "$2" = -i ] && cat > "$FAKE_TARGETS"; exit 0 ;;
    *) exit 0 ;;
esac
FAKE
chmod +x "$SCRATCH/bin/docker"

egress() {
    # $1 = audit dir the fake reports; the rest = aidc egress args. Prints "rc|output".
    local audit="$1" out rc=0
    shift
    : > "$SCRATCH/log"
    out=$(env -i PATH="$SCRATCH/bin:$PATH" HOME="$SCRATCH/home" \
        AIDC_ROOT="$AIDC_ROOT" AIDC_SCRIPTS="$AIDC_ROOT/scripts" AIDC_VERSION_TAG=v0.0.0 \
        FAKE_LOG="$SCRATCH/log" FAKE_AUDIT="$audit" FAKE_PORTS="${FAKE_PORTS:-5432}" \
        FAKE_HOST="${FAKE_HOST:-10.1.2.3}" FAKE_IP="${FAKE_IP:-10.1.2.3}" \
        FAKE_JOIN_OK="${FAKE_JOIN_OK:-}" FAKE_TARGETS="$SCRATCH/targets" FAKE_NO_NAMES="${FAKE_NO_NAMES:-}" \
        bash "$AIDC_ROOT/scripts/cmd-egress.sh" "$@" 2>&1) || rc=$?
    printf '%s|%s' "$rc" "$out"
}

echo "=== aidc egress: replacing a live relay ==="

got=$(egress "" s1 add 10.1.2.3:6379)
eq "no audit dir: the add fails" "1" "${got%%|*}"
has "and says nothing changed" "nothing changed" "$got"
hasnt "and the old relay was not removed" "rm -f aidc-s1-egressx-10-1-2-3" "$(cat "$SCRATCH/log")"

got=$(egress /audit s1 add 10.1.2.3:6379)
eq "a failed start: the add fails" "1" "${got%%|*}"
has "docker's own error is shown" "fake join failure" "$got"
has "the port that was relayed and is now lost is named" "port(s) 5432 are no longer relayed" "$got"
# The old relay's removal logs the same line, so look only after the failed join.
eq "the half-made relay is removed after the failed join" "1" \
    "$(awk '/^network connect/ { after = 1; next } after && /^rm -f aidc-s1-egressx-10-1-2-3/ { n++ } END { print n + 0 }' "$SCRATCH/log")"

# Removing 5432 from a relay that also carries 6379: only 6379 was meant to stay.
got=$(FAKE_PORTS="5432 6379" egress /audit s1 rm 10.1.2.3:5432)
eq "a failed rm restart fails" "1" "${got%%|*}"
has "and names only the port meant to stay" "port(s) 6379 are no longer relayed" "$got"

echo "=== aidc egress: a domain relay, and squid's resolver told (owner ruling 2026-12-04) ==="
# This machine resolves the names (getent is a stub: sites.example.org is 10.9.9.9,
# db.example.org 10.9.9.10, self.example.org loopback, as /etc/hosts names this machine), and
# sends from 10.9.9.1 (ip is a stub).
printf '#!/bin/sh\ncase "$2" in sites.example.org) echo "10.9.9.9 STREAM $2" ;; db.example.org) echo "10.9.9.10 STREAM $2" ;; self.example.org) echo "127.0.1.1 STREAM $2" ;; *) exit 2 ;; esac\n' > "$SCRATCH/bin/getent"
printf '#!/bin/sh\n[ "$1 $2 $3" = "-4 route get" ] && echo "$4 via 10.9.9.254 dev eth0 src 10.9.9.1 uid 1000"\n' > "$SCRATCH/bin/ip"
chmod +x "$SCRATCH/bin/getent" "$SCRATCH/bin/ip"
stub_uname_linux "$SCRATCH/bin"
got=$(FAKE_JOIN_OK=1 egress /audit s1 add '*.sites.example.org:443')
eq "a domain relay is added" "0" "${got%%|*}"
log=$(cat "$SCRATCH/log")
has "...to the address of the domain's own name, on that port" "TCP:10.9.9.9:443" "$log"
has "...labelled with the domain" "aidc.egress.host=*.sites.example.org" "$log"
has "...joined to the session's network" "network connect aidc-s1-net aidc-s1-egressx--sites-example-org" "$log"
hasnt "...with no alias (Docker's DNS has no form for every name under a domain)" "--alias" "$(grep '^network connect' "$SCRATCH/log")"
has "...and the relays are told to squid's resolver" "exec -i -u 0 aidc-s1-squid perl -e" "$log"
has "...each by the name the session uses, to its relay container" \
    "aidc-s1-egress-10-1-2-3 aidc-s1-egressx-10-1-2-3" "$(cat "$SCRATCH/targets")"
got=$(FAKE_JOIN_OK=1 egress /audit s1 add db.example.org:5432)
has "a host relay keeps its name on the session's network" "network connect --alias db.example.org aidc-s1-net aidc-s1-egressx-db-example-org" "$(cat "$SCRATCH/log")"
got=$(FAKE_JOIN_OK=1 FAKE_PORTS=443 FAKE_HOST=sites.example.org FAKE_IP=10.9.9.9 egress /audit s1 add sites.example.org:443)
has "a name whose address is the same: nothing to do" "already relayed" "$got"
got=$(FAKE_JOIN_OK=1 FAKE_PORTS="443 8443" FAKE_HOST=sites.example.org FAKE_IP=10.9.9.8 egress /audit s1 add sites.example.org:443)
has "a name that is at another address now is relayed there" "TCP:10.9.9.9:443" "$(cat "$SCRATCH/log")"
has "...with the ports it had" "TCP:10.9.9.9:8443" "$(cat "$SCRATCH/log")"
rm -f "$SCRATCH/targets"
got=$(FAKE_JOIN_OK=1 egress /audit s1 add self.example.org:443)
eq "a name for this machine (loopback in /etc/hosts) is relayed" "0" "${got%%|*}"
has "...to this machine's own address, not loopback (from the relay that is the relay itself)" "TCP:10.9.9.1:443" "$(cat "$SCRATCH/log")"
has "...saying so" "self.example.org is this machine (127.0.1.1): relayed to 10.9.9.1" "$got"
got=$(FAKE_JOIN_OK=1 FAKE_PORTS="5432 6379" egress /audit s1 rm 10.1.2.3:5432)
eq "rm: done" "0" "${got%%|*}"
has "...and the resolver told" "exec -i -u 0 aidc-s1-squid perl -e" "$(cat "$SCRATCH/log")"
got=$(FAKE_JOIN_OK=1 egress /audit s1 clear)
has "clear: the resolver told too" "exec -i -u 0 aidc-s1-squid perl -e" "$(cat "$SCRATCH/log")"
got=$(FAKE_JOIN_OK=1 FAKE_NO_NAMES=1 egress /audit s1 add db.example.org:5433)
eq "a session made before squid had its resolver: the relay still works" "0" "${got%%|*}"
has "...and it says how to have it through the proxy too" "aidc upgrade s1 gives it one" "$got"
hasnt "...writing nothing into a container that is not there" "exec -i -u 0 aidc-s1-squid" "$(cat "$SCRATCH/log")"

echo
echo "egress live: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
