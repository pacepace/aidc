#!/usr/bin/perl
# aidc-squid-resolver: squid's resolver on Docker, run inside the squid container by its
# entrypoint (AIDC_SQUID_SELF_RESOLVER=1), so it lives and dies with squid: one container, one
# network namespace, nothing to keep in step (on Kubernetes the names container serves squid from
# the same pod instead, proxy/forwarder/aidc-names.sh).
#
# A session's HTTP clients go through squid, so a host relayed with `aidc egress add` must resolve
# in squid to its relay, not to its address outside (owner ruling 2026-12-04). This answers, on
# 127.0.0.1:53 (UDP):
#   - a relayed name (a line "<name> <relay container>" of the targets file; "*.<domain>" covers
#     the domain and every name under it): the relay container's IPv4 address, asked of Docker's
#     DNS (127.0.0.11); no answer while Docker has none for it, never its address outside. Only
#     A: the session is IPv4, and an IPv6 address outside would bypass the relay.
#   - "aidc-health": 127.0.0.1, for squid's healthcheck (it tests this resolver, not upstream).
#   - every other name: forwarded as asked to the upstream resolvers, in turn (Quad9, or Docker's
#     DNS when the session has its own servers), each "<ipv4>" or "<ipv4>:<port>".
# The targets file is read again whenever it changes, so egress add and rm are live.
#
# Core Perl only (the squid image has perl and nothing else to run).

use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;

my $listen  = $ENV{AIDC_RESOLVER_LISTEN}   // '127.0.0.1:53';
my @up      = split ' ', ($ENV{AIDC_RESOLVER_UPSTREAM} // '9.9.9.9 149.112.112.112');
my $targets = $ENV{AIDC_RESOLVER_TARGETS}  // '/var/aidc/names/relay/targets';
my $lookup  = $ENV{AIDC_RESOLVER_LOOKUP}   // '127.0.0.11:53';
my $timeout = 2;
$| = 1;

my ($lhost, $lport) = split /:/, $listen;
my $srv = IO::Socket::INET->new(LocalAddr => $lhost, LocalPort => $lport, Proto => 'udp')
    or die "aidc-squid-resolver: cannot listen on $listen: $!\n";
my $fwd = IO::Socket::INET->new(Proto => 'udp') or die "aidc-squid-resolver: no upstream socket: $!\n";
my $sel = IO::Select->new($srv, $fwd);
print STDERR "aidc-squid-resolver: on $listen, upstream @up\n";

# The relayed names, read again when the file changes.
my ($seen, %exact, %domain) = ('');
sub load {
    my @st = stat $targets;
    my $id = @st ? "$st[1]:$st[7]:$st[9]" : 'none';
    return if $id eq $seen;
    my (%e, %d);
    if (@st && open my $fh, '<', $targets) {
        while (<$fh>) {
            my ($n, $c) = split;
            next unless defined $c;
            $n = lc $n;
            if ($n =~ /^\*\.(.+)$/) { $d{$1} = $c } else { $e{$n} = $c }
        }
        close $fh;
    }
    %exact = %e; %domain = %d; $seen = $id;
    printf STDERR "aidc-squid-resolver: %d relayed name(s), %d domain(s)\n", scalar(keys %e), scalar(keys %d);
}

# The relay container a name goes to, or undef.
sub relay_for {
    my $n = shift;
    return $exact{$n} if exists $exact{$n};
    my @l = split /\./, $n;
    for my $i (0 .. $#l) {
        my $d = join '.', @l[$i .. $#l];
        return $domain{$d} if exists $domain{$d};
    }
    return undef;
}

sub qname_of {
    my ($pkt) = @_;
    my ($off, @labels) = (12);
    while ($off < length $pkt) {
        my $len = ord substr($pkt, $off, 1);
        $off++;
        last if $len == 0;
        return () if $len > 63 || $off + $len > length $pkt;
        push @labels, substr($pkt, $off, $len);
        $off += $len;
    }
    return () if $off + 4 > length $pkt;
    my ($qtype) = unpack 'n', substr($pkt, $off, 2);
    return (lc(join '.', @labels), $qtype, $off + 4);
}

sub encode_name { join('', map { chr(length $_) . $_ } split /\./, shift) . chr(0) }

# A reply to $q: its question, with an A answer for $ip, or none; rcode 3 (no such name) when
# $nx. Recursion available, authoritative off.
sub reply {
    my ($q, $qend, $ip, $nx) = @_;
    my ($id, $flags) = unpack 'n2', $q;
    my $an = defined $ip ? 1 : 0;
    my $hdr = pack 'n6', $id, 0x8180 | ($flags & 0x0100) | ($nx ? 3 : 0), 1, $an, 0, 0;
    my $body = substr($q, 12, $qend - 12);
    $body .= pack('n', 0xc00c) . pack('n2', 1, 1) . pack('N', 5) . pack('n', 4) . pack('C4', split /\./, $ip) if $an;
    return $hdr . $body;
}

# The IPv4 address Docker's DNS gives a container (cached 5 s), or undef.
my %cache;
sub container_ip {
    my $c = shift;
    my $now = time;
    return $cache{$c}[0] if $cache{$c} && $cache{$c}[1] > $now;
    my ($h, $p) = split /:/, $lookup;
    my $s = IO::Socket::INET->new(PeerAddr => $h, PeerPort => $p, Proto => 'udp') or return undef;
    my $id = int rand 65536;
    $s->send(pack('n6', $id, 0x0100, 1, 0, 0, 0) . encode_name($c) . pack('n2', 1, 1));
    my $r = '';
    my $ip;
    if (IO::Select->new($s)->can_read(1) && defined $s->recv($r, 1500) && length $r >= 12
            && unpack('n', $r) == $id) {
        my (undef, undef, $qd, $ans) = unpack 'n4', $r;
        my $off = 12;
        for (1 .. $qd) { $off = skip_name($r, $off) + 4 }
        for (1 .. $ans) {
            $off = skip_name($r, $off);
            last if $off + 10 > length $r;
            my ($type, $class, $ttl, $rdlen) = unpack 'n2Nn', substr($r, $off, 10);
            $off += 10;
            if ($type == 1 && $rdlen == 4) { $ip = join '.', unpack 'C4', substr($r, $off, 4); last }
            $off += $rdlen;
        }
    }
    $cache{$c} = [$ip, $now + 5];
    return $ip;
}
sub skip_name {
    my ($p, $o) = @_;
    while ($o < length $p) {
        my $l = ord substr($p, $o, 1);
        return $o + 2 if ($l & 0xc0) == 0xc0;
        $o += 1 + $l;
        return $o if $l == 0;
    }
    return $o;
}

# Forwarded queries waiting for an upstream answer: our id -> [client, their id, query, deadline,
# next upstream, the upstream's address]. An answer is taken only from the upstream it was asked of.
my %pending;
my $next_id = int rand 65536;
sub forward {
    my ($key, $client, $q, $i) = @_;
    if ($i > $#up) {
        my ($cid) = unpack 'n', $q;
        my ($flags) = unpack 'x2n', $q;
        $srv->send(pack('n6', $cid, 0x8182 | ($flags & 0x0100), 0, 0, 0, 0), 0, $client);
        delete $pending{$key};
        return;
    }
    my $id = $key // (($next_id = ($next_id + 1) & 0xffff));
    my ($uh, $up_port) = split /:/, $up[$i];
    my $addr = sockaddr_in($up_port || 53, inet_aton($uh));
    $pending{$id} = [$client, unpack('n', $q), $q, time + $timeout, $i + 1, $addr];
    $fwd->send(pack('n', $id) . substr($q, 2), 0, $addr);
}

while (1) {
    for my $s ($sel->can_read(0.5)) {
        my $pkt = '';
        my $from = $s->recv($pkt, 4096);
        next unless defined $from && length $pkt >= 12;
        if ($s == $fwd) {
            my $id = unpack 'n', $pkt;
            my $p = $pending{$id} or next;
            next unless $from eq $p->[5];
            delete $pending{$id};
            $srv->send(pack('n', $p->[1]) . substr($pkt, 2), 0, $p->[0]);
            next;
        }
        my ($name, $qtype, $qend) = qname_of($pkt);
        next unless defined $name;
        load();
        if ($name eq 'aidc-health') {
            $srv->send(reply($pkt, $qend, $qtype == 1 ? '127.0.0.1' : undef, 0), 0, $from);
            next;
        }
        my $c = relay_for($name);
        if (defined $c) {
            my $ip = $qtype == 1 ? container_ip($c) : undef;
            # No address yet: no such name, rather than its address outside.
            $srv->send(reply($pkt, $qend, $ip, $qtype == 1 && !defined $ip), 0, $from);
            next;
        }
        forward(undef, $from, $pkt, 0);
    }
    my $now = time;
    for my $id (keys %pending) {
        my $p = $pending{$id};
        forward($id, $p->[0], $p->[2], $p->[4]) if $p->[3] <= $now;
    }
}
