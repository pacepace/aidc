#!/usr/bin/env bash
# Unit test: aidc-names (proxy/forwarder/aidc-names.sh), a session's names beside its squid. It
# runs dnsmasq as squid's resolver (127.0.0.1, other names passed upstream) and, on Kubernetes, as
# the dev pod's nameserver (no upstream), serving the names aidc writes; a domain relay and a
# Docker relay's target become dnsmasq options, and dnsmasq is restarted when they change.
#
# dnsmasq and nslookup are stubs: dnsmasq records its arguments and the options file it was given,
# then waits; nslookup answers for one relay container. No container, no network.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/aidc-names-$$"
PASS=0
FAIL=0
RUNNER=""
cleanup() {
    [ -z "$RUNNER" ] || kill "$RUNNER" 2>/dev/null
    for f in "$SCRATCH"/pids/*; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done
    rm -rf "$SCRATCH"
}
trap cleanup EXIT INT TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/names/relay" "$SCRATCH/tmp" "$SCRATCH/pids" "$SCRATCH/runs"
# docker and kubectl first on PATH are stubs (this test runs neither), or it refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"

assert_has() {
    case "$3" in *"$2"*) echo "  PASS: $1"; PASS=$((PASS + 1)) ;;
    *) echo "  FAIL: $1 (no '$2' in:"; printf '%s\n' "$3" | sed 's/^/      /'; echo "    )"; FAIL=$((FAIL + 1)) ;; esac
}
assert_not_has() {
    case "$3" in *"$2"*) echo "  FAIL: $1 ('$2' present in: $3)"; FAIL=$((FAIL + 1)) ;;
    *) echo "  PASS: $1"; PASS=$((PASS + 1)) ;; esac
}
assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}

# dnsmasq: one file per start in runs/ (its arguments, a line each, then the options file it was
# given after "--"), then wait until killed.
cat > "$SCRATCH/bin/dnsmasq" <<'STUB_DNSMASQ_g2'
#!/bin/sh
# Named by its time and pid: two start together, and the latest is the last in name order.
f="$S/runs/$(date +%s%N)-$$"
conf=""
for a in "$@"; do printf '%s\n' "$a"; case "$a" in --conf-file=*) conf="${a#--conf-file=}" ;; esac; done > "$f.tmp"
{ echo --; [ -z "$conf" ] || cat "$conf"; } >> "$f.tmp"
mv "$f.tmp" "$f"
echo $$ > "$S/pids/$$"
exec sleep 300
STUB_DNSMASQ_g2
# nslookup <name> 127.0.0.11: busybox's form, for the relay container aidc-demo-egressx--sites-example-org
# (and aidc-demo-egress-db-example).
cat > "$SCRATCH/bin/nslookup" <<'STUB_NSLOOKUP_g2'
#!/bin/sh
[ "$2" = 127.0.0.11 ] || exit 1
printf 'Server:\t\t127.0.0.11\nAddress:\t127.0.0.11:53\n\nNon-authoritative answer:\n'
case "$1" in
    aidc-demo-egressx--sites-example-org) printf 'Name:\t%s\nAddress: 172.30.0.9\n' "$1" ;;
    aidc-demo-egress-db-example) printf 'Name:\t%s\nAddress: 172.30.0.8\n' "$1" ;;
    *) exit 1 ;;
esac
STUB_NSLOOKUP_g2
# socat (the follow check): answers while $S/squid-up exists.
printf '#!/bin/sh\n[ -e "$S/squid-up" ]\n' > "$SCRATCH/bin/socat"
chmod +x "$SCRATCH/bin/dnsmasq" "$SCRATCH/bin/nslookup" "$SCRATCH/bin/socat"
export S="$SCRATCH"

start() {
    env -i PATH="$SCRATCH/bin:/usr/bin:/bin" S="$SCRATCH" AIDC_NAMES_DIR="$SCRATCH/names" AIDC_NAMES_TMP="$SCRATCH/tmp" "$@" \
        sh "$AIDC_ROOT/proxy/forwarder/aidc-names.sh" >/dev/null 2>&1 &
    RUNNER=$!
}
stop() {
    kill "$RUNNER" 2>/dev/null; wait "$RUNNER" 2>/dev/null; RUNNER=""
    for f in "$SCRATCH"/pids/*; do [ -f "$f" ] && { kill "$(cat "$f")" 2>/dev/null; rm -f "$f"; }; done
    rm -f "$SCRATCH"/runs/*
}
# runs_wait <n>: until <n> dnsmasq have started (10 s at most).
runs_wait() {
    local i=0
    while [ "$(ls "$SCRATCH/runs" | grep -cv tmp)" -lt "$1" ] && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
}
# run_with <flag>: the arguments and options of the latest start that has <flag>.
run_with() {
    local f last=""
    for f in "$SCRATCH"/runs/[0-9]*; do grep -qx -- "$1" "$f" 2>/dev/null && last="$f"; done
    [ -n "$last" ] && cat "$last"
}

echo "=== on Kubernetes: the dev pod's nameserver and squid's resolver ==="
printf '10.45.1.1 db.example\n' > "$SCRATCH/names/hosts"
printf '10.45.1.2 sites.example.org\n' > "$SCRATCH/names/relay/domains"
start AIDC_NAMES_SESSION=1 AIDC_RESOLVER_UPSTREAM="9.9.9.9 149.112.112.112"
runs_wait 2
session=$(run_with --except-interface=lo)
resolver=$(run_with --listen-address=127.0.0.1)
assert_has "the dev pod's: no upstream" --no-resolv "$session"
assert_not_has "...and no server to pass a name on to" --server "$session"
assert_has "...not the pod's own hosts file" --no-hosts "$session"
assert_has "...the names folder aidc writes" "--hostsdir=$SCRATCH/names" "$session"
assert_has "...a domain relay: the domain and every name under it, at its relay" "address=/sites.example.org/10.45.1.2" "$session"
assert_has "squid's: on the pod's loopback only" --interface=lo "$resolver"
assert_has "...every other name passed on upstream" "--server=9.9.9.9
--server=149.112.112.112" "$resolver"
assert_has "...no IPv6 answers (a relayed name's address outside would bypass its relay)" --filter-AAAA "$resolver"
assert_has "...the same names" "address=/sites.example.org/10.45.1.2" "$resolver"
assert_has "...and the same folder" "--hostsdir=$SCRATCH/names" "$resolver"
printf '10.45.1.3 other.example.org\n' > "$SCRATCH/names/relay/domains"
runs_wait 4
assert_has "a changed domain list: both are started again with it" "address=/other.example.org/10.45.1.3" \
    "$(run_with --except-interface=lo)"
assert_has "..." "address=/other.example.org/10.45.1.3" "$(run_with --listen-address=127.0.0.1)"
assert_not_has "...without the old one" "sites" "$(run_with --listen-address=127.0.0.1)"
stop

echo "=== on Docker: squid's resolver only, a relay's address asked of Docker's DNS ==="
rm -f "$SCRATCH/names/hosts" "$SCRATCH/names/relay/domains"
printf '*.sites.example.org aidc-demo-egressx--sites-example-org\ndb.example aidc-demo-egress-db-example\ngone.example aidc-demo-egressx-gone-example\n' \
    > "$SCRATCH/names/relay/targets"
start AIDC_RESOLVER_UPSTREAM="127.0.0.11"
runs_wait 1
sleep 1
assert_eq "one dnsmasq: no dev-pod nameserver on Docker" 1 "$(ls "$SCRATCH/runs" | grep -cv tmp)"
resolver=$(run_with --listen-address=127.0.0.1)
assert_has "a domain relay's names go to its relay container" "address=/sites.example.org/172.30.0.9" "$resolver"
assert_has "a host relay's name too, that name only" "host-record=db.example,172.30.0.8" "$resolver"
assert_has "a relay Docker's DNS does not know gets no answer, never its address outside (passed upstream)" "$(printf '%s\n' "$resolver" | grep -x 'address=/gone.example/')" "$resolver"
assert_has "other names go to Docker's DNS (the session's own resolvers behind it)" "--server=127.0.0.11" "$resolver"
stop


echo "=== on Docker: it follows squid's network namespace ==="
rm -f "$SCRATCH/names/relay/targets" "$SCRATCH/squid-up"
start AIDC_RESOLVER_UPSTREAM="127.0.0.11" AIDC_NAMES_FOLLOW=127.0.0.1:3128
sleep 7
assert_eq "squid not yet up: it waits, it does not exit" yes "$(kill -0 "$RUNNER" 2>/dev/null && echo yes || echo no)"
touch "$SCRATCH/squid-up"; sleep 3; rm -f "$SCRATCH/squid-up"
i=0; while kill -0 "$RUNNER" 2>/dev/null && [ $i -lt 60 ]; do sleep 0.25; i=$((i + 1)); done
wait "$RUNNER" 2>/dev/null; rc=$?
assert_eq "squid seen, then gone three checks in a row: it exits, to be started again in squid's new namespace" 1 "$rc"
RUNNER=""
stop

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
