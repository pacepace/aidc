#!/usr/bin/env bash
# Unit test: aidc-names (proxy/forwarder/aidc-names.sh), a Kubernetes session's names in its proxy
# pod. It runs dnsmasq as squid's resolver (127.0.0.1, other names passed upstream) and as the dev
# pod's nameserver (no upstream), serving the names aidc writes; a domain relay becomes a dnsmasq
# option, and dnsmasq is restarted when the domains change.
#
# dnsmasq is a stub: it records its arguments and the options file it was given, then waits. No
# container, no network.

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
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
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
chmod +x "$SCRATCH/bin/dnsmasq"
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
assert_has "...and the healthcheck's name answered by itself (it tests this resolver, not upstream)" --host-record=aidc-health,127.0.0.1 "$resolver"
assert_has "...the same names" "address=/sites.example.org/10.45.1.2" "$resolver"
assert_has "...and the same folder" "--hostsdir=$SCRATCH/names" "$resolver"
printf '10.45.1.3 other.example.org\n' > "$SCRATCH/names/relay/domains"
runs_wait 4
assert_has "a changed domain list: both are started again with it" "address=/other.example.org/10.45.1.3" \
    "$(run_with --except-interface=lo)"
assert_has "..." "address=/other.example.org/10.45.1.3" "$(run_with --listen-address=127.0.0.1)"
assert_not_has "...without the old one" "sites" "$(run_with --listen-address=127.0.0.1)"
stop

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
