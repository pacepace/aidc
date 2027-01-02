# Network access

A session reaches the public internet through a proxy that blocks known malware sites. It reaches nothing else until you say so.

| I want to… | Use |
|---|---|
| open my app, running in a session, in my browser | [`aidc proxy` or `--port`](#open-what-runs-in-a-session) |
| let a session use a database in another Docker project on this machine | [`--network`](#reach-another-docker-project) |
| let a session use a database on my LAN or VPN | [`--egress-tcp`](#reach-a-database-on-your-lan-or-vpn) |
| let a session look up names on my VPN or overlay network | [`--dns`](#use-your-own-dns) |
| take the network filter off | [`--egress direct`](#turn-the-filter-off) |
| know why a session froze | [Taint](#taint) |
| stop Docker networks colliding with my LAN | [Network address ranges](#network-address-ranges-docker) |

- `aidc status <name>` shows a session's ports, relays and attached networks, and whether the filter is on.
- **Settings below go in your own `~/.config/aidc/config.yaml`.** In a repo's `.aidc/config.yaml` the ones that open the network are ignored
  unless you create the session with `--trust-repo-config`. See [Settings](config.md).
- **On a cluster** most commands are the same. What differs is said below, and in [Run on a cluster](kubernetes.md).

## Open what runs in a session

Decided just now, with the session running:

```bash
aidc proxy my-feature add 3000          # localhost:3000 goes to port 3000 in the session
aidc proxy my-feature add 8080:80       # localhost:8080 goes to port 80 in the session
aidc proxy my-feature ls
aidc proxy my-feature rm 3000           # stop one, by the port on your machine
aidc proxy my-feature clear             # stop them all
```

Known from the start:

```bash
aidc create my-feature --port 3000 --port 8080:80
```

```yaml
# or for every session, in ~/.config/aidc/config.yaml
ports:
  - 3000
  - "8080:80"
```

- **Ports given at create come back** after `aidc restart` and `aidc upgrade`. Ports added with `aidc proxy` do not: add them again.
- **On Docker the port is open on every address of your machine,** not only `localhost`, so others on your network may reach it.
- **On a cluster** the port is a tunnel on this machine's `localhost` only. A page for your whole network is `--expose`. See
  [Run on a cluster](kubernetes.md).

## Reach another Docker project

For a database, queue or cache that runs in another compose project on the same machine. Attach the session to that project's network, and
it finds the containers by name.

```bash
docker network ls                                  # find the network's name
aidc create api --network webapp_default           # from the start
aidc network api add webapp_default                # or to a session that is running
```

Then, in the session:

```bash
psql -h webapp-postgres-1 -U webapp
```

**Know what you open.** Attach the smallest network that does the job:

- The session reaches everything on that network, on every port, and everything there reaches the session.
- That traffic skips the proxy: nothing in it is blocked, and it can never mark the session tainted.
- Most compose networks have internet access, so the session usually gets unfiltered internet too. Detaching the network ends that.

To attach for every session, and to look or detach:

```yaml
# ~/.config/aidc/config.yaml; added to any --network you give
networks:
  - webapp_default
```

```bash
aidc network api ls                                # also says which were given at create
aidc network api rm webapp_default
```

| On Docker | `aidc restart` | `aidc upgrade` | `aidc kill`, then `create` |
|---|---|---|---|
| `--network` or `networks:` | stays | stays | comes back when you give it again, or from your settings |
| `aidc network … add` | stays | lost | lost |

- A network given at create and detached with `rm` comes back at the next `aidc upgrade`.
- `host`, `none` and Docker's default `bridge` are refused, and so is any network that is not a bridge.
- `--network` needs Docker Compose 2.34 or later; `aidc create` tells you if yours is older.
- `aidc network … add` wants Docker 28 or later. On an older one it warns and attaches anyway, and the session's outgoing traffic then goes
  through that network.
- Only the session's main container is attached. Its proxy and its record-keeping stay apart.
- **On a cluster** you name a namespace, not a Docker network. See [Run on a cluster](kubernetes.md).

## Reach a database on your LAN or VPN

Name the one address. The session gets that, and nothing else on that network.

```bash
aidc create api --egress-tcp db.internal.example:5432     # from the start
aidc egress api add db.internal.example:5432              # or a session that is running
```

Connect as you would from your own machine:

```bash
psql "postgresql://app@db.internal.example:5432/app?sslmode=require"
```

It works for anything that uses TCP: a database, a cache, ssh. For every session:

```yaml
# ~/.config/aidc/config.yaml; added to any --egress-tcp you give
egress_tcp:
  - db.internal.example:5432
  - cache.internal.example:6379
```

To look, and to remove:

```bash
aidc egress api ls                                 # and the address each one goes to
aidc egress api rm db.internal.example:5432
aidc egress api clear                              # every one added with `add`; on a cluster, every one
```

| | `aidc restart` | `aidc upgrade` | `aidc kill` |
|---|---|---|---|
| `--egress-tcp` or `egress_tcp:` | stays | stays | removed; comes back when you give it again, or from your settings |
| `aidc egress … add` | stays | stays | removed |

**How it works.** Each host gets a relay: a small container that answers to the host's name and passes the connection on to that address and
port.

- **The name is looked up once,** on your machine, when the relay is made, so names only your VPN knows work. If the address changes,
  `add` it again: the relay is made anew, to the new address. If it was given at create on Docker, create the session again.
- **Encryption is end to end.** `sslmode=verify-full` checks the real host name as usual.
- **A bare IPv4 address works too.** A program that uses the proxy settings calls the address itself. Any other connects to the relay's name,
  which `aidc egress <session> ls` shows.
- **Programs that use the proxy settings** (curl, Node, Python, an MCP client) get there without a `NO_PROXY` entry.
- **Another port on the same host** restarts its relay, which drops that host's open connections. On Docker, a host given at create cannot
  be changed with `add` or `rm`: change the setting and create the session again.
- **Each connection is logged** in the session's record, in a file named after the host and port, such as
  `egress-db-internal-example-5432.log`. A direct connection does not pass the proxy, so it is not checked against the malware list.
- **Refused:** aidc's own MCP server, and loopback addresses such as `127.0.0.1`.

### A whole domain at one address

For a reverse proxy that serves many sites:

```bash
aidc egress api add '*.internal.example:443'    # internal.example and every name under it
```

All those names go to the address of `internal.example` itself. On Docker only programs that use the proxy settings reach them, which HTTP
clients do; for any other program, add each name on its own. On a cluster every program does.

### A database with several nodes

Some drivers find the other nodes by themselves (YugabyteDB's smart drivers, Cassandra's). List every node, or turn that off
(`load_balance=false`).

### Sessions made by an orchestrator

When a program creates the session through `session_create`, the names in your `egress_tcp:` are looked up inside aidc's MCP server. It may
not know names that only your VPN's resolver knows, or may find a different, public address. Check with `aidc egress <session> ls`, and list
the IP address if it is wrong.

## Turn the filter off

Only when nothing narrower will do:

```bash
aidc create myproj --egress direct
```

```yaml
egress: direct                          # or in ~/.config/aidc/config.yaml; the default is proxied
```

The session then has ordinary internet access. Programs still use the proxy unless they choose not to, and what goes round it is neither
blocked nor recorded. `aidc create` says so. This is for Docker; on a cluster the filter is always on.

**With the filter on, there is no way round it.** The session's network has no route out except the proxy, even for a program that ignores
the proxy settings or has root. Only you can open it, with `--egress direct`, `--network` or `--egress-tcp`.

**Sessions made before aidc 1.3.0 can go round it,** and `aidc upgrade` does not change that. `aidc status <name>` says which kind a session
is, and `aidc upgrade` warns. To fix one: `aidc kill <name>`, then `aidc create <name> …`.

## Use your own DNS

Sessions look names up with Quad9 (`9.9.9.9`, `149.112.112.112`), which refuses known malware domains. A session that needs names from
ZeroTier, Tailscale or your office has to ask that network's server:

```bash
aidc create myproj --dns 10.0.0.1 --dns 9.9.9.9      # tried in this order
```

```yaml
# or in ~/.config/aidc/config.yaml
dns_servers:
  - 10.0.0.1        # your network's own
  - 9.9.9.9         # then Quad9
```

- **Yours replace Quad9.** To keep it as a fallback, list it, as above. `--dns` replaces `dns_servers`.
- They are used for everything: direct lookups in the session, and web requests through the proxy.
- Without Quad9 you lose its blocking. The proxy's own malware list still applies in full.
- This finds names; it does not open a way to them. For a database, use [`--egress-tcp`](#reach-a-database-on-your-lan-or-vpn).
- **On a cluster:** at most three, IPv4 only, and for the proxy only. See [Run on a cluster](kubernetes.md).

## Taint

A session that asks the proxy for a known malware domain, or any name under one, is marked **tainted**. By default it also freezes.

You cannot clear the mark. Look at what it did, then start again:

```bash
aidc status <name>
aidc logs <name> --component policy
aidc kill <name>                 # your committed work and the session's record are kept
aidc create <name> --repo <path>
```

`taint_response` in your [settings](config.md) decides what happens when a session is marked:

| | |
|---|---|
| `freeze` (default) | you are told, and the session stops where it is |
| `notify` | you are told, and the session carries on |
| `log` | the same as `notify` today |

- **How you are told:** `aidc list` and `aidc status` show it, a line goes into `taint-events.log` in the session's record, and
  `notify_webhook` is called if you set one.
- **On a cluster, your MCP server does the freezing:** it cuts every way out of the session, whose programs keep running and reach
  nothing. `aidc status` says `freeze: FROZEN`, or `PENDING` while that server is not running. Start it with `aidc mcp start`.
- The malware list is fetched again every 6 hours, without dropping connections. `aidc refresh <name>` fetches it now.
- Sites under some countries' domains are blocked too, but do not taint a session unless you set `tld_taints: true`.

## Network address ranges (Docker)

You need this only if your own networks use `172.29.x`. If they do, move aidc's:

```yaml
# ~/.config/aidc/config.yaml only; a repo's settings cannot change these
docker_network_pool: 172.29.0.0/16        # sessions and the git container: a free /24 for each network
claude_broker_subnet: 172.29.254.0/24     # the Claude account broker
```

Those are the defaults. aidc chooses the ranges because Docker may pick one that covers your LAN, which cuts your machine off from it. It
skips any range that a Docker network, or a LAN or VPN of the machine Docker runs on, already uses. Only IPv4 ranges are set.

Networks made by an older aidc move when you upgrade what uses them:

| | |
|---|---|
| `aidc upgrade <name>` | a session's. It goes down and comes back, and keeps its relays and any prompts waiting for it |
| `aidc upgrade git` | the git container's |
| `aidc upgrade broker` | the Claude account broker's |
