#!/usr/bin/env bash
# Unit test: aidc-squid-resolver (proxy/squid/aidc-squid-resolver.pl), squid's resolver on Docker,
# and squid's healthcheck (proxy/squid/healthcheck.sh), which asks it for "aidc-health".
#
# Real UDP sockets on loopback, high ports: the resolver under test, a stub upstream resolver, a
# stub for Docker's DNS (the relay containers' addresses), and a stub squid port for the
# healthcheck. All perl, as in the squid image. No container, no network beyond loopback.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/squid-resolver-$$"
PASS=0
FAIL=0
PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$SCRATCH"; }
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin"
# docker and kubectl first on PATH are stubs (this test runs neither), or it refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"

assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}

# Ports the kernel gives as free for both UDP and TCP, all held until all are chosen. (Worked out
# from the process id, they were at times another process's: a test then asked that one.)
# shellcheck disable=SC2046  # one port per word
set -- $(perl -MIO::Socket::INET -e '
    my @held; my @ports;
    while (@ports < 9) {
        my $t = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Proto => "tcp", Listen => 1) or die;
        my $u = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => $t->sockport, Proto => "udp");
        push @held, $t, $u; push @ports, $t->sockport if $u;
    }
    print "@ports\n"')
[ $# = 9 ] || { echo "could not find 9 free ports"; exit 1; }
RES=$1; UP=$2; DOCK=$3; SQ=$4; SILENT=$5; WRONG=$6; SECOND=$7; CLOSED=$8; RESET=$9

# A stub DNS server: answers A for the names in $2 ("name=ip,..."), id as asked ($3 = "wrong":
# another id), "none" for none; NXDOMAIN otherwise.
cat > "$SCRATCH/dns-stub.pl" <<'DNS_STUB_t2'
use strict; use warnings; use IO::Socket::INET;
my ($port, $map, $mode) = @ARGV; $mode //= '';
my %a = map { split /=/ } grep { length } split /,/, ($map // '');
my $s = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port, Proto => 'udp') or die "stub $port: $!";
while (1) {
    my $p = ''; my $from = $s->recv($p, 1500) or next;
    next if $mode eq 'silent';
    my $id = unpack 'n', $p; my $o = 12; my @l;
    while ((my $n = ord substr($p, $o, 1)) > 0) { push @l, substr($p, $o + 1, $n); $o += 1 + $n }
    my $q = substr($p, 12, $o + 5 - 12); my $name = lc join '.', @l;
    my $ip = $a{$name}; $id = ($id + 1) & 0xffff if $mode eq 'wrong';
    my $r = pack('n6', $id, defined $ip ? 0x8180 : 0x8183, 1, defined $ip ? 1 : 0, 0, 0) . $q;
    $r .= pack('n3Nn', 0xc00c, 1, 1, 60, 4) . pack('C4', split /\./, $ip) if defined $ip;
    $s->send($r, 0, $from);
}
DNS_STUB_t2
# A query: "<rcode> <A answers...>", or "none" when nothing came back within 4 s.
cat > "$SCRATCH/ask.pl" <<'ASK_t2'
use strict; use warnings; use IO::Socket::INET; use IO::Select;
my ($port, $name, $type) = @ARGV; $type //= 1;
my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'udp') or die;
my $q = pack('n6', 4242, 0x0100, 1, 0, 0, 0) . join('', map { chr(length) . $_ } split /\./, $name) . chr(0) . pack('n2', $type, 1);
$s->send($q);
my $r = '';
unless (IO::Select->new($s)->can_read(4) && $s->recv($r, 1500)) { print "none\n"; exit }
my ($id, $fl, $qd, $an) = unpack 'n4', $r; my $o = 12;
for (1 .. $qd) { while ((my $n = ord substr($r, $o, 1)) > 0) { $o += 1 + $n } $o += 5 }
my @ips;
for (1 .. $an) { $o += 2; my ($t, $c, $ttl, $len) = unpack 'n2Nn', substr($r, $o, 10); $o += 10;
    push @ips, join('.', unpack 'C4', substr($r, $o, 4)) if $t == 1 && $len == 4; $o += $len }
print join(' ', ($fl & 15), @ips), "\n";
ASK_t2
start() { perl "$@" >/dev/null 2>&1 & PIDS="$PIDS $!"; }

start "$SCRATCH/dns-stub.pl" "$UP" "github.com=140.82.112.3,dash.sites.example.org=203.0.113.9,evilsites.example.org=203.0.113.66"
start "$SCRATCH/dns-stub.pl" "$DOCK" "aidc-demo-egressx--sites-example-org=172.30.0.9,aidc-demo-egress-db-example=172.30.0.8"
printf '*.sites.example.org aidc-demo-egressx--sites-example-org\ndb.example aidc-demo-egress-db-example\ngone.example aidc-demo-egressx-gone-example\n' > "$SCRATCH/targets"
# One that answers nothing (an upstream that is down; a resolver that is lost).
start "$SCRATCH/dns-stub.pl" "$SILENT" "" silent
AIDC_RESOLVER_LISTEN="127.0.0.1:${RES}" AIDC_RESOLVER_UPSTREAM="127.0.0.1:${UP}" AIDC_RESOLVER_TARGETS="$SCRATCH/targets" \
    AIDC_RESOLVER_LOOKUP="127.0.0.1:${DOCK}" \
    perl "$AIDC_ROOT/proxy/squid/aidc-squid-resolver.pl" >/dev/null 2>"$SCRATCH/resolver.log" &
PIDS="$PIDS $!"
sleep 1
ask() { perl "$SCRATCH/ask.pl" "$RES" "$@"; }

echo "=== relayed names go to their relays ==="
assert_eq "a host relay: its relay container's address" "0 172.30.0.8" "$(ask db.example)"
assert_eq "a domain relay: the domain itself" "0 172.30.0.9" "$(ask sites.example.org)"
assert_eq "...and a name under it" "0 172.30.0.9" "$(ask dash.sites.example.org)"
assert_eq "...in any case" "0 172.30.0.9" "$(ask DASH.Sites.Example.org)"
assert_eq "a relay Docker has no address for: no such name, never its address outside" "3" "$(ask gone.example)"
assert_eq "a relayed name's IPv6 address: none (it would bypass the relay)" "0" "$(ask dash.sites.example.org 28)"
echo "=== everything else goes upstream ==="
assert_eq "a public name: upstream's answer" "0 140.82.112.3" "$(ask github.com)"
assert_eq "a name that only ends like a relayed domain is not one" "0 203.0.113.66" "$(ask evilsites.example.org)"
assert_eq "a name upstream does not know: its answer, no such name" "3" "$(ask nothing.example)"
echo "=== the healthcheck's name ==="
assert_eq "aidc-health: answered by the resolver itself" "0 127.0.0.1" "$(ask aidc-health)"
echo "=== live ==="
printf 'db.example aidc-demo-egressx--sites-example-org\n' > "$SCRATCH/targets.new"; mv "$SCRATCH/targets.new" "$SCRATCH/targets"
assert_eq "a changed targets file is read at the next lookup" "0 172.30.0.9" "$(ask db.example)"
assert_eq "...a relay removed goes upstream again" "0 203.0.113.9" "$(ask dash.sites.example.org)"

echo "=== upstream that does not answer: the next one ==="
AIDC_RESOLVER_LISTEN="127.0.0.1:$SECOND" AIDC_RESOLVER_UPSTREAM="127.0.0.1:${SILENT} 127.0.0.1:${UP}" \
    AIDC_RESOLVER_TARGETS="$SCRATCH/none" AIDC_RESOLVER_LOOKUP="127.0.0.1:${DOCK}" \
    perl "$AIDC_ROOT/proxy/squid/aidc-squid-resolver.pl" >/dev/null 2>&1 &
PIDS="$PIDS $!"
sleep 1
assert_eq "the first silent: the answer comes from the second" "0 140.82.112.3" "$(perl "$SCRATCH/ask.pl" $SECOND github.com)"

echo "=== squid's healthcheck ==="
cat > "$SCRATCH/squid-stub.pl" <<'SQ_STUB_t2'
use strict; use warnings; use IO::Socket::INET;
my $s = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $ARGV[0], Listen => 5, ReuseAddr => 1) or die;
while (my $c = $s->accept) { <$c>; print $c "HTTP/1.1 400 Bad Request\r\n\r\n"; close $c }
SQ_STUB_t2
start "$SCRATCH/squid-stub.pl" "$SQ"
start "$SCRATCH/dns-stub.pl" "$WRONG" "aidc-health=127.0.0.1" wrong
sleep 1
hc() { env AIDC_HEALTH_SQUID_PORT="$SQ" "$@" sh "$AIDC_ROOT/proxy/squid/healthcheck.sh" >/dev/null 2>&1; echo $?; }
assert_eq "squid answers and its resolver answers: healthy" 0 "$(hc AIDC_SQUID_RESOLVER=127.0.0.1 AIDC_HEALTH_DNS_PORT="$RES")"
assert_eq "its resolver silent: unhealthy" 1 "$(hc AIDC_SQUID_RESOLVER=127.0.0.1 AIDC_HEALTH_DNS_PORT="$SILENT")"
assert_eq "an answer to another query (another id): unhealthy" 1 "$(hc AIDC_SQUID_RESOLVER=127.0.0.1 AIDC_HEALTH_DNS_PORT="$WRONG")"
assert_eq "no resolver of the session's: only squid's port is checked" 0 "$(hc AIDC_HEALTH_DNS_PORT="$SILENT")"
# A port that takes the connection and resets it at once (squid dying as it is asked): unhealthy,
# answered as 1, never the check itself killed by the write to a closed connection.
cat > "$SCRATCH/reset-stub.pl" <<'RST_STUB_t2'
use strict; use warnings; use IO::Socket::INET; use Socket qw(SOL_SOCKET SO_LINGER);
my $s = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $ARGV[0], Listen => 5, ReuseAddr => 1) or die;
while (my $c = $s->accept) { setsockopt($c, SOL_SOCKET, SO_LINGER, pack('ii', 1, 0)); close $c }
RST_STUB_t2
start "$SCRATCH/reset-stub.pl" "$RESET"
sleep 1
assert_eq "squid's port closing the connection: unhealthy (1)" 1 "$(env AIDC_HEALTH_SQUID_PORT=$RESET sh "$AIDC_ROOT/proxy/squid/healthcheck.sh" >/dev/null 2>&1; echo $?)"
assert_eq "squid not answering: unhealthy, resolver or not" 1 "$(env AIDC_HEALTH_SQUID_PORT=$CLOSED sh "$AIDC_ROOT/proxy/squid/healthcheck.sh" >/dev/null 2>&1; echo $?)"

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
