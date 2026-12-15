#!/bin/sh
# Squid healthcheck: verify the proxy answers on port 3128.
# Used by docker-compose healthcheck (and gated on by `aidc create`, which
# hard-fails the session if squid never reports healthy).
#
# Implemented in perl rather than bash. The ubuntu/squid:7.x base is a chiselled
# Rock -- it ships no bash, so the previous `exec 3<>/dev/tcp/127.0.0.1/3128`
# bashism has nothing to run on. perl IS in the base image (squid's own helper
# programs are perl), and IO::Socket::INET is core, so this adds no packages and
# no attack surface to a security-critical sidecar.
#
# Semantics are unchanged from the bash version: connect, send a request line,
# read the first response line, succeed only on an HTTP/ status line. The alarm
# bounds the read -- IO::Socket::INET's Timeout covers connect() only, and a
# squid that accepts the connection then wedges must read as UNHEALTHY, not hang
# until docker's own timeout kills us with an ambiguous result.
set -eu

# With the session's resolver (AIDC_SQUID_RESOLVER), it must answer too: a squid that cannot
# resolve serves nothing. It is asked for "aidc-health", a name it answers itself (both
# aidc-squid-resolver and aidc-names), so this tests the resolver and not the resolvers upstream.
# Any answer with the query's id will do. (AIDC_HEALTH_DNS_PORT and AIDC_HEALTH_SQUID_PORT are for
# tests/unit/test-squid-entrypoint.sh.)
if [ -n "${AIDC_SQUID_RESOLVER:-}" ]; then
    AIDC_SQUID_RESOLVER="$AIDC_SQUID_RESOLVER" perl -MIO::Socket::INET -e '
        $SIG{ALRM} = sub { exit 1 };
        alarm 3;
        my $s = IO::Socket::INET->new(PeerAddr => $ENV{AIDC_SQUID_RESOLVER}, PeerPort => ($ENV{AIDC_HEALTH_DNS_PORT} || 53), Proto => "udp") or exit 1;
        # id 0x6169, recursion desired, one question: "aidc-health" A IN
        my $q = pack("n6", 0x6169, 0x0100, 1, 0, 0, 0) . chr(11) . "aidc-health" . chr(0) . pack("n2", 1, 1);
        $s->send($q) or exit 1;
        my $a;
        defined $s->recv($a, 512) or exit 1;
        exit(length($a) >= 12 && unpack("n", $a) == 0x6169 ? 0 : 1);
    ' || exit 1
fi

exec perl -MIO::Socket::INET -e '
    $SIG{ALRM} = sub { exit 1 };
    # A port that takes the connection and closes it is unhealthy (1), not a death by SIGPIPE.
    $SIG{PIPE} = "IGNORE";
    alarm 3;
    my $sock = IO::Socket::INET->new(
        PeerAddr => "127.0.0.1",
        PeerPort => ($ENV{AIDC_HEALTH_SQUID_PORT} || 3128),
        Proto    => "tcp",
        Timeout  => 3,
    ) or exit 1;
    print $sock "GET / HTTP/1.0\r\n\r\n";
    my $line = <$sock>;
    exit(defined($line) && $line =~ m{^HTTP/} ? 0 : 1);
'
