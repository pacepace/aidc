---
schema: 1
type: fix
scope: broker-subnet
date: 2026-12-11
title: Every network aidc makes on Docker is on a fixed range, never one Docker picks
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
again, label kept. Before anything is removed or made, the subnet is checked against Docker's
other networks and the routes of the machine the daemon runs on (read there, by a one-shot
container on the host's network: the daemon may be another machine's or Docker Desktop's VM);
one that overlaps is refused, naming the setting and what holds it; Docker's pools are never
fallen back on. A setting that is not an IPv4 network's own address in CIDR form is refused
before anything is made. Kubernetes has no such step (the broker is a pod on the cluster's
network).

Tests (`tests/unit/test-docker-broker.sh`): the create args; kept when on the subnet; moved, in
order, when not (shown failing with the move disabled); a network that cannot be removed; an
overlap naming the network; another create failure; the setting; malformed settings.

Run for real on 2026-12-11 against the reference host's Docker 29.8 with throwaway names: a
network on 172.29.253.0/24 was moved to the configured 172.29.252.0/24 (label kept), a second run
kept it, and 172.30.0.0/24 was refused naming the network holding 172.30.0.0/16, making nothing.
The route read, run there: 10.23.23.0/24 and 10.42.5.0/24 named the host's VPN routes
(10.23.23.0/24, 10.42.0.0/16), 172.20.1.0/24 a Docker network, 172.29.254.0/24 nothing.

Then, on the owner's ruling (2026-12-11, "fix both in this release"), every other network aidc
makes on Docker too (NET-17). `scripts/docker/subnets.sh` holds the one rule: free /24s of
`docker_network_pool` (default 172.29.0.0/16, the user's own config), free meaning no Docker
network, no route of the daemon's machine and not claude_broker_subnet overlaps; the search
starts at a random /24 so parallel creates rarely collide. `aidc create` renders each session
network's `ipam:` block (compose.yaml.template NET_IPAM_BLOCK / EGRESS_IPAM_BLOCK); `aidc git
setup` makes aidc-git-net / aidc-git-egress on them and moves ones outside the pool.

`aidc upgrade` moves a session made before this: measured on the reference host (Docker 29.8,
compose 5.5.1), compose recreates a network whose ipam changed only on a whole-project `up`; a
`--no-deps` subset recreate fails on the other containers' endpoints and leaves the recreated
services removed. So the upgrade writes the ranges into the compose file, takes the session
down (named volumes kept), removes what is left of its networks, and brings the whole session
up. The session network is aidc-mcp's identity for the session (backend.instance_argv): a new
network has a new id, which aidc-mcp would take for a killed session, dropping its queued sends
and webhooks (core learning: a fact about one network treated as a fact about the session). So
a moved network carries the old identity in its `aidc.instance` label, aidc-mcp reads that label
before the id, and the upgrade checks it came back. The git network is the git agent's identity
the same way, and its move carries the label too.

Between the down and the up the network does not exist, and aidc-mcp takes "network not found"
for a kill (queued prompts dropped, webhooks forgotten). The move therefore writes a mark first,
`<aidc-mcp state>/moving/<session>` (common.sh `aidc_mcp_moving_mark`, through aidc-mcp's mount
when run inside it), and `turns.session_instance`, the one place every caller decides "gone",
answers "unknown" (queues held) for a missing network with a fresh mark; the move clears it when
the network is back with its identity, and a mark a failed move leaves lapses after
`MOVING_FRESH_S` (600 s). It sits in the one consumer rather than at call sites, so a caller
added later inherits it. Moving the Docker identity off the network (a state volume, as on
Kubernetes) was the other way; it changes what every existing session is known by, which is a
migration of its own, so the mark was chosen. The git container's move marks `git` the same way.

A session's live relays (`aidc egress add`) are containers outside compose, joined to its two
networks; `compose down` and the network removal detach them. The move reads them first and
joins each to the new networks after the up, under the alias it had (none for a domain), and
fails naming them when one cannot join (NET-15: relays survive an upgrade).

Only IPv4 subnets are placed and judged (`dk_network_ipv4`, `dk_network_off_pool`): a dual-stack
daemon adds an IPv6 subnet that is never inside the IPv4 pool, which would have moved a session on
every upgrade. The broker's default and reader (`DK_BROKER_SUBNET_DEFAULT`, `dk_broker_subnet`)
live in subnets.sh, which `aidc upgrade` loads without broker.sh, so the pick keeps sessions off
the same range the broker is made on.

Tests: `tests/unit/test-docker-subnets.sh` (the pick, settings, identity, the compose edit; the
route and broker exclusions shown failing when removed), `test-docker-upgrade.sh` (the move:
down then whole up, ranges in the pool, identity kept, no move when already in the pool, the
failure paths), `test-docker-git.sh` (made on the pool, moved with identity), mcp
`test_backend.py` (the identity template), `test_tools.py` (missing while marked is not gone; a
stale mark lapses). The upgrade test also holds the mark present at the down and cleared after,
the relays joined after the up with their alias, a relay that cannot join failing the upgrade, and
a dual-stack network in the pool left alone; the git test the mark and the dual-stack case. Real Docker: the identity template on 29.8 gives the
label when set and the id otherwise.

## Consumer note
After updating: `aidc rebuild`, `aidc mcp stop` and `aidc mcp start` first (an older MCP server
takes a moved session for a new one), then on each Docker machine `aidc upgrade <session>` for
each session made before this (it goes down and comes back), `aidc git setup` if the git
container is used, and `aidc claude broker start` if the broker runs.
