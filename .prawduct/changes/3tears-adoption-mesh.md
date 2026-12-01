---
schema: 1
type: feature
scope: 3tears-adoption-mesh
date: 2026-12-01
title: The MCP server joins a 3tears mesh, delivers every callback both ways, and can keep its state on Postgres
---
The second half of the 3tears adoption (build plan `3tears-adoption`, chunks 20 and 21, with 14
and 25 recorded done here after their live checks on 2026-11-28 and 2026-11-29).

### Chunk 20: the mesh face
The same tools are served on a 3tears ToolServer under their `aidc.*` names, beside or instead
of the local MCP endpoint (`mcp.faces: local | mesh | both`). Only calls the registry proxied with
a hub-signed caller identity are answered; per-tool grants decide who may call what, the
allowed-sessions scope still applies, and the conversation comes from the caller's identity, never
an argument. Blocking `session_invoke` is not offered on the mesh. Every call is in the access log
and published as an audit event, and a failed audit publish is counted in the server's status. A
mesh caller gets aidc's own error code in the error's metadata and the 3tears platform code where
one means the same.

### Chunk 21: mesh delivery, the per-user server, the image, Postgres
Every callback carries a `delivery_id`. With the mesh face on, each callback also goes out on the
tool pod's own 3tears events subject (`{ns}.tools.events.<pod>.deliveries`), from a durable outbox
with its own retry and dead letter, never holding back the webhook. A finished
`session_invoke_async` result is now retried and dead-lettered like a reply and survives a
restart. The per-user server on Kubernetes runs with its faces by config, its mesh key and state
DSN as Secrets, and egress to NATS and Postgres. One image carries the mesh. The server's state
can be kept on Postgres instead of SQLite. Dead letters are capped at the newest 1000 per reason.

### Fixed along the way
`session_status` names a missing session `no_such_session`; the broker and Syncthing templates no
longer expand an unset variable; `aidc mcp status` prints its fallback when `/status` does not
answer; every MCP test is kept off the host's Docker.

Upstream, 3tears PR #1372 (merged) gave a tool pod its own event subjects and an agent its call
updates, and keeps a failed call's content and metadata on the caller's error.

## Consumer note
The MCP server can join a 3tears mesh (`mcp.faces`, `mcp.mesh_*` in the README) and deliver each
reply to both its webhook and the mesh, with a `delivery_id` to drop the second copy; a finished
`session_invoke_async` result is now retried, dead-lettered and kept across a restart; the server's
state can live on Postgres (`mcp.state_l3_url_file`). Mesh mode needs a hub built from 3tears that
grants the pod's events subject to the orchestrator's agent (see design-10 D5).
