---
schema: 1
type: fix
scope: broker-subnet
date: 2026-12-11
title: The Docker broker's network is made on a fixed subnet, never a range Docker picks
---
`dk_broker_start` (`scripts/docker/broker.sh`) made `aidc-claude-broker-net` with no subnet, so
Docker chose one from its address pools. On a host whose 172.x pools were already in use it chose
192.168.16.0/20, which covers the owner's 192.168.23.0/24, and the host then routed that LAN into
the broker's bridge and lost its own devices (found 2026-11-29 network made, diagnosed
2026-12-11). Root cause: a network made for aidc took its range from Docker's defaults, which
include 192.168.0.0/16; nothing said the broker's range must stay off the machine's networks.

`dk_broker_network` now makes it with `--subnet`, from `claude_broker_subnet` in the user's own
config (not a repo's) or the default 172.29.254.0/24, inside 172.16.0.0/12 and high in it (a stock
daemon fills 172.17 upward; on the reference host 172.17-172.27 and 172.30 were taken). A
network on any other range is moved: the broker's container removed, the network removed and made
again, label kept. A subnet another Docker network overlaps is refused, naming the setting and
that network; Docker's pools are never fallen back on. A setting that is not an IPv4 CIDR is
refused before anything is made. Kubernetes has no such step (the broker is a pod on the cluster's
network).

Tests (`tests/unit/test-docker-broker.sh`): the create args; kept when on the subnet; moved, in
order, when not (shown failing with the move disabled); a network that cannot be removed; an
overlap naming the network; another create failure; the setting; malformed settings.

Run for real on 2026-12-11 against the reference host's Docker 29.8 with throwaway names: a
network on 172.29.253.0/24 was moved to the configured 172.29.252.0/24 (label kept), a second run
kept it, and 172.30.0.0/24 was refused naming the network holding 172.30.0.0/16, making nothing.

Not changed, noted: a session's own compose networks also take Docker's pools.

## Consumer note
After updating, run `aidc claude broker start` on each Docker machine whose broker runs: it moves
the network to 172.29.254.0/24 (or `claude_broker_subnet`).
