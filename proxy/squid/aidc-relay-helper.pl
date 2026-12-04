#!/usr/bin/perl
# aidc-relay-helper: answers squid's "is this destination one of the session's relays?"
# (NET-15), through squid's external_acl_type hook.
#
# A session's HTTP clients go through squid, and squid refuses private destinations, so a
# destination relayed with `aidc egress add` was reachable only by clients that ignore the proxy
# settings (owner ruling 2026-12-04). squid now lets a relayed name through, and resolves it
# through the session's own resolver, which answers it with the relay's address: the connection
# goes to the relay, which goes only to the one address and port it was made for and logs it.
#
# The list is a file aidc writes as relays come and go, one name a line: a host ("db.example")
# or a domain with every name under it ("*.example.org", which also covers example.org). It is
# read again whenever it changes, so `aidc egress add` and `rm` are live; a missing file is no
# relays.
#
# Protocol (concurrency > 0): squid writes "<channel-id> <host> -", one per line; the answer is
# "<channel-id> OK" (relayed: the acl matches, the request is allowed) or "<channel-id> ERR".

use strict;
use warnings;

$| = 1;

my $list = $ARGV[0] // '/var/aidc/names/relay/relays';
my ($seen, %exact, @domains) = ('');

sub current {
    my @st = stat $list;
    my $id = @st ? "$st[0]:$st[1]:$st[9]:$st[7]" : 'none';
    return if $id eq $seen;
    my (%e, @d);
    if (@st && open my $fh, '<', $list) {
        while (my $line = <$fh>) {
            $line =~ s/\s+//g;
            $line = lc $line;
            next unless length $line;
            if ($line =~ /^\*\.(.+)$/) { push @d, $1 } else { $e{$line} = 1 }
        }
        close $fh;
    } elsif (@st) {
        warn "aidc-relay-helper: cannot open $list: $!; still answering from the last list read\n";
        return;
    }
    (%exact, @domains) = ();
    %exact = %e;
    @domains = @d;
    $seen = $id;
}

sub relayed {
    my $host = lc shift;
    $host =~ s/\.$//;
    return 1 if $exact{$host};
    for my $d (@domains) {
        return 1 if $host eq $d || substr($host, -length($d) - 1) eq ".$d";
    }
    return 0;
}

while (my $request = <STDIN>) {
    chomp $request;
    my ($channel, $host) = split ' ', $request;
    next unless defined $channel;
    current();
    print defined $host && length $host && relayed($host) ? "$channel OK\n" : "$channel ERR\n";
}
