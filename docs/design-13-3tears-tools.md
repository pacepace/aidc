# Design 13 — aidc 2.0: Adopting 3tears

**What this covers.** Rebuilding aidc's MCP server (`mcp/`) on 3tears, the public MIT Python
package family: each aidc tool becomes a 3tears tool, so one implementation is reachable two ways.
**Local mode** serves its own MCP endpoint, as aidc is used today, with no 3tears infrastructure.
**Mesh mode** joins a 3tears mesh as a tool server, where an orchestrator calls the tools and the
mesh's hub can publish them as MCP and HTTP API endpoints. Observability moves to
`3tears-observe`.

**Requirements:** TRS-01..25 (`docs/requirements.md`), from the owner rulings of 2026-11-24
("aidc's MCP server becomes a 3tears tools server"; "2.0 is 3tears adoption"; enhance 3tears
where it falls short, starting with `3tears-mcp`; local mode or mesh; use `3tears-observe`) and
2026-11-25 (drop SDK 1.x first); MCP-01..45 constrain what must be preserved.

**Status:** plan, 2026-11-24; the local face built in chunks 01-07, the mesh face in chunk 20
("The mesh face (built)" below). Built after the Kubernetes backend work is finished (design-12;
owner ruling). Read against 3tears 0.95.0 (all packages alpha, version-locked to one minor) and
aidc 1.9.10. Decisions marked **open** await the owner.

---

## Shape

```
aidc control plane
├─ core (no transport): transcript, turns_view, screen, repo, headless, session_facts,
│      session_mcp, backend           (already transport-free; their tests carry over)
├─ service (one per install, one event loop): watchers, send queues and drainers, delivery
│      with retry and dead letters, resume on start, persisted state  (mcp/.../service/)
├─ tools: one 3tears TearsTool per aidc tool, a thin layer over core + service
└─ faces
   ├─ local:  3tears-mcp McpServer (stdio or Streamable HTTP), bearer token -> Identity,
   │          through an adapter TearsTool -> McpTool      (no NATS, no hub, no database)
   └─ mesh:   3tears ToolServer on NATS; the hub publishes face_mcp / face_api for outsiders
```

The service stays one process with one event loop in both modes: its invariants (one drainer
per session, the per-session locks, exactly-once delivery from a watermark and a ledger) assume
it. On a mesh it runs as a single replica per aidc install; on Kubernetes that is the per-user
server already designed (K8S-07).

## What 3tears provides (measured in the 3tears source)

- **A tool** subclasses `TearsTool` and implements `async execute(**kwargs) -> ToolResult`, its
  `mcp_schema()` (input and optional output schema, version, timeout), `mcp_name()` (namespaced
  `{package}.{name}`) and `mcp_version()`. `ToolResult` carries `success`, `content` (a string),
  `metadata`, `error` and an `error_code` from a closed set of five (CONFLICT,
  MALFORMED_REQUEST, PERMISSION_DENIED, TOOL_AUTHORIZATION_UNAVAILABLE, TOOL_NOT_READY).
- **Faces** (`face_platform_tool`, `face_mcp`, `face_api`, `face_rest`) are declarations on the
  registration manifest; 3tears itself serves none of them. On a mesh the hub acts on them.
- **A ToolServer** registers tools over NATS, answers calls in a queue group, and accepts only
  calls the registry proxied, each carrying a hub-signed caller identity and a body-bound proxy
  assertion it verifies (fail-closed: no single-user shortcut). It needs NATS with callout auth,
  a registered pod identity and key, and the registry and hub running.
- **`3tears-mcp`** serves an MCP server on its own (stdio or Streamable HTTP; stateless by
  default), with per-tool permissions and a pluggable identity resolver for bearer tokens. Base
  dependencies: the MCP SDK, 3tears-observe, httpx, starlette, uvicorn.
- **Long calls:** a caller can ask for the result on a subject (the pod answers "accepted" at
  once); `BackgroundOperation` gives a start-now, poll-for-status pattern. There is no progress or
  streaming channel and no per-call cancel; a hard timeout is the only stop.
- **`3tears-observe`:** structured logging with correlation, `@traced` tracing, Prometheus
  metrics, OpenTelemetry export, all zero-cost when switched off.

Not found in 3tears: an adapter from `TearsTool` to `McpTool`; anything that serves `face_api` or
`face_rest` outside the hub; MCP resources, `tools/list_changed`, progress or logging
notifications in `3tears-mcp`; a provisioning CLI for tool pods. The hub's own MCP and API face
is not in the 3tears repo, so what it supports is unknown here.

## What aidc's server does (inventory)

- **23 tools** in `mcp/published-tools.json`: session create, list, status, exec, invoke (blocking
  and async), send, watch, unwatch, resend, interrupt, queue cancel, transcript, the read-only
  repo and file tools, `file_put`, `audit_get`, `session_mcp_set`. `session_kill` and
  `session_run` are deliberately not offered (since then `session_end` and `session_send_status`
  were added, MCP-48 and MCP-49).
- **5 resources** (`aidc://sessions`, `aidc://config`, per-session status and audit files).
- **Out-of-band delivery:** a finished turn is POSTed to the orchestrator's callback URL with
  retry and dead letters, exactly once (MCP-17/18/19), from per-session transcript watchers; a
  send queue per session drains when the session is free (MCP-28/29/30/44); resume on start
  (MCP-34) from state files.
- **Protocol extras:** `ctx.info` messages during `session_create` and `session_invoke` (named
  progress in MCP-07, implemented as logging); tool descriptions that list the watched sessions,
  announced by `tools/list_changed` (MCP-21); a blocking `session_invoke` stopped when its
  client goes away (1.x's disconnect watcher; in 2.0 the call context's cancel, TRS-09); server `instructions` steering long work to
  `session_send`.
- **Contract:** every result is the envelope `{ok, data}` / `{ok: false, error, error_code}`
  with a closed set of 20 aidc error codes (design-10 D6, MCP-32); `published-tools.json` is
  checked byte for byte; within 1.x only additions are allowed ([Newer versions](guide/orchestrators.md#look-after-the-server)).
- **Auth and scope:** one bearer token (also the outbound callback credential); session scope by
  `AIDC_MCP_ALLOWED_SESSIONS`; a taint gate on most tools.

## Mapping, and what needs a decision

| aidc today | On 3tears | Recommendation |
|---|---|---|
| 23 tools | 23 `TearsTool`s over the core and service | Clean. Canonical names are namespaced (`aidc.session_send`) and used on the mesh; the local MCP face keeps the 1.x names, since LLM APIs reject a dot in a tool name (TRS-15, see "Contract"). |
| Envelope with its closed set of error codes (design-10 D6) | `ToolResult` with 5 platform codes | Keep the envelope as the tool's content (JSON), unchanged for callers; `success` mirrors `ok`; the aidc code also in `metadata`. Use the 5 platform codes only for their own meaning (bad arguments, permission), on the mesh face (see "Errors on the mesh"). |
| Progress during create and invoke | none | **Carry it** (owner ruling 2026-11-28): progress travels over the mesh through `TearsTool` and the registry (upstream U13), so a mesh caller sees `session_create`'s phases and an invoke's progress as a local one does. |
| Resources | none in `3tears-mcp` | **Keep** (owner ruling 2026-11-24): add resource support upstream in `3tears-mcp` (item 4) and serve the same URIs through it (TRS-06). |
| Dynamic descriptions + `tools/list_changed` (MCP-21) | stateless, not supported | **Keep** (owner ruling 2026-11-24): through upstream stateful mode (item 5) and `McpServer`'s live tool provider (TRS-07). |
| Blocking `session_invoke` with disconnect cancel | no cancel channel | Keep it in local mode, cancelled through the call context when the client goes away (TRS-09, which retired 1.x's disconnect watcher); on a mesh, offer `session_invoke_async` and `session_interrupt(target="headless")` (blocking calls would sit inside the registry's call deadline). |
| Webhook delivery to the orchestrator | no push channel in the tool contract | Keep the service's webhook in both modes; **answered 2026-12-01 (Q2: both):** with the mesh face on, also publish every callback on the pod's own tool-pod event subject (see "Mesh delivery (built)", design-10 D5). |
| Bearer token, scope env var | local: identity resolver; mesh: hub-signed caller identity and grants | Local: the bearer resolves to one admin identity, scope as today. Mesh: grants per tool decide who may call; `AIDC_MCP_ALLOWED_SESSIONS` stays as a per-install limit; `conversation_id` must be injected by the hub as the orchestrator injects it today. |
| `audit.log_event` JSON access log | `3tears-observe` | Structured logs and traces through observe; keep a file sink for the access log, since it is aidc's audit record of tool calls. |
| `session_create` opt-in (MCP-38) | — | Unchanged: the tool is registered only when enabled. |

## Which 3tears packages aidc 2.0 uses

Surveyed 2026-11-24: every package of 3tears 0.95, against aidc's needs. "Local" means it works
with no 3tears infrastructure (no NATS, no Postgres, no hub).

| Package | Use in aidc 2.0 | Local? | Notes |
|---|---|---|---|
| `3tears-mcp` | **Adopt, and enhance upstream** (below): the local MCP face, per-tool permissions, bearer identity | yes (base install; bring our own `Authorizer`) | Its `[grants]` extra needs Postgres: not used in local mode |
| `3tears-tool-schema` | **Adopt**: flat, self-contained JSON schemas for every tool | yes | No dependencies |
| `3tears-observe` | **Adopt**: structured logs with correlation, tracing, metrics | yes | Not an audit trail: the access log stays a file sink |
| `3tears-agent-tools` | **Adopt for mesh mode**: `TearsTool` as the one tool definition, `ToolServer` on the mesh | the `TearsTool` type, yes; `ToolServer`, no | Heavy dependency tree; its closed `ToolResult` error vocabulary is the model for the new MCP error model |
| `3tears-nats`, `3tears-registry` | **Mesh mode**: transport, catalog, routing, caller identity | no | Registry's real grants go through the hub |
| `3tears-agent-audit` | **Mesh mode**: tool-call audit events to the hub's table | no (NATS) | Publish never raises, so events can be lost when NATS is down: keep the local audit file as the record of truth, or fix upstream |
| `3tears-agent-acl` | **Later**: per-caller grants on the destructive tools for multi-user Kubernetes | no (Postgres) | Path-glob file grants fit `file_get` / `file_put` |
| `3tears-iam` | **Later**: real login if multi-user grows past trusted peers | yes (in-memory stores) | OIDC, GitHub login, DPoP |
| `3tears-object-store` | **Possible**: audit artifacts (filesystem driver, optionally encrypted) | yes (filesystem) | Importing it pulls aioboto3 and pins botocore |
| `3tears-evals` | **Possible**: evaluate orchestrator behaviour against aidc offline | yes | Not a runtime need |
| `3tears` (core) | **Not in local mode as it stands**: durable tiers need Postgres, NATS or git+NATS | no | Candidate upstream work: a filesystem L3 (below) |
| scheduled-jobs, epoch, wake, channels, conversations, workspace, memory, identity, intention, knowledge, skills, models, langgraph, search, scrape, geo, backup, datasources, enforcement, interfaces, media-contracts | **Not used** | — | Built for multi-pod agent platforms (Postgres, conversations, customers) or unrelated domains. `wake` is a scheduler, not a "turn finished" notifier. `enforcement` would push 3tears conventions onto all of aidc's source. |

What stays aidc's own: the service (watchers, send queues, exactly-once delivery with retry and
dead letters, resume), the taint gate (as a custom `Authorizer` over per-session state), the
session backends (Docker, Kubernetes), and the CLI.

## Upstream work in 3tears

In the order 2.0 needs it. Each is a 3tears change of its own, reviewed and released there,
then picked up by pinning the family's new minor.

1. **`3tears-mcp`: a call context for handlers.** Handlers are called as `handler(**arguments)`
   and see nothing of the request, so they can neither report progress nor notice cancellation.
   Add an opt-in context parameter (detected by signature, existing handlers unchanged) exposing
   the progress token, `report_progress`, a log channel and a cancellation signal.
2. **`3tears-mcp`: progress and logging.** Over Streamable HTTP these ride a per-request event
   stream (`json_response=False`), which works even in stateless mode.
3. **`3tears-mcp`: a richer error model.** Today the codes are literals in the dispatcher
   (re-read at 0.95.0: `UNKNOWN_TOOL`, `TOOLS_UNAVAILABLE`, `IDENTITY_UNAVAILABLE`, `AUTHZ_ERROR`,
   `PERMISSION_DENIED`, `HANDLER_ERROR`, `OUTPUT_VALIDATION_ERROR`, carried only as JSON text in
   the content), and an argument-validation failure carries no code at all. Add a
   closed, documented code set with retryable and field metadata, an exception-to-code
   registry, and room for a server's own codes, aligned with agent-tools' `ToolResult`
   vocabulary. aidc's codes (D6) then become real protocol codes, not only envelope text.
4. **`3tears-mcp`: resources** (`McpResource`, `ResourceProvider`, list, read, templates, a
   permission per resource), mirroring tools. Straightforward in both SDK majors.
5. **`3tears-mcp`: an optional stateful mode** for `tools/list_changed`, resource subscriptions
   and request-level cancellation, re-validating the bearer identity on every message (a
   session outlives the request that opened it). Stateless stays the default.
6. **A `TearsTool` → `McpTool` bridge**, so one tool definition serves both faces.
7. **A way to serve `face_api` without the hub** (today only the hub serves API faces), so local
   mode can also offer the HTTP API the owner wants.
8. **Possible: L1 on a file, for an L1-only store.** 3tears already runs a collection with no
   L2 (`NO_L2`) and no L3 (`l3_pool` None), and L1 has no size-based eviction in the checked-out
   source (only the absence markers are capped). 0.95.0, not yet released, adds an LRU to L1, off by default; an
   L1-only store must keep it off, and should refuse to start with it on, since evicting there
   loses the row. L1 is SQLite opened as a named in-memory database
   (`cache/sqlite.py`, `vfs=memdb`); a setting to open a file instead (write-ahead log on) would
   make an L1-only store durable on one machine. aidc's queues, ledger, watches and dead letters
   could then be 3tears collections locally, and gain L2/L3 on a mesh by configuration. To check
   before relying on it: every path that drops an L1 row because L3 is the record (an
   invalidation, a failed write's eviction) must not run in an L1-only store, and the
   `DataStore` methods that refuse without an L3 must not be ones aidc needs. Weigh against
   keeping aidc's temp+rename files, which work.
9. **`3tears-agent-audit`: a durable local sink or a publish that reports failure**, so an audit
   trail cannot drop events silently. (At 0.95.0 the publish is a JetStream publish awaiting the
   broker's ack, but a failure is still only logged at WARN.)
10. **`3tears-mcp`: an `Authorizer` that sees the call.** `Authorizer.allows(identity, permission)`
   is given no arguments, so the taint gate and the session scope, which depend on the `session`
   argument, cannot be authorizers today (TRS-12). Pass the tool name and arguments to an
   authorizer that asks for them.
11. **The `TearsTool` contract installable on its own.** `TearsTool`, `ToolResult` and
   `MCPToolDefinition` are in `3tears-agent-tools`, whose base dependencies pull NATS, Postgres
   drivers, LangGraph and LangChain; the module itself needs only `tool-schema`, observe and one
   core type. A light package (or a light base with the rest as extras) keeps local mode light
   (TRS-17).

Two cross-cutting facts: `3tears-mcp` supports two MCP SDK majors (1.x and 2.x), so each feature
is built twice unless 1.x is dropped first; and the family is alpha, with no compatibility
across minor versions, so aidc pins one minor and moves with it.

## Contract

Resources and dynamic descriptions are kept (owner ruling). Tool names: the canonical 3tears
name is `aidc.<tool>`, used on the mesh; the local MCP face keeps the 1.x names, because the
Anthropic and OpenAI tool APIs reject a dot in a tool name (3tears' own `tool_name_translation`
exists for this) and an MCP client already prefixes a tool with its server's name. So an existing
orchestrator needs no change of tool names and there is nothing to alias; `published-tools.json`
gains a `mesh_name` per tool (TRS-15). The transport, the protocol error codes and any schema
change from flattening are still caller-visible, so the rebuild is aidc **2.0**, announced in the
CHANGELOG, with `published-tools.json` regenerated (TRS-16). The callback payload (design-10 D5) does not change unless a mesh delivery is
agreed.

## Packaging

- Local mode needs `3tears-mcp` and `3tears-observe` (light). Mesh mode needs
  `3tears-agent-tools` and its family (heavy: Postgres drivers, LangGraph and more), pinned to one
  3tears minor version (`>=0.95,<0.96`-style), so aidc's releases follow 3tears' minor releases.
- **Ruled 2026-12-01: one image with both**, local, mesh or both by configuration (one build and
  one test matrix; the image is larger).

## Work, in order

1. **Upstream, `3tears-mcp`**: SDK 1.x dropped first (Q5), then items 1-6, 10 and 11 above, as
   3tears releases (7-9 before the waves that need them).
2. **Separate the service from the transport** in aidc: watchers, queues, delivery and resume
   out of `tools.py` into a service module with no MCP types; tools become thin. Behaviour
   preserved; the large internal suites carry over. (Can start in parallel with step 1.)
3. **Tools as `TearsTool`s, local face on the enhanced `3tears-mcp`** through the bridge;
   schemas via `tool-schema`; the taint gate as an `Authorizer`; aidc's error codes as real
   codes; progress, resources, `tools/list_changed` and cancellation kept. Wire tests rewritten.
4. **Observability on `3tears-observe`**, keeping the access log file.
5. **Mesh mode**: a `ToolServer` entry point, pod identity and registration, grants, mesh audit,
   the mesh delivery channel if agreed; the per-user server on Kubernetes (K8S-07) runs in this
   mode or locally.
6. **aidc 2.0**: `published-tools.json` regenerated, CHANGELOG with the upgrade notes, README.

## The mesh face (built)

`mcp/src/aidc_mcp/mesh.py`, started by the server's lifespan when `AIDC_MCP_FACES` names it
(`faces.py`; `aidc mcp start` sets it from `mcp.faces`). Read against 3tears at the pinned
rev (verify-api, chunk 20):

- **One process.** `local`, `mesh` or `both` serve the one service: the local face is the MCP
  endpoint (3tears-mcp), the mesh face a `ToolServer` task in the same event loop. A mesh
  face that stops on an error is started again with a backoff, and the local face keeps
  serving meanwhile; the backoff starts again from a second once the face has run healthy for
  five minutes. A server asked for a face it cannot start (bad `AIDC_MCP_FACES`, missing
  mesh settings, a key that is unreadable or not an Ed25519 PEM) refuses to start: the key is
  loaded when the settings are read, by the same loader the tool server uses, and `main()`
  logs `server_start_refused` with reason `mesh_config` and exits non-zero. Any later failure
  to build or run the tool server is logged (`mesh_face_stopped`), shown as `last_error` in
  `/status`, and retried; a failure of the face's task itself is logged (`mesh_face_failed`)
  and said again at shutdown.
- **Identity.** The server mints its identity token from its Ed25519 key (`IdentityMinter`,
  kid = pod id, the configured issuer), presents it on its NATS connection (callout auth) and
  registration, and declares its registration key, so the registry sends each call a
  delegated token the pod proves. The caller's identity, conversation included, then arrives
  signed by the registry. This mirrors 3tears' own tool-pod entry point
  (`threetears.agent.tools.serve`).
- **Fail-closed.** 3tears' `ToolServer` verifies the hub identity (or the delegation) and
  the proxy assertion on every call, and refuses anything else. The registry's per-tool
  grants decide before forwarding, and refuse an ungranted caller `TOOL_NOT_AUTHORIZED`.
  aidc then applies the scope and the taint gate (`authz.refusal_of`, the local face's
  checks) inside the tool, since the ToolServer has no authorizer hook.
- **The tools.** `MeshTool` adapts each of the local face's instances, as 3tears-mcp's bridge
  does for the local face:
  - the schema leaves out `conversation_id`, filled from the verified call scope; one sent as
    an argument is refused `invalid_argument`;
  - the description leaves out the list of watched sessions, because the registry keeps a
    tool's definition and the mesh has no `list_changed`;
  - `execute` takes the call context, so 3tears' mesh progress (U13) reaches the tool as on
    MCP;
  - a failure keeps aidc's envelope as its content and aidc's code in
    `metadata["error_code"]`, and `execute` adds on `ToolResult.error_code` the platform code
    whose meaning matches that code (below).
- **Errors on the mesh.** 3tears' `ToolCallClient` raises `ToolCallError` for a failed call:
  `.error_code` is a platform code (3tears' closed set of five, or a registry or client code
  such as `TOOL_NOT_AUTHORIZED`), or `UNKNOWN` when the answer named none; `.metadata` and
  `.content` are the failed answer's. So a mesh caller reads aidc's own code from
  `exc.metadata["error_code"]` and the envelope from `exc.content`, and can branch on the
  platform code where there is one. `tearstools.PLATFORM_CODES` is the one table, holding
  every aidc code (a test fails when one is missing):

  | aidc code | `ToolResult.error_code` on the mesh | Why |
  |---|---|---|
  | `invalid_argument`, `outside_repo`, `path_not_allowed` | `MALFORMED_REQUEST` | an argument value the tool does not take, whatever the session's state: fix the call |
  | `out_of_scope`, `create_not_allowed`, `tainted` | `PERMISSION_DENIED` | the authorizer's refusals (the session scope, the taint gate): the same call meets the same refusal until what may be done changes |
  | every other code | none (the client shows `UNKNOWN`) | no platform code means the same: a session, file or reply not there is not a malformed call; a busy or unfinished session is not the tool not being ready (`TOOL_NOT_READY` is retryable, and aidc's codes there are not, or can last long); a failure in the session, the CLI or the git agent's answer has no platform kind. `CONFLICT` and `TOOL_AUTHORIZATION_UNAVAILABLE` mean nothing aidc answers (the taint gate fails open) |

  Only the mesh face adds it. The local MCP face carries aidc's own code as the protocol code
  (TRS-05), and 3tears-mcp's bridge prefers `ToolResult.error_code` over the metadata, so the
  shared tools' own results name no platform code.
  Blocking `session_invoke` is not registered. `published-tools.json` gives it a null
  `mesh_name`.
- **Audit.** The ToolServer publishes a `tool.call` agent-audit event for every dispatch.
  `AidcToolServer` writes each dispatch to the access log (`mesh_call`) first, refusals at the
  pod included, so the record of truth never depends on the publish. agent-audit counts failed
  publishes (`audit_publish_failure_count`, U12); the server's `/status` shows the count, and
  `aidc mcp status` prints it.
- **Tests** (`mcp/tests/test_mesh.py`, over `tests/meshcall.py`): a mesh in one process with
  the real 3tears registry `CallProxy` (per-tool grants, a delegated-token signer and a
  proxy-assertion signer) in front of aidc's tool server. Calls are made through 3tears'
  `ToolCallClient` with a hub-signed caller token, and a test asserts on what that client
  hands a caller: the reply, or its `ToolCallError` (`error_code`, `metadata`, `content`),
  never the raw reply on the hop. They check:
  - an ungranted caller is refused by the registry and never forwarded;
  - a granted caller outside the scope is refused `PERMISSION_DENIED`, `out_of_scope` in its
    metadata;
  - a `conversation_id` argument is refused `MALFORMED_REQUEST`, `invalid_argument` in its
    metadata;
  - every aidc code reaches the caller in the metadata and the envelope, with its platform
    code or `UNKNOWN` as the table says;
  - a granted call runs in the caller's signed conversation and is audited in both places;
  - an unproxied call is refused at the pod and logged;
  - a failed audit publish is counted;
  - each tool answers the same on either face (TRS-19).

## Mesh delivery (built)

Design-13 Q2 was answered "both". With the mesh face on, `SubjectChannel` (mesh.py) is added to
the service's delivery channels (`service/callbacks.py`). Every callback goes to the webhook and
to the user's own subject, with one body and one `delivery_id`. Each channel has its own retry,
dead letter and ledger entry. The full contract is in design-10 D5, "One callback, every
channel".

The subject is 3tears' tool-pod event subject (3tears' tool-pod events, at the pinned rev):
`Subjects.tool_pod_events(<pod id>, "deliveries")`, `{ns}.tools.events.{pod id}.deliveries`,
named in `mesh.delivery_subject` alone. The pod id is the server's `tool_pods.id`, a canonical
uuid; `MeshConfig` refuses any other spelling at start. For the orchestrator's side:

- the pod's own minted grant publishes `{ns}.tools.events.{pod id}.*`, so the server needs
  nothing more;
- the registry declares the stream `{ns}-tool-events` (`tool_events_stream_name()`), limits
  retention, bounded by age (`THREETEARS_REGISTRY_TOOL_EVENTS_MAX_AGE`, seven days by default)
  and bytes (`THREETEARS_REGISTRY_TOOL_EVENTS_MAX_BYTES`, 128 MiB by default, oldest first), on
  memory storage: a broker restart that loses every copy loses the stored events. A mesh copy
  counts as delivered at its PubAck and is not sent again, so a copy lost with the broker
  reaches the orchestrator only by its webhook twin;
- the consumer is an agent pod the operator granted the server's pod:
  `build_permissions(Principal.AGENT_POD, ..., tool_pod_event_grants=[<pod id>])` grants it one
  consumer on that stream, filtered to the pod's subtree and pinned to the name
  `tool_events_consumer_name(<agent id>, <pod id>)`. The agent creates it (durable) by a raw
  request to `$JS.API.CONSUMER.CREATE.{ns}-tool-events.<name>.<filter>`: 3tears has no client
  helper, and CONSUMER.INFO is not granted. It acks each event once handled and drops a
  `delivery_id` it already has from the webhook.

## Open questions for the owner

1. ~~Progress on the mesh~~: answered 2026-11-28, carry it through `TearsTool` and the registry
   (upstream U13).
2. Mesh delivery of finished turns: keep the webhook, or add a NATS subject the orchestrator
   consumes (agreed with the orchestrator, design-10 D5)? **Answered 2026-12-01: both, the same
   body each way with a `delivery_id` to drop the second copy (TRS-24, design-10 D5).**
3. Packaging: one image with mesh support, or a light default plus a mesh variant? **Answered
   2026-12-01: one image; local, mesh or both by configuration.**
4. Durable state: an L1-on-a-file store in 3tears core (upstream item 8), or keep aidc's files? **Answered 2026-11-25: aidc's state moves onto a single SQLite file used as a proper 3tears L3 (no L2; L1 stays a cache)** (owner-rulings).
5. `3tears-mcp`'s SDK 1.x support: keep building each feature twice, or drop 1.x first? **Answered 2026-11-25: drop 1.x first** (owner-rulings).
