"""A 3tears mesh in one process, for the mesh face's tests: a caller, the real registry proxy
(3tears-registry's `CallProxy`) with per-tool grants, and aidc's tool server (mesh.py) with
its real identity and proxy-assertion checks, joined by transports that deliver bytes and
nothing else (as 3tears' own composed tests do). No NATS server, nothing on the network.

The caller is 3tears' own `ToolCallClient`, so a test asserts on what a mesh caller is handed:
the reply on a success, the client's `ToolCallError` on a failure.

The proxy forwards each call with a delegated token the pod proves with its registration
key, the way a production registry and a declaring pod do: the caller's identity, its
conversation included, reaches aidc signed by the registry.
"""
from __future__ import annotations

import asyncio
import base64
import json
import time
import uuid
from collections.abc import Mapping
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from pydantic import BaseModel, SecretStr
from threetears.core.security import (
    PLATFORM_CUSTOMER_SENTINEL,
    DelegatedTokenSigner,
    IdentityClaims,
    ProxyAssertionSigner,
    access_token_hash,
    build_jwks,
    canonical_call_hash,
    generate_signing_keypair,
    jwk_thumbprint,
    make_pop_proof,
    sign_identity_token,
)
from threetears.core.testing.replay_guard import FakeReplayGuard
from threetears.core.tool_wire import CallRequest
from threetears.nats import IncomingMessage, Subject, set_default_namespace
from threetears.registry.auth import AllowAllLimitGuard
from threetears.registry.catalog import (
    AnnouncedDefinition,
    CatalogEntry,
    ToolCatalog,
    ToolDefinition,
    ToolEndpoint,
)
from threetears.registry.client import ToolCallClient, ToolCallError
from threetears.registry.proxy import CallProxy, ProxyCallResponse

from aidc_mcp import mesh

NAMESPACE = "aidctest"
#: the server's tool pod id: a tool_pods.id, a canonical uuid, as 3tears names a tool pod
POD_ID = "0f8e2a4c-6b1d-4e3f-9a7c-5d2b8e1f0a36"


class PodNats:
    """What aidc's tool server publishes and answers on: its replies to the proxy, its
    JetStream publishes (the audit events, the deliveries) and its plain ones (updates)."""

    max_payload = 16 * 1024 * 1024

    def __init__(self) -> None:
        self.replies: list[Any] = []
        self.jetstream: list[tuple[str, bytes, Mapping[str, str] | None]] = []
        self.raw: list[tuple[str, bytes]] = []
        self.fail_jetstream: BaseException | None = None

    async def publish_reply(self, *, reply_subject: str, message: Any) -> None:
        self.replies.append(message)

    async def jetstream_publish(self, *, subject: Subject, payload: bytes,
                                timeout: Any = None, headers: Mapping[str, str] | None = None
                                ) -> None:
        if self.fail_jetstream is not None:
            raise self.fail_jetstream
        self.jetstream.append((subject.path, payload, headers))

    async def publish_raw(self, *, subject: Subject, payload: bytes) -> None:
        self.raw.append((subject.path, payload))

    def audit_events(self) -> list[dict[str, Any]]:
        return [json.loads(p) for s, p, _h in self.jetstream if ".audit." in s]


class ProxyNats:
    """The proxy's forward hop, delivered in process to the pod; and its answers to callers."""

    def __init__(self, server: Any, pod: PodNats) -> None:
        self.server = server
        self.pod = pod
        self.forwarded: list[CallRequest] = []
        self.replies: list[Any] = []

    async def subscribe(self, **_kwargs: Any) -> Any:
        return object()

    async def unsubscribe(self, _sub: Any) -> None:
        return None

    async def request_raw(self, *, subject: Subject, payload: bytes, timeout: timedelta) -> bytes:
        self.forwarded.append(CallRequest.model_validate_json(payload))
        before = len(self.pod.replies)
        await self.server.handle_call(
            IncomingMessage(data=payload, reply_subject="_INBOX.proxy", subject=subject.path))
        reply: BaseModel = self.pod.replies[before]
        return reply.model_dump_json().encode("utf-8")

    async def publish_reply(self, *, reply_subject: str, message: Any) -> None:
        self.replies.append(message)

    async def publish_raw(self, *, subject: Subject, payload: bytes) -> None:
        return None


class CallerNats:
    """The caller's request to the proxy, in process; its conversation on the context, as
    the hub injects it."""

    def __init__(self, proxy: CallProxy, hop: ProxyNats, conversation: uuid.UUID | None) -> None:
        self.proxy = proxy
        self.hop = hop
        self.conversation = conversation

    async def request(self, *, subject: Subject, message: Any, response_type: Any,
                      timeout: timedelta) -> Any:
        if self.conversation is not None:
            message = message.model_copy(update={"context": message.context.model_copy(
                update={"conversation_id": self.conversation})})
        before = len(self.hop.replies)
        await self.proxy.handle_call(IncomingMessage(
            data=message.model_dump_json().encode("utf-8"), reply_subject="_INBOX.caller",
            subject=subject.path))
        for _ in range(500):
            if len(self.hop.replies) > before:
                break
            await asyncio.sleep(0.01)
        return response_type.model_validate_json(self.hop.replies[before].model_dump_json())


class Grants:
    """The registry's per-tool grants: (caller, tool) pairs, nothing else."""

    def __init__(self) -> None:
        self.granted: set[tuple[str, str]] = set()

    async def is_authorized(self, agent_id: str, user_id: str | None, tool_name: str,
                            tool_version: str, *, principal_is_tool_pod: bool) -> bool:
        return (str(agent_id), tool_name) in self.granted


class _PopSigner:
    def __init__(self, key: Ed25519PrivateKey) -> None:
        self.key = key

    def sign(self, *, access_token: str, tool_name: str, arguments: dict[str, Any],
             correlation_id: str | None) -> str:
        return make_pop_proof(holder_key=self.key, access_token_hash=access_token_hash(access_token),
                              body_hash=canonical_call_hash(tool_name, arguments, correlation_id),
                              nonce=str(uuid.uuid4()), iat=int(time.time()))


def write_key(path: Path) -> Ed25519PrivateKey:
    key = Ed25519PrivateKey.generate()
    path.write_bytes(key.private_bytes(serialization.Encoding.PEM,
                                       serialization.PrivateFormat.PKCS8,
                                       serialization.NoEncryption()))
    return key


@dataclass
class Mesh:
    server: Any
    pod: PodNats
    hop: ProxyNats
    proxy: CallProxy
    grants: Grants
    hub_key: Any
    clients: dict[uuid.UUID, ToolCallClient] = field(default_factory=dict)

    def caller(self, conversation: uuid.UUID | None = None) -> tuple[uuid.UUID, ToolCallClient]:
        """A new caller (a principal the hub signed a token for) and its client."""
        caller = uuid.uuid7()
        holder = Ed25519PrivateKey.generate()
        now = int(time.time())
        token = sign_identity_token(IdentityClaims(
            sub=str(caller), customer_id=PLATFORM_CUSTOMER_SENTINEL, sid="sid-1", pod_id="pod-1",
            iss="hub", iat=now, exp=now + 600, cnf=jwk_thumbprint(holder.public_key())),
            signing_key=self.hub_key, kid="kid-1")
        client = ToolCallClient(CallerNats(self.proxy, self.hop, conversation),
                                principal_id=caller, identity_token=lambda: token,
                                pop_signer=_PopSigner(holder))
        return caller, client

    def grant(self, caller: uuid.UUID, *tools: str) -> None:
        for t in tools:
            self.grants.granted.add((str(caller), t))

    async def call(self, client: ToolCallClient, tool: str, arguments: dict[str, Any]
                   ) -> ProxyCallResponse:
        """One call through the proxy, as a mesh caller makes it: what 3tears'
        `ToolCallClient` hands back for a success. A failure raises the client's
        `ToolCallError` (`refused` returns it), so what a test sees is what a caller sees,
        never the raw reply on the hop."""
        return await client.call(tool, self.server_version, arguments)

    async def refused(self, client: ToolCallClient, tool: str, arguments: dict[str, Any]
                      ) -> ToolCallError:
        """One call that must fail: the `ToolCallError` 3tears' client raised for it (its
        platform `error_code`, the message, and the failed answer's `content` and
        `metadata`)."""
        try:
            reply = await self.call(client, tool, arguments)
        except ToolCallError as exc:
            return exc
        raise AssertionError(f"{tool} succeeded where a refusal was expected: {reply.content}")

    @property
    def server_version(self) -> str:
        return next(iter(self.server._tools.values())).mcp_version()


async def build(tmp_path: Path, tools: list[Any]) -> Mesh:
    """aidc's tool server serving `tools`, behind a real registry proxy that grants nothing
    until the test says so."""
    set_default_namespace(NAMESPACE)
    hub_priv, hub_pub = generate_signing_keypair()
    seed = base64.urlsafe_b64encode(Ed25519PrivateKey.generate().private_bytes_raw()).decode()
    assertions = ProxyAssertionSigner.from_secret(SecretStr(seed))
    delegated_key = Ed25519PrivateKey.generate()
    delegated = DelegatedTokenSigner(signing_key=delegated_key,
                                     kid=jwk_thumbprint(delegated_key.public_key()))
    jwks = {"keys": [*build_jwks({"kid-1": hub_pub})["keys"], *assertions.public_jwks()["keys"],
                     *build_jwks({delegated.kid: delegated_key.public_key()})["keys"]]}
    key_file = tmp_path / "identity-key.pem"
    pod_key = write_key(key_file)
    config = mesh.MeshConfig(nats_url="nats://unused:4222", namespace=NAMESPACE, pod_id=POD_ID,
                             issuer="aidc-test", key_file=key_file, customer_id="3tears-platform")
    pod = PodNats()
    server = mesh.build_server(config, tools, nats_client=pod, jwks_provider=lambda: jwks,
                               assertion_replay_guard=FakeReplayGuard())
    catalog = ToolCatalog()
    now = datetime.now(UTC)
    for tool in tools:
        schema = tool.mcp_schema()
        definition = ToolDefinition(description=schema.description,
                                    input_schema=schema.input_schema,
                                    output_schema=schema.output_schema, timeout_seconds=30.0)
        await catalog.register(CatalogEntry(
            tool_name=tool.mcp_name(), tool_version=tool.mcp_version(),
            full_name=f"{tool.mcp_name()}@{tool.mcp_version()}",
            endpoints=[ToolEndpoint(
                pod_id=POD_ID, status="available",
                holder_jkt=jwk_thumbprint(pod_key.public_key()), proves_delegation=True,
                definitions={definition.digest: AnnouncedDefinition(
                    definition=definition, first_announced=now, last_announced=now)})]))
    grants = Grants()
    proxy = CallProxy(catalog, grants, FakeReplayGuard(), limit_guard=AllowAllLimitGuard(),
                      namespace=NAMESPACE, jwks_provider=lambda: jwks,
                      proxy_signer=assertions, delegated_signer=delegated)
    hop = ProxyNats(server, pod)
    await proxy.start(hop)
    return Mesh(server=server, pod=pod, hop=hop, proxy=proxy, grants=grants, hub_key=hub_priv)
