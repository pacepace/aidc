"""aidc-mcp's mesh face: the same tools on a 3tears mesh, served by a `ToolServer` on NATS
(TRS-19..22), and the mesh copy of every callback (TRS-24).

**Calls.** Each tool is registered under its mesh name (`aidc.session_send`, TRS-15) with the
pod identity and key the 3tears platform requires: the server mints its own identity token
from an Ed25519 key, presents it to NATS (callout auth) and on its registration, and proves the
registry's delegation with the same key. 3tears' `ToolServer` then answers only calls the
registry proxied, carrying a hub-signed caller identity and a proxy assertion bound to the
call's body and this pod (fail-closed: no other way in). The registry decides who may call
which tool from its per-tool grants, before a call reaches this pod. On top of that:

- the session scope and the taint gate (`authz.refusal_of`) refuse a call here as they do on
  the local face (MCP-31 still limits the install: TRS-21);
- `conversation_id` is the caller's conversation as the hub signed it into the call's
  identity, never an argument: a mesh tool's schema does not list it, and a call that sends
  one is refused (TRS-21);
- a failure carries aidc's code as it does locally (the envelope as content, the code in
  `metadata["error_code"]`), and also the 3tears platform code that means the same thing on
  `error_code` where one does (`tearstools.PLATFORM_CODES`), so a caller on 3tears'
  `ToolCallClient` branches on `ToolCallError.error_code` and reads aidc's own code from
  `ToolCallError.metadata["error_code"]`;
- blocking `session_invoke` is not offered (TRS-20): it cannot be cancelled from the mesh and
  would sit inside the registry's call deadline. `session_invoke_async` and
  `session_interrupt(target="headless")` are;
- progress and log lines reach a mesh caller through the call context 3tears hands a tool
  that declares one, as they reach a local caller (U13, design-13 Q1);
- every call is published as a `3tears-agent-audit` event by the ToolServer, and recorded in
  the access log first, the record of truth in every face (TRS-22). A failed audit publish is
  counted by agent-audit; the count is in the server's status.

**Deliveries.** With the mesh face on, every callback also goes out on the user's own subject
(`delivery_subject`: 3tears' tool-pod event subject for this pod, event `deliveries`), as a
JetStream publish whose broker acknowledgement is what counts, retried and dead-lettered apart
from the webhook (service/callbacks.py).

The tools are the local face's own instances (TRS-10): `MeshTool` is the face's adapter over
one, as 3tears-mcp's bridge is the local face's. It changes what the mesh is shown (no
`conversation_id`, no list of watched sessions, which the mesh has no way to refresh) and
what a mesh call may pass, never what the tool does.
"""

from __future__ import annotations

import asyncio
import json
import os
import time
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from uuid import UUID

from threetears.agent.audit import audit_publish_failure_count
from threetears.agent.tools.call_scope import current_scope
from threetears.agent.tools.server import ToolServer
from threetears.core.security import IdentityMinter
from threetears.mcp import CallContext
from threetears.nats import NatsClient, Subject, Subjects
from threetears.tool_contract import MCPToolDefinition, TearsTool, ToolResult

from aidc_mcp import audit, authz, faces
from aidc_mcp.service import callbacks as cbk
from aidc_mcp.service import common as com
from aidc_mcp.tearstools import AidcTool, envelope_result, with_platform_code

#: the tools the mesh does not offer (TRS-20)
NOT_ON_THE_MESH = faces.NOT_ON_THE_MESH

#: the argument the mesh takes from the caller's identity, never from the call (TRS-21)
CONVERSATION = "conversation_id"

#: the customer claim of a tool pod's own identity token, as 3tears' own tool-pod entry point
#: (threetears.agent.tools.serve) mints it when none is configured: a platform pod, no customer
_PLATFORM_CUSTOMER = "3tears-platform"

#: how long the identity token the server mints lives; it is minted again on every (re)connect
#: and registration, as 3tears' own entry point does
_IDENTITY_TTL_SECONDS = 3600

#: the pause before the mesh face is started again after it stopped on an error
_RESTART_PAUSE_MAX_S = 60.0


#: a mesh face that served this long ran healthy: its next restart pauses briefly again
_HEALTHY_RUN_S = 300.0

#: the mesh face is asked for, and its settings cannot start it
MeshConfigError = faces.MeshConfigError


@dataclass(frozen=True)
class MeshConfig:
    """The mesh face's settings: the server's environment, which `aidc mcp start` sets from
    the aidc config's `mcp.mesh_*` (docs/guide/config.md)."""

    nats_url: str
    namespace: str
    pod_id: str
    issuer: str
    key_file: Path
    customer_id: str

    def __post_init__(self) -> None:
        # one spelling of the pod id however the config was built (it names the subject
        # and the identity's kid), not only through from_env
        _require_canonical_uuid(self.pod_id)

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None) -> MeshConfig:
        env = dict(os.environ) if env is None else env
        wanted = {"AIDC_MCP_MESH_NATS_URL": "the NATS URL",
                  "AIDC_MCP_MESH_POD_ID": "the tool pod id (a uuid) the platform registered for "
                                          "this server",
                  "AIDC_MCP_MESH_ISSUER": "the issuer the hub's verifier pins for it"}
        missing = [f"{k} ({why})" for k, why in wanted.items() if not env.get(k, "").strip()]
        if missing:
            raise MeshConfigError("the mesh face needs " + ", ".join(missing))
        pod_id = env["AIDC_MCP_MESH_POD_ID"].strip()
        _require_canonical_uuid(pod_id)
        key_file = Path(env.get("AIDC_MCP_MESH_KEY_FILE", "/aidc-mesh/identity-key.pem"))
        if not key_file.is_file():
            raise MeshConfigError(
                f"the mesh face needs its identity key (Ed25519, PEM) at {key_file} "
                "(AIDC_MCP_MESH_KEY_FILE)")
        config = cls(nats_url=env["AIDC_MCP_MESH_NATS_URL"].strip(),
                     namespace=env.get("AIDC_MCP_MESH_NAMESPACE", "").strip() or "3tears",
                     pod_id=pod_id,
                     issuer=env["AIDC_MCP_MESH_ISSUER"].strip(),
                     key_file=key_file,
                     customer_id=env.get("AIDC_MCP_MESH_CUSTOMER_ID", "").strip()
                     or _PLATFORM_CUSTOMER)
        # the key is loaded now, as the tool server will load it: one that does not load
        # refuses the server at start, never inside the face's task
        config.minter()
        return config

    def minter(self) -> IdentityMinter:
        """The server's identity: its key, under its pod id and the issuer. A key that is not
        an Ed25519 PEM (or cannot be read) is a MeshConfigError; from_env runs this, so it
        refuses the server at start."""
        try:
            return IdentityMinter.from_pem(self.key_file.read_bytes(), kid=self.pod_id,
                                           issuer=self.issuer,
                                           ttl_seconds=_IDENTITY_TTL_SECONDS)
        except Exception as exc:  # prawduct:allow prawduct/broad-except -- a config error at start
            raise MeshConfigError(f"the mesh identity key {self.key_file}: {exc}") from exc


def _require_canonical_uuid(pod_id: str) -> None:
    """Refuse a pod id that is not a uuid in its canonical form (lowercase, hyphenated, as
    `str(UUID)` renders it). 3tears names a tool pod by its `tool_pods.id` in every subject
    and grant it renders (its own events, its audit), and the pod id is also the identity's
    kid and the registration's pod: one spelling everywhere, so the subject this server
    publishes on is the one its grant names."""
    try:
        canonical = str(UUID(pod_id))
    except ValueError:
        canonical = ""
    if pod_id != canonical:
        raise MeshConfigError(
            f"AIDC_MCP_MESH_POD_ID {pod_id!r} is not the canonical uuid of a tool pod "
            "(the tool_pods.id the platform registered for this server, lowercase and "
            "hyphenated, e.g. 0f8e2a4c-6b1d-4e3f-9a7c-5d2b8e1f0a36)"
            + (f"; did you mean {canonical}?" if canonical else ""))


# --- the delivery subject (TRS-24) -------------------------------------------------------------

#: the event name of a callback's mesh copy, one token under the pod's own event subtree
DELIVERY_EVENT = "deliveries"


def delivery_subject(namespace: str, pod_id: str) -> str:
    """The subject this server publishes every callback's mesh copy on: the user's own,
    named by the server's own pod id (one per user's server, design-12). 3tears' tool-pod
    event subject, `{ns}.tools.events.{pod}.deliveries`: the pod's grant publishes its own
    subtree, the registry's `{ns}-tool-events` stream holds it, and an agent the operator
    granted this pod reads it (design-10 D5). Every other line of aidc reads the subject from
    here."""
    return str(Subjects.tool_pod_events(pod_id, DELIVERY_EVENT, namespace=namespace))


class SubjectChannel:
    """The mesh copy of a callback (service/callbacks.Channel): its body as JSON on the
    delivery subject, a JetStream publish that returns once the broker has it, with the
    delivery_id as the message id, so a retried copy the broker already holds is stored once."""

    name = "mesh"

    def __init__(self, subject: str) -> None:
        self.subject = subject
        self._nc: Any = None

    def bind(self, nc: Any) -> None:
        """The connection to publish on, once the mesh face has one."""
        self._nc = nc

    async def publish(self, body: dict[str, Any], *, delivery_id: str) -> None:
        nc = self._nc
        if nc is None:
            raise ConnectionError("the mesh face is not connected to NATS yet")
        await nc.jetstream_publish(
            subject=Subject.raw(self.subject),
            payload=json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode(),
            headers={"Nats-Msg-Id": delivery_id} if delivery_id else None)


# --- the tools on the mesh ----------------------------------------------------------------------

def _without_conversation(schema: dict[str, Any]) -> dict[str, Any]:
    props = {k: v for k, v in schema.get("properties", {}).items() if k != CONVERSATION}
    out = {**schema, "properties": props}
    if "required" in schema:
        out["required"] = [r for r in schema["required"] if r != CONVERSATION]
    return out


def _without_conversation_doc(description: str) -> str:
    """A tool's description without its `Args:` entry for conversation_id (the entry's line
    and the lines indented under it): the same argument _without_conversation drops from
    the schema, so the mesh is never told to pass what it refuses."""
    out: list[str] = []
    skip_deeper_than: int | None = None
    for line in description.splitlines(keepends=True):
        indent = len(line) - len(line.lstrip())
        if skip_deeper_than is not None:
            if line.strip() and indent > skip_deeper_than:
                continue
            skip_deeper_than = None
        if line.lstrip().startswith(f"{CONVERSATION}:"):
            skip_deeper_than = indent
            continue
        out.append(line)
    return "".join(out)


def _caller() -> Any:
    """The verified caller of the mesh call running now (3tears' call scope), or None."""
    scope = current_scope()
    return scope.context if scope is not None else None


class MeshTool(TearsTool):
    """One aidc tool as the mesh is shown and called: the same instance underneath."""

    face_mcp = True

    def __init__(self, tool: AidcTool) -> None:
        self.tool = tool
        self._takes_conversation = CONVERSATION in tool.mcp_schema().input_schema.get(
            "properties", {})

    def mcp_name(self) -> str:
        return self.tool.mcp_name()

    def mcp_version(self) -> str:
        return self.tool.mcp_version()

    def mcp_schema(self) -> MCPToolDefinition:
        own = self.tool.mcp_schema()
        # the description without the list of watched sessions: the mesh's copy of a tool's
        # definition is registered and kept, and a description that changed with every watch
        # would be a new definition each time. Without conversation_id, as the schema is.
        return MCPToolDefinition(
            name=own.name, version=own.version,
            description=_without_conversation_doc(self.tool.static_description()),
            input_schema=_without_conversation(own.input_schema),
            output_schema=own.output_schema)

    async def execute(self, ctx: CallContext | None = None, **arguments: Any) -> ToolResult:
        """The tool's result, with the platform code of a failure's aidc code on
        `error_code` (`PLATFORM_CODES`): a mesh caller's client branches on 3tears' codes
        and reads aidc's own from `metadata["error_code"]`."""
        return with_platform_code(await self._execute(ctx, **arguments))

    async def _execute(self, ctx: CallContext | None, **arguments: Any) -> ToolResult:
        name = self.tool.local_name
        caller = _caller()
        if CONVERSATION in arguments:
            return envelope_result(com.envelope_err(
                f"{CONVERSATION} is not an argument on the mesh: it is the caller's "
                "conversation, from its identity", code="invalid_argument"))
        if self._takes_conversation:
            conversation = getattr(caller, "conversation_id", None)
            if conversation is not None:
                arguments = {**arguments, CONVERSATION: str(conversation)}
            elif CONVERSATION in self.tool.mcp_schema().input_schema.get("required", []):
                return envelope_result(com.envelope_err(
                    f"{name} reports back to the caller's conversation, and this call carries "
                    "none in its identity", code="invalid_argument"))
        refusal = await authz.refusal_of(name, arguments)
        if refusal is not None:
            return envelope_result(refusal)
        return await self.tool.execute(ctx, **arguments)


def mesh_tools(tools: Iterable[AidcTool]) -> list[MeshTool]:
    """The tools the mesh is offered, over the local face's instances."""
    return [MeshTool(t) for t in tools if t.local_name not in NOT_ON_THE_MESH]


# --- the server ---------------------------------------------------------------------------------

def _id(value: Any) -> str:
    return str(value) if value is not None else ""


class AidcToolServer(ToolServer):
    """3tears' ToolServer, with every dispatch also written to aidc's access log (MCP-14,
    TRS-22): a call refused at the pod (an identity or proxy assertion that does not verify)
    never reaches a tool, and is recorded all the same. Written before the audit event is
    published, so a publish that fails loses nothing from the record of truth."""

    async def _publish_baseline_audit(self, *, request: Any, tool_name: str, tool_version: str,
                                      outcome: str, duration_ms: float,
                                      failure_reason: str | None) -> None:
        context = request.context if request is not None else None
        audit.log_event(
            "mesh_call", tool=tool_name, version=tool_version, outcome=outcome,
            duration_ms=round(duration_ms, 1),
            caller=_id(getattr(context, "agent_id", None)),
            user=_id(getattr(context, "user_id", None)),
            customer=_id(getattr(context, "customer_id", None)),
            conversation_id=_id(getattr(context, "conversation_id", None)),
            correlation_id=_id(getattr(context, "correlation_id", None)),
            **({"refused": failure_reason[:300]} if failure_reason else {}))
        await super()._publish_baseline_audit(
            request=request, tool_name=tool_name, tool_version=tool_version, outcome=outcome,
            duration_ms=duration_ms, failure_reason=failure_reason)


def build_server(config: MeshConfig, tools: Iterable[MeshTool], **overrides: Any) -> ToolServer:
    """The ToolServer for `config` with `tools` registered. `overrides` are ToolServer's own
    arguments (a test passes a client and the keys it verifies with)."""
    minter = config.minter()
    arguments: dict[str, Any] = {
        "namespace": config.namespace, "pod_id": config.pod_id,
        "nats_url": config.nats_url,
        "auth_token": lambda: minter.mint(config.pod_id, customer_id=config.customer_id),
        # the key the registration is signed with, which the registry binds each call's
        # delegated token to: the caller's identity then reaches this pod signed by the
        # registry, its conversation included
        "registration_key": lambda: minter.registration_key,
    }
    arguments.update(overrides)
    if "nats_client" in overrides:
        arguments.pop("nats_url", None)
        arguments.pop("auth_token", None)
    server = AidcToolServer(**arguments)
    for tool in tools:
        server.register(tool)
    return server


class MeshFace:
    """The mesh face in the server's process: started and stopped by its lifespan, started
    again when it stops on an error (the local face, when on, keeps serving), and its state
    for the server's status."""

    def __init__(self, config: MeshConfig, tools: Iterable[AidcTool]) -> None:
        self.config = config
        self.tools = mesh_tools(tools)
        self.channel = SubjectChannel(delivery_subject(config.namespace, config.pod_id))
        self.server: ToolServer | None = None
        self._task: asyncio.Task[None] | None = None
        self._stopping = False
        self.last_error = ""
        self.started_at = ""

    def new_server(self) -> ToolServer:
        server = build_server(self.config, self.tools)

        async def connected(nc: NatsClient) -> None:
            self.channel.bind(nc)
        server.add_connected_callback(connected)
        return server

    async def start(self) -> None:
        cbk.add_channel(self.channel)
        self._task = asyncio.create_task(self._run(), name="aidc-mesh-face")
        self._task.add_done_callback(self._ended)

    def _ended(self, task: asyncio.Task[None]) -> None:
        """The face's task ended. Only stop() ends it; anything else is a failure the loop
        did not catch, recorded where status and the log show it."""
        if task.cancelled() or task.exception() is None:
            return
        exc = task.exception()
        self.last_error = f"{type(exc).__name__}: {exc}"[:300]
        audit.log_event("mesh_face_failed", pod_id=self.config.pod_id, error=self.last_error)

    async def _run(self) -> None:
        pause = 1.0
        while not self._stopping:
            began = time.monotonic()
            try:
                # built inside the try: a tool server that cannot be built (its key, its
                # settings) is logged and tried again like one that stopped
                self.server = self.new_server()
                self.started_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
                audit.log_event("mesh_face_start", pod_id=self.config.pod_id,
                                namespace=self.config.namespace, tools=len(self.tools),
                                subject=self.channel.subject)
                await self.server.serve()
                if self._stopping:
                    return
                self.last_error = "the tool server stopped"
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # prawduct:allow prawduct/broad-except -- logged, restarted
                self.last_error = f"{type(exc).__name__}: {exc}"[:300]
            self.channel.bind(None)
            if time.monotonic() - began >= _HEALTHY_RUN_S:
                pause = 1.0   # it ran healthy: a new failure is retried soon again
            audit.log_event("mesh_face_stopped", pod_id=self.config.pod_id,
                            error=self.last_error, retry_in_s=pause)
            await asyncio.sleep(pause)
            pause = min(pause * 2, _RESTART_PAUSE_MAX_S)

    async def stop(self) -> None:
        self._stopping = True
        cbk.remove_channel(self.channel)
        server = self.server
        if server is not None:
            try:
                await server.shutdown()
            except Exception as exc:  # prawduct:allow prawduct/broad-except -- stopping anyway
                audit.log_event("mesh_face_shutdown_failed", error=repr(exc)[:300])
        if self._task is not None:
            self._task.cancel()
            (ended,) = await asyncio.gather(self._task, return_exceptions=True)
            if isinstance(ended, Exception):
                # the task had already failed (_ended logged it): said again at shutdown
                audit.log_event("mesh_face_stopped_after_failure", pod_id=self.config.pod_id,
                                error=f"{type(ended).__name__}: {ended}"[:300])

    def status(self) -> dict[str, Any]:
        server = self.server
        return {
            "pod_id": self.config.pod_id,
            "namespace": self.config.namespace,
            "nats_url": self.config.nats_url,
            "connected": bool(server is not None and server.is_connected),
            "ready": bool(server is not None and server.is_ready),
            "tools": len(self.tools),
            "refused_tools": [{"name": r.name, "code": r.code, "reason": r.reason}
                              for r in (server.refused_tools if server is not None else ())],
            "audit_publish_failures": audit_publish_failure_count(),
            # the hub's JWKS root key 3tears verifies the hub's signed key set with
            "jwks_root_pinned": bool(os.environ.get("THREETEARS_HUB_JWKS_ROOT_PUBLIC_KEY")),
            "delivery_subject": self.channel.subject,
            "deliveries": cbk.channel_status(self.channel.name),
            "last_error": self.last_error,
            "started_at": self.started_at,
        }
