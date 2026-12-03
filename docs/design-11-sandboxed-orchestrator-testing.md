# Design 11 — Testing an Orchestrator That Runs Inside a Dev Container

**What this covers.** How an orchestrator under development runs inside an aidc dev
container, iterating on its own code, while it drives another aidc session through an `aidc-mcp`
server. It also covers what keeps that from handing the sandboxed agent control of every session
on the host.

**Requirements implemented:** MCP-31 (session-scoped MCP). Relates to MCP-12 (dev containers
cannot reach `aidc-mcp`).

**Status:** built, and used for the joint test with the orchestrator session on 2026-09-17
(`.prawduct/artifacts/joint-test-orchestrator.md`).

---

## The problem

Design 10's behaviour has to be tested end to end with the real orchestrator. That orchestrator
has to run where its agent can change and restart it, which is an aidc dev container. It then
needs two network paths:

- **orchestrator → MCP** (`session_send`, `session_status`, …);
- **MCP → orchestrator** (the callback POST with each finished turn).

It also needs the MCP's bearer token. The MCP drives docker on the host, so that token normally
reaches every session: `session_exec` into it, `file_put` into it, `session_create` new ones. A
token inside a `--dangerously-skip-permissions` sandbox would undo the sandbox.

## Facts measured on 2026-09-17

- **A dev container reaches an MCP port on the host's overlay IP through squid.** From the
  `measure` session, `curl http://10.0.0.16:17999/mcp` (proxy env set) returned 401 from a
  scratch MCP, whose audit log recorded the request from the squid container's address. Without
  the proxy the connection failed (no route). `squid.conf` allows every destination for local
  sources (`http_access allow localnet`), so the live MCP at `10.0.0.16:7878` is reachable
  the same way, and only its token stops a request. That contradicts MCP-12.
- **A port published with `aidc proxy` binds `0.0.0.0:<port>` on the host**, so a process on the
  host (the MCP) can reach a service inside a dev container.

## Session-scoped MCP (MCP-31)

`AIDC_MCP_ALLOWED_SESSIONS=jointtest` limits a server to the named sessions (`scope.py`):

- every tool that takes a session `name` is refused for any other name by the server's
  authorizer (`authz.py`) before the tool runs (a test asserts every such tool is refused);
- `session_create` is refused;
- `session_list` and the `aidc://sessions` resource show only the allowed rows;
- the per-session resources refuse other names, and `aidc://config` is refused;
- `resume_send_queues` skips other sessions' saved queues, so a scoped server can neither resume
  nor dead-letter them. A scoped server needs a state dir of its own: from 2.0 the state store
  admits one server per state dir, and a second is refused at start.

Unset, the server behaves exactly as before.

## Joint test topology

```
host
├─ aidc-mcp (live, :7878)                 untouched
├─ test aidc-mcp (this branch, :17878)    AIDC_MCP_ALLOWED_SESSIONS=jointtest
│    own token, state dir, audit log, config.yaml (callback_url → orchestrator)
├─ session `orchestrator-test` (dev container) orchestrator agent + the orchestrator running
│    the orchestrator → http://10.0.0.16:17878/mcp via squid, with the test token
│    the orchestrator API published with `aidc proxy` → host 0.0.0.0:<port>
└─ session `jointtest` (dev container)    the Claude session the orchestrator drives
```

The test MCP runs from the branch checkout on the host (`python -m aidc_mcp` with
`AIDC_MCP_PORT`, `AIDC_MCP_TOKEN_FILE`, `AIDC_MCP_AUDIT_LOG`, `AIDC_MCP_WATCHER_STATE`,
`AIDC_MCP_TRANSCRIPTS` and `AIDC_MCP_ALLOWED_SESSIONS`). Its `config.yaml` sits next to its
token file.

## MCP-12 enforcement

`aidc create` resolves the address with `aidc_mcp_deny_target` (`scripts/lib/config.sh`) and
passes it to the session's squid as `AIDC_MCP_DENY=addr:port`. The running `aidc-mcp`
container's published binding wins, because that is what is listening. Otherwise it uses
`mcp.bind_address` / `mcp.port` from the global config (`mcp_load_settings`, shared with
`aidc mcp`), read from `~/.config/aidc`, or, inside the `aidc-mcp` container (which runs
`aidc create` for `session_create`, with `HOME=/root`), from the `/aidc-config` mount. A
malformed address or port stops `aidc create` with a message naming the key.

MCP-12's deny rule is a Squid rule, so it protects a session whose egress goes through that
Squid: `--egress direct` and `--network` attachments route around it by design, and both say so
at create time.

`session_create` is offered only when the operator sets `mcp.session_create: true`, which is also
what mounts their home into the container: creating a session reads a repo and writes Claude's
per-project memory, both host paths the container otherwise cannot see. Off (the default) the tool
is not registered, so an orchestrator plans without it instead of calling one that cannot work; a
scoped server refuses it either way. `aidc mcp start` gives the container the host's home (`AIDC_HOST_HOME`) and the directories it may
write, as one list: `aidc_mcp_mount_pairs` produces both the `docker run -v` flags and
`AIDC_MCP_MOUNTS`, which is the only thing `aidc_resolve_local` reads, so a mount cannot be granted
without becoming reachable (they were written twice once, and the home mount was granted without
it). `aidc create` run in there derives every path it hands docker from the host's home, creates it
through the matching mount, and gives it the owner of that tree — created as root it would be
unwritable by the session's own mirror, which runs as the container user, and no reply would ever
be delivered. A host path with no mount is reported as not shared rather than silently written into
the container; with `mcp.session_create` on, the home is mounted, so Claude's per-project memory is
shared as it is on the host.

A caller's `repo` and `workspace` are the only tool arguments that become host bind mounts, and the
server checks them against its own filesystem, so they must resolve inside `AIDC_HOST_HOME`
(MCP-38): without that, a path present in both namespaces (`/mnt`, `/srv`, `/tmp`) mounted the
HOST's directory into the session the caller had just created. The image also needs
`envsubst` and the compose plugin, which `aidc create` requires (`tests/unit/test-mcp-image-deps.sh`).

`load_config` reads the same two places (2026-09-17): the host's `~/.config/aidc/config.yaml`, or
the `/aidc-config` mount when there is no host copy, so a session the MCP creates gets the host's
profile, taint response and audit dir instead of the defaults. Paths in that config are host paths,
which is what they must be: the container drives the host's docker. The squid entrypoint derives the config (the same writable copy the DNS
override uses) and inserts, immediately before `http_access allow localnet`:

```
acl aidc_mcp_port port <port>
acl aidc_mcp_dst dst <addr>
http_access deny aidc_mcp_dst aidc_mcp_port
```

When the server is bound to all interfaces (`0.0.0.0` / `::`), the rule denies that port to every
destination instead. The entrypoint refuses to start squid (fails loudly) on a malformed value, or
when the deny rule did not land before the allow, because an open proxy that reports healthy is the
failure to avoid. `tests/unit/test-squid-entrypoint.sh` covers the rendering, and the derived config
is accepted by the image's `squid -k parse`.

The rule is rendered into a session's compose file at create time, and `aidc upgrade` reuses that
file: since 2.0.0-beta.11 it moves the proxy sidecars onto the new images too (CLI-17, amended
2026-12-03), but their settings, this rule's `AIDC_MCP_DENY` among them, stay the ones the
session was made with, so a session created before this change does not get it from an upgrade.
Two ways to apply it:

- `aidc kill` + `aidc create`. This loses the session's volumes (Claude login, the container's home
  directory, images built inside it).
- **Recreate only the session's proxy**, which leaves the dev container and its volumes untouched.
  After `aidc rebuild` at the new version, edit `~/.local/state/aidc/sessions/<session>.yaml`
  (for a session made before v1.9.9, run `aidc network <session> ls` once first: it moves the
  session's `/tmp/aidc-<session>.yaml` there): set the `squid`
  service's image to the new tag, and add `AIDC_MCP_DENY: "<bind_address>:<port>"` under its
  `environment`. Then run
  `docker compose -p aidc-<session> -f ~/.local/state/aidc/sessions/<session>.yaml up -d --no-deps --force-recreate squid`.
  Proxied traffic stops for about 20 s while squid restarts and turns healthy.

Verified 2026-09-17 on rc images:
- **A new session:** the live MCP port gets squid's `TCP_DENIED/403`, a test MCP on another port
  is still reached (401 from the server), and HTTPS egress returns 200.
- **An existing session**, after the proxy-only recreate: its dev container kept its start time
  and running Claude, and the live port turned from reachable (401) to denied (403).

The test MCP runs on a different port and stays reachable for the length of the joint test. That
exposure is deliberate, and bounded by MCP-31.
