# Network access

## Reaching what's running inside

Dev work happens inside the container. **Testing what you built** — pointing a host browser at the web app, hitting an API from a host CLI tool — that's where you need a path from your host through to the container. Two ways:

**Declared ports** (set at create time, ride in the compose stack, survive restart):

```bash
aidc create my-feature --port 3000 --port 8080:80
```

`--port N` shorthand publishes `localhost:N` → `dev:N`. `--port H:C` lets you remap. Repeatable. You can also list them in your `~/.config/aidc/config.yaml` (a repo's `.aidc/config.yaml` needs `--trust-repo-config` for this; see [Config](config.md)):

```yaml
ports:
  - 3000
  - "8080:80"
```

**Adhoc ports** (turn on / off live, no restart needed) — recommended for the "I just decided to expose this" case:

```bash
aidc proxy my-feature add 3000          # localhost:3000 -> dev:3000
aidc proxy my-feature add 8080:80       # host 8080 -> container 80
aidc proxy my-feature ls                # show active adhoc forwards
aidc proxy my-feature rm 3000           # stop one
aidc proxy my-feature clear             # stop all adhoc forwards
```

A tiny `aidc/forwarder` (alpine + socat) sidecar handles each adhoc forward. Lifecycle is session-scoped: `aidc restart` and `aidc kill` both wipe adhoc forwards (re-add explicitly after restart). Declared ports come back automatically.

`aidc status <name>` shows both kinds.

## Reaching another stack's services (databases, queues, caches)

Port forwards go host → container. The other direction — the session needs to reach a
postgres, a NATS, a redis that's already running in **another compose project** on the same
host — is a network attachment. Point the session at that project's bridge and it resolves
those containers by name.

**Declared** (survives restart, upgrade, and recreate):

```bash
docker network ls                                  # find the network
aidc create api --network webapp_default           # attach at create time
```

```yaml
# or in ~/.config/aidc/config.yaml (a repo's .aidc/config.yaml needs --trust-repo-config)
networks:
  - webapp_default
```

Repeatable, and CLI **merges** with config (unlike `--dns`, which overrides) — more sources
just means more networks. Everything is validated before any image build, so a typo costs
you a message, not a `dev-base` rebuild.

**Adhoc** (attach a session that's already running, no recreate):

```bash
aidc network api add webapp_default
aidc network api ls                                # marks declared vs adhoc
aidc network api rm webapp_default
```

Then, from inside the session:

```bash
psql -h webapp-postgres-1 -U webapp                # resolves over docker DNS
```

| | `aidc restart` | `aidc upgrade` | `aidc kill` + `create` |
|---|---|---|---|
| declared (`--network` / config) | survives | survives | survives |
| adhoc (`aidc network … add`) | survives | lost | lost |

Adhoc attachments survive a restart — unlike adhoc *port forwards*, which `aidc restart`
sweeps. The difference is real: a port forward is a separate sidecar container pointed at a
container that's going away, while a network endpoint is part of the dev container's own
config and comes back with it.

**This widens the sandbox, and you should size that honestly.** Everything on an attached
network is reachable from the session on **every port**; that traffic does **not** go through
squid, so the blocklist doesn't apply and **taint detection can't see it**; and the
attachment is bidirectional. Attach the narrowest network that does the job. `host`, `none`,
and Docker's default `bridge` are refused outright. `aidc status <name>` lists current
attachments so you can see what a session can reach.

Only the dev container is attached — squid, refresher, policy, and audit stay isolated on
the session's own network, which also keeps the default route, so ordinary egress still
leaves through the proxied path instead of silently rerouting through the network you
attached. (That last part needs `gw_priority`, so declared attachments require Docker
Compose 2.34+; `aidc create` checks and tells you if yours is older.)

## Reaching a database on another network (ZeroTier, VPN, LAN)

A proxied session has no route out, and squid only carries HTTP. When the session needs a
postgres, a redis or an SSH host that **the host** can reach — over ZeroTier, a VPN, the
office LAN — name that one destination:

```yaml
# ~/.config/aidc/config.yaml
egress_tcp:
  - db.internal.example:5432
  - cache.internal.example:6379
```

```bash
aidc create api --egress-tcp db.internal.example:5432     # same thing, per session
aidc egress api add db.internal.example:5432              # a session that's already running
aidc egress api ls
aidc egress api rm db.internal.example:5432
```

Inside the session nothing changes about how you connect:

```bash
psql "postgresql://app@db.internal.example:5432/app?sslmode=require"
```

Each destination gets a small relay (`aidc/forwarder`, socat) that answers to that name on
the session network and forwards to that one address and port. The name is resolved **on
the host** when the relay is made, so overlay and split-horizon DNS work; if the address
changes later, `rm` and `add` it again (or recreate). TLS is end to end — the relay never
sees inside it, so `sslmode=verify-full` checks the real hostname as usual (if your server's
certificate names that host). Every connection is logged to a file named after the host and port (e.g. `egress-db-internal-example-5432.log`) in
the session's audit dir. A bare IP works too; the session then reaches it by the relay's
name, which `aidc egress <s> ls` shows.

A relay is reached through the session's proxy too, so a tool that sends its traffic through
the proxy settings (`HTTPS_PROXY`: curl, Node, Python, an MCP client) gets there without a
`NO_PROXY` entry: the proxy resolves a relayed name to its relay, not to the address outside,
and lets it through.

To reach every name under a domain on one address (a reverse proxy serving many sites, say),
relay the domain:

```bash
aidc egress api add '*.internal.example:443'    # internal.example and every name under it
```

The domain's own name is resolved on the host, and every name under it goes to that one address
and port. On Kubernetes those names resolve in the session as well. On Docker they are reached
through the proxy only (Docker's DNS has no wildcard), which is how HTTP clients reach them; a
client that ignores the proxy settings needs each name relayed on its own.

| | `aidc restart` | `aidc upgrade` | `aidc kill` |
|---|---|---|---|
| declared (`--egress-tcp` / `egress_tcp:`) | survives | survives | removed; comes back on `create` |
| live (`aidc egress … add`) | survives | survives | removed |

What it opens, precisely: that address, those ports, nothing else — much narrower than
`--network` or `--egress direct`. A direct connection doesn't pass through squid, so the
blocklist and taint detection don't see it; the connection log is the record (a proxied one is
in squid's log too). The relay refuses
aidc-mcp's own address and port, and loopback.

`egress_tcp` is operator-only: a repo's own `.aidc/config.yaml` can't open it (see
[Config](config.md)). A session created by an orchestrator through the MCP's `session_create`
never trusts the repo's config either; the names in your own `egress_tcp:` are then resolved
inside the aidc-mcp container, which uses the host's upstream DNS servers but not a per-link
resolver (systemd-resolved routing a ZeroTier domain, say). Such a name may not resolve
there, or may resolve to a different, public address than it does on the host. Check with
`aidc egress <s> ls` (it shows the address each relay forwards to), and list the IP address
instead when they differ. For a clustered database whose driver discovers other nodes (YugabyteDB
smart drivers, Cassandra), list each node, or turn discovery off (`load_balance=false`).

## Egress is enforced, not requested

The session bridge is a Docker **`internal`** network. Docker installs no NAT for
it, so there is no route to the internet at all — squid, dual-homed onto a
separate egress network, is the only way out.

That distinction matters. Before v1.3.0 the proxy was advisory: `HTTP_PROXY`
pointed at squid, but `env -u HTTP_PROXY curl https://example.com` returned 200
and left no trace in `access.log`, so the blocklist didn't apply and taint
detection couldn't see it. The dev container is `--privileged` (it needs DinD),
so any rule *inside* it can be flushed by whatever is running there — enforcement
has to live where the agent can't reach. Now a privileged process that adds its
own default route, enables `ip_forward`, and installs its own `MASQUERADE` still
gets `Network is unreachable`.

Only `squid`, `refresher` (fetches threat feeds), `policy` (POSTs the taint
webhook) and the one-target socat sidecars (port forwards, TCP egress relays) sit
on the egress network. `dev` and `audit` never do.

**Two deliberate ways out**, both visible:

```bash
aidc create myproj --egress direct     # restores the old NATed bridge
```

```yaml
egress: direct                          # or in ~/.config/aidc/config.yaml
```

Use it only when a session needs reachability nothing narrower provides. To reach a
few services over ZeroTier/Tailscale/a VPN, name them with `egress_tcp` instead (above):
it keeps enforcement on. `aidc create` tells you plainly when enforcement is off.

The other is attaching a network (below): it grants whatever that network grants,
and most compose bridges are NATed, so attaching one restores general internet
egress as a side effect. aidc can't prevent that — it doesn't own that network.
Detaching closes it again.

**Existing sessions are not converted.** `aidc upgrade` reuses the compose file rendered
at create time, so a session created before v1.3.0 keeps its NATed bridge — upgraded, but
still bypassable. `aidc status <name>` reports which posture a session is in, and
`aidc upgrade` warns before preserving an unenforced one. Recreate to convert:
`aidc kill <name> && aidc create <name> ...`.

Declared `--port` forwards and `aidc proxy` still work: each becomes a small
dual-homed `aidc/forwarder` sidecar that publishes the host port and reaches dev
across the internal bridge, since an internal network can't publish ports itself.

## Network address ranges (Docker)

Every network aidc makes on Docker gets a fixed range: each session's two (`aidc-<name>-net`,
`aidc-<name>-egress`) and the git container's two take a free `/24` of `docker_network_pool`
(default `172.29.0.0/16`), and the account broker's network is on `claude_broker_subnet`
(default `172.29.254.0/24`). Docker is never left to pick: its own address pools include
`192.168.0.0/16`, and a network it puts on a range covering your LAN makes the machine send that
LAN's traffic into the bridge, cutting it off from its own devices. A range is free when no
Docker network and no route of the machine Docker runs on (a LAN, a VPN) overlaps it; those
routes are read on that machine, so this holds when Docker is another machine's or Docker
Desktop's VM. If your networks use `172.29.x`, set both settings to a range they do not (in
your own `~/.config/aidc/config.yaml`; a repo's config cannot set them).

Networks made by an older aidc are moved: a session's by `aidc upgrade <name>` (the whole
session goes down and comes back, as its networks cannot move under it; aidc's MCP server
still knows it as the same session and drops nothing queued for it, and its live relays from
`aidc egress add` are joined to the new networks), the git container's by `aidc upgrade git`, the
broker's by `aidc upgrade broker`. Only IPv4 ranges are placed: an IPv6 range a dual-stack
daemon adds does not make a network count as off the pool.

## Per-session DNS (overlay networks like ZeroTier / Tailscale)

By default every session resolves through Quad9 (`9.9.9.9`, `149.112.112.112`) — a threat-intel resolver that blocks known-malware domains at the DNS layer. But sessions that need to reach hosts on an overlay network (ZeroTier-managed DNS names, Tailscale MagicDNS) need that network's resolver instead.

```bash
# CLI (order matters; first listed is tried first):
aidc create myproj --dns 10.0.0.1 --dns 9.9.9.9

# Or in ~/.config/aidc/config.yaml (a repo's .aidc/config.yaml needs --trust-repo-config):
dns_servers:
  - 10.0.0.1     # a private-network DNS
  - 9.9.9.9         # fall back to Quad9
```

**Override semantics, not merge:** if you specify any DNS (CLI wins over config), it replaces the Quad9 default entirely. Resolver order must be deterministic — silently appending Quad9 behind your overlay DNS would give flaky resolution for overlay names. Want the fallback? List it explicitly, as above.

The override applies to **both** resolution paths: the dev container's direct lookups (database connections, ssh, `dig`) AND squid's resolution of proxied HTTP(S) traffic (squid does its own DNS via `dns_nameservers`, rewritten at container start from the same list).

**Security note:** overriding DNS trades away Quad9's DNS-level malware blocking for that session. The squid blocklist — the primary enforcement layer — still applies in full. You're removing one layer of defense-in-depth, not opening a hole.

## Taint

A session is "tainted" the moment the proxy blocks a request to a known-malware domain, or to any subdomain of one. The policy sidecar handles this. The malware list refreshes every 6 hours and takes effect without restarting the proxy, so connections never drop for it.

Three responses (`taint_response` config):

- `log` — write the flag, no other action. Quietest.
- `notify` — flag + notify (webhook + a FIFO under the audit dir).
- `freeze` (default) — flag + `docker pause` on the dev container. The agent stops mid-step; you investigate via `aidc status` / `aidc logs` / audit dir before deciding whether to kill+recreate. Strictest, and the right stance for a sandbox. On Kubernetes your MCP server freezes the session when its policy sidecar tells it: every way out of the session is cut (its pods keep running, reaching nothing), and `aidc status` says `freeze: FROZEN`, or `PENDING` while your server is not running (`aidc mcp start`).

Once tainted, **kill and recreate** is the only path. The session does not get "cleaned." Your committed work in the host repo is unaffected.
