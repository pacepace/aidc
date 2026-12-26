"""The mesh face (TRS-19..22): aidc's tools on a 3tears mesh, behind the registry's grants.

The calls go through a mesh in one process (tests/meshcall.py): a caller on 3tears' own
`ToolCallClient` with a hub-signed identity, the real 3tears registry proxy with per-tool
grants, and aidc's tool server with 3tears' own identity and proxy-assertion checks. A test
reads what that client hands a caller: the reply, or its `ToolCallError`.
"""
from __future__ import annotations

import asyncio
import json
import re
import uuid
from typing import Any

import pytest
from threetears.agent.audit import audit_publish_failure_count
from threetears.agent.tools.call_scope import ToolCallScope, enter_call_scope
from threetears.core.tool_wire import CallContext
from threetears.nats import IncomingMessage
from threetears.tool_contract.mcp_face import mesh_call_context, mesh_context_parameter
from threetears.tool_contract.tool import TOOL_RESULT_ERROR_CODES

from aidc_mcp import mesh, scope
from aidc_mcp.service import common as com
from aidc_mcp.service import config as orc
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import sessions as ses
from aidc_mcp.service import state as ss
from aidc_mcp.tearstools import PLATFORM_CODES, build_tools, sessions
from tests import meshcall, toolcall


def events(log, kind: str) -> list[dict[str, Any]]:
    """The access log's events of `kind`, oldest first."""
    if not log.exists():
        return []
    rows = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines() if line]
    return [r for r in rows if r.get("kind") == kind]


@pytest.fixture
def watch_stubs(monkeypatch):
    """session_watch with a callback URL and no transcript watcher behind it."""
    async def baseline(name, conversation_id):
        return None

    async def fake_watcher(*a, **k):
        await asyncio.Event().wait()
    monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "http://cb")
    monkeypatch.setattr(dlv, "_baseline_watermark", baseline)
    monkeypatch.setattr(dlv, "_run_transcript_watcher", fake_watcher)


@pytest.fixture
async def the_mesh(tmp_path):
    return await meshcall.build(tmp_path, mesh.mesh_tools(build_tools()))


def _envelope(answer) -> dict[str, Any]:
    """aidc's envelope: a reply's content, or a ToolCallError's (the failed answer's)."""
    return json.loads(answer.content)


# --- what the mesh is offered -------------------------------------------------------------------

def test_the_mesh_offers_every_tool_but_the_blocking_invoke_under_its_mesh_name():
    tools = {t.mcp_name() for t in mesh.mesh_tools(build_tools())}
    local = {t.local_name for t in build_tools()}
    assert tools == {f"aidc.{n}" for n in local - {"session_invoke"}}
    assert "aidc.session_invoke_async" in tools and "aidc.session_interrupt" in tools


def test_no_mesh_tool_takes_conversation_id_as_an_argument():
    for tool in mesh.mesh_tools(build_tools()):
        schema = tool.mcp_schema().input_schema
        assert "conversation_id" not in schema.get("properties", {}), tool.mcp_name()
        assert "conversation_id" not in schema.get("required", []), tool.mcp_name()
    # and the local face's tools still do (the guard above reaches a real argument)
    assert "conversation_id" in toolcall.instance("session_watch").mcp_schema().input_schema[
        "properties"]


def test_a_mesh_tool_is_the_local_face_instance_underneath():
    local = build_tools()
    assert all(m.tool in local for m in mesh.mesh_tools(local))


def test_3tears_finds_the_call_context_a_mesh_tool_takes():
    # the ToolServer hands progress and log senders only to a tool whose execute declares the
    # context the way 3tears' MCP face reads it (U13)
    for tool in mesh.mesh_tools(build_tools()):
        assert mesh_context_parameter(tool) == "ctx", tool.mcp_name()


# --- the registry decides who may call (TRS-21) ------------------------------------------------

async def test_an_ungranted_caller_is_refused_by_the_registry_and_never_reaches_aidc(
        the_mesh, tmp_path):
    m = the_mesh
    _caller, client = m.caller()
    refused = await m.refused(client, "aidc.session_list", {})
    # 3tears' registry refuses an ungranted principal with this code, before forwarding
    assert refused.error_code == "TOOL_NOT_AUTHORIZED"
    assert refused.metadata is None                # nothing of aidc's: it never ran
    assert m.hop.forwarded == []
    assert events(tmp_path / "access.log", "mesh_call") == []


async def test_a_grant_for_one_tool_is_not_a_grant_for_another(the_mesh):
    m = the_mesh
    caller, client = m.caller()
    m.grant(caller, "aidc.session_list")
    refused = await m.refused(client, "aidc.file_put",
                              {"name": "proj", "path": "x", "content": ""})
    assert refused.error_code == "TOOL_NOT_AUTHORIZED"
    assert m.hop.forwarded == []


async def test_a_granted_caller_outside_the_scope_is_refused_out_of_scope(
        the_mesh, monkeypatch, tmp_path):
    m = the_mesh
    monkeypatch.setenv(scope.ENV, "other")
    caller, client = m.caller(uuid.uuid4())
    m.grant(caller, "aidc.session_status")
    refused = await m.refused(client, "aidc.session_status", {"name": "proj"})
    assert len(m.hop.forwarded) == 1               # the registry let it through: granted
    # the platform code a scope refusal means, and aidc's own code beside it
    assert refused.error_code == "PERMISSION_DENIED"
    assert refused.metadata == {"error_code": "out_of_scope"}
    assert _envelope(refused)["error_code"] == "out_of_scope"
    assert "other" in str(refused)                 # the message names the allowed sessions
    refused = events(tmp_path / "access.log", "tool_call")
    assert refused and refused[-1]["refused"] == "out_of_scope"
    assert events(tmp_path / "access.log", "mesh_call")[-1]["outcome"] == "failure"


# --- a granted call: delivered, the conversation from the identity, audited twice ------------------

async def test_a_granted_call_runs_in_the_callers_conversation_and_is_audited_in_both_places(
        the_mesh, watch_stubs, tmp_path):
    m = the_mesh
    conversation = uuid.uuid4()
    caller, client = m.caller(conversation)
    m.grant(caller, "aidc.session_watch")
    reply = await m.call(client, "aidc.session_watch", {"name": "proj"})
    assert reply.success is True and reply.error_code is None
    assert _envelope(reply)["data"]["status"] == "watching"
    # the webhook goes to the conversation the registry signed into the call's identity
    assert dlv.watched_conversation("proj") == str(conversation)
    assert "proj" in ss.session_watchers
    # the mesh's audit event, published by the tool server
    (event,) = [e for e in m.pod.audit_events() if e["event_type"] == "tool.call"]
    assert event["outcome"] == "success"
    assert event["calling_agent_id"] == str(caller)
    assert event["conversation_id"] == str(conversation)
    assert event["details"]["tool_name"] == "aidc.session_watch"
    # and the access log, the record of truth
    (logged,) = events(tmp_path / "access.log", "mesh_call")
    assert logged["tool"] == "aidc.session_watch" and logged["outcome"] == "success"
    assert logged["caller"] == str(caller) and logged["conversation_id"] == str(conversation)


async def test_conversation_id_in_the_arguments_is_refused_on_the_mesh(
        the_mesh, watch_stubs):
    m = the_mesh
    caller, client = m.caller(uuid.uuid4())
    m.grant(caller, "aidc.session_watch")
    refused = await m.refused(client, "aidc.session_watch",
                              {"name": "proj", "conversation_id": "someone-elses"})
    assert refused.error_code == "MALFORMED_REQUEST"
    assert refused.metadata == {"error_code": "invalid_argument"}
    assert _envelope(refused)["error_code"] == "invalid_argument"
    assert "conversation_id is not an argument on the mesh" in str(refused)
    assert "proj" not in ss.session_watchers


async def test_a_call_that_needs_a_conversation_and_has_none_is_refused(the_mesh, watch_stubs):
    m = the_mesh
    caller, client = m.caller(None)
    m.grant(caller, "aidc.session_invoke_async")
    refused = await m.refused(client, "aidc.session_invoke_async",
                              {"name": "proj", "prompt": "hi"})
    assert refused.error_code == "MALFORMED_REQUEST"
    assert refused.metadata == {"error_code": "invalid_argument"}
    assert "conversation" in _envelope(refused)["error"]


# --- fail-closed at the pod, and audit failures counted (TRS-20, TRS-22) ------------------------

async def test_a_call_that_did_not_come_through_the_registry_is_refused_and_still_logged(
        the_mesh, tmp_path):
    m = the_mesh
    # a body published straight to the pod's subject: no hub token, no proxy assertion
    body = {"tool_name": "aidc.session_list", "tool_version": m.server_version,
            "arguments": {}, "context": {"correlation_id": str(uuid.uuid4())}}
    await m.server.handle_call(IncomingMessage(
        data=json.dumps(body).encode(), reply_subject="_INBOX.x",
        subject=f"{meshcall.NAMESPACE}.tools.internal.{meshcall.POD_ID}"))
    assert m.pod.replies[-1].success is False
    assert m.pod.replies[-1].error_code == "IDENTITY_REFUSED"
    (logged,) = events(tmp_path / "access.log", "mesh_call")
    assert logged["outcome"] == "failure" and "identity" in logged["refused"]


async def test_a_failed_audit_publish_is_counted_and_the_call_is_in_the_access_log(
        the_mesh, tmp_path, watch_stubs):
    m = the_mesh
    caller, client = m.caller()
    m.grant(caller, "aidc.session_unwatch")
    m.pod.fail_jetstream = RuntimeError("no audit stream")
    before = audit_publish_failure_count()
    reply = await m.call(client, "aidc.session_unwatch", {"name": "proj"})
    assert reply.success is True                       # the call itself is not affected
    assert _envelope(reply)["ok"] is True
    assert audit_publish_failure_count() == before + 1
    assert events(tmp_path / "access.log", "mesh_call")[-1]["outcome"] == "success"


# --- what a mesh caller is handed for each aidc code (TRS-10) -------------------------------------

def test_every_aidc_code_is_mapped_to_a_platform_code_or_deliberately_not():
    """One table: every aidc code is in it, each with one of 3tears' platform codes or None."""
    assert set(PLATFORM_CODES) == com.ERROR_CODES
    assert set(PLATFORM_CODES.values()) - {None} <= TOOL_RESULT_ERROR_CODES
    # the meanings this table is held to: a call to fix, and the authorizer's refusals
    assert PLATFORM_CODES["invalid_argument"] == "MALFORMED_REQUEST"
    assert {c for c, p in PLATFORM_CODES.items() if p == "PERMISSION_DENIED"} == {
        "out_of_scope", "create_not_allowed", "repo_not_allowed", "tainted"}


@pytest.fixture
def status_answers(monkeypatch):
    """session_status answering whatever envelope the test sets."""
    answer: dict[str, Any] = {}

    async def status(name):
        return answer["envelope"]
    monkeypatch.setattr(ses, "status", status)
    return answer


@pytest.mark.parametrize("code", sorted(com.ERROR_CODES))
async def test_a_mesh_caller_gets_each_aidc_code_and_its_platform_code(
        the_mesh, status_answers, code):
    m = the_mesh
    status_answers["envelope"] = com.envelope_err(f"failed with {code}", code=code)
    caller, client = m.caller()
    m.grant(caller, "aidc.session_status")
    refused = await m.refused(client, "aidc.session_status", {"name": "proj"})
    # the platform code where one means the same, else the client's placeholder for none
    assert refused.error_code == (PLATFORM_CODES[code] or "UNKNOWN")
    # aidc's own code, always: in the metadata and in the envelope, unchanged
    assert refused.metadata == {"error_code": code}
    assert _envelope(refused) == {"ok": False, "error": f"failed with {code}",
                                  "error_code": code}
    assert f"failed with {code}" in str(refused)


async def test_an_aidc_code_with_no_platform_code_still_reaches_the_caller(
        the_mesh, status_answers):
    m = the_mesh
    status_answers["envelope"] = com.envelope_err("There is no session named 'proj'.",
                                                  code="no_such_session")
    caller, client = m.caller()
    m.grant(caller, "aidc.session_status")
    refused = await m.refused(client, "aidc.session_status", {"name": "proj"})
    assert PLATFORM_CODES["no_such_session"] is None
    assert refused.error_code == "UNKNOWN"
    assert refused.metadata == {"error_code": "no_such_session"}
    assert _envelope(refused)["error_code"] == "no_such_session"


async def test_a_mesh_success_carries_no_code_and_the_envelope_as_its_content(
        the_mesh, status_answers):
    m = the_mesh
    status_answers["envelope"] = {"ok": True, "data": {"name": "proj", "running": True}}
    caller, client = m.caller()
    m.grant(caller, "aidc.session_status")
    reply = await m.call(client, "aidc.session_status", {"name": "proj"})
    assert reply.success is True and reply.error_code is None
    assert _envelope(reply) == {"ok": True, "data": {"name": "proj", "running": True}}


async def test_the_local_face_keeps_aidc_code_and_names_no_platform_code(status_answers):
    """The platform code is the mesh face's: the shared tool's own result names none, so the
    local MCP face carries aidc's code as the protocol code (TRS-05)."""
    status_answers["envelope"] = com.envelope_err("not yours", code="out_of_scope")
    result = await toolcall.instance("session_status").run(name="proj")
    assert result.error_code is None
    assert result.metadata == {"error_code": "out_of_scope"}


# --- progress over the mesh (U13) ----------------------------------------------------------------

async def test_a_mesh_call_reports_its_progress_through_the_context_3tears_hands_it(monkeypatch):
    phases: list[tuple[str, Any]] = []

    async def create(*, progress=None, **kwargs):
        await progress("creating the network")
        await progress("starting the session")
        return {"ok": True, "data": {"created": kwargs["name"]}}
    monkeypatch.setattr(sessions.ses, "create", create)
    monkeypatch.setattr(scope, "session_create_enabled", lambda: True)

    async def progress_sender(progress, total, message):
        phases.append(("progress", message))

    async def log_sender(level, data, logger):
        phases.append(("log", data))
    tool = next(t for t in mesh.mesh_tools(build_tools()) if t.mcp_name() == "aidc.session_create")
    ctx = mesh_call_context(tool_name=tool.mcp_name(), progress_token="p1",
                            progress_sender=progress_sender, log_sender=log_sender,
                            log_levels=frozenset({"info"}), cancelled=asyncio.Event())
    result = await tool.run(ctx=ctx, name="newsess")
    assert result.success, result.content
    assert phases == [("progress", "creating the network"), ("log", "creating the network"),
                      ("progress", "starting the session"), ("log", "starting the session")]


# --- one suite of tool behaviour, either face (TRS-19) -------------------------------------------

_SAME = [
    ("session_status", {"name": "ghost-session"}),
    ("repo_status", {"name": "ghost-session"}),
    ("file_get", {"name": "ghost-session", "path": "../etc/passwd"}),
    ("session_watch", {"name": "proj"}),
    ("session_unwatch", {"name": "proj"}),
    ("session_end", {"name": "proj"}),
    ("session_queue_cancel", {"name": "proj", "prompt_id": "p-none"}),
]


@pytest.mark.parametrize(("tool_name", "arguments"), _SAME, ids=[t for t, _ in _SAME])
@pytest.mark.parametrize("scoped", [False, True], ids=["unscoped", "scoped"])
async def test_a_tool_answers_the_same_on_either_face(tool_name, arguments, scoped,
                                                      watch_stubs, monkeypatch):
    if scoped:
        monkeypatch.setenv(scope.ENV, "proj")
    conversation = str(uuid.uuid4())
    local_arguments = dict(arguments)
    if "conversation_id" in toolcall.instance(tool_name).mcp_schema().input_schema["properties"]:
        local_arguments["conversation_id"] = conversation
    local = await toolcall.call(tool_name, **local_arguments)
    ss.session_watchers.clear()
    tool = next(t for t in mesh.mesh_tools(build_tools()) if t.tool.local_name == tool_name)
    async with enter_call_scope(ToolCallScope(context=CallContext(
            conversation_id=uuid.UUID(conversation)))):
        on_mesh = json.loads((await tool.run(**arguments)).content)
    assert on_mesh == local


# --- the face's settings and its life in the server ----------------------------------------------

def _env(tmp_path, **over):
    key = tmp_path / "k.pem"
    meshcall.write_key(key)
    env = {"AIDC_MCP_MESH_NATS_URL": "nats://nats.mesh:4222", "AIDC_MCP_MESH_POD_ID": POD,
           "AIDC_MCP_MESH_ISSUER": "the-hub", "AIDC_MCP_MESH_KEY_FILE": str(key)}
    env.update(over)
    return {k: v for k, v in env.items() if v is not None}


#: a tool pod's id as the platform registers it: its tool_pods.id, a canonical uuid
POD = meshcall.POD_ID


def test_the_mesh_settings_name_what_is_missing(tmp_path):
    with pytest.raises(mesh.MeshConfigError) as err:
        mesh.MeshConfig.from_env(_env(tmp_path, AIDC_MCP_MESH_POD_ID=None))
    assert "AIDC_MCP_MESH_POD_ID" in str(err.value)
    with pytest.raises(mesh.MeshConfigError):
        mesh.MeshConfig.from_env(_env(tmp_path, AIDC_MCP_MESH_KEY_FILE=str(tmp_path / "none")))
    config = mesh.MeshConfig.from_env(_env(tmp_path))
    assert (config.namespace, config.customer_id) == ("3tears", "3tears-platform")
    assert config.pod_id == POD


@pytest.mark.parametrize(("pod_id", "suggested"), [
    ("pod-7", None),                                  # not a uuid at all
    ("*", None),                                      # a wildcard would name every pod
    (POD.upper(), POD),                               # a uuid, not in its canonical spelling
    (POD.replace("-", ""), POD),
    ("{" + POD + "}", POD),
])
def test_a_pod_id_that_is_not_a_canonical_uuid_is_refused_at_start(tmp_path, pod_id,
                                                                  suggested):
    """3tears names a tool pod by its canonical tool_pods.id in its subjects and grants: a pod
    id in any other spelling is refused when the settings are read, as a bad key is, never by
    a publish the broker refuses later."""
    with pytest.raises(mesh.MeshConfigError) as err:
        mesh.MeshConfig.from_env(_env(tmp_path, AIDC_MCP_MESH_POD_ID=pod_id))
    assert "AIDC_MCP_MESH_POD_ID" in str(err.value)
    assert (suggested in str(err.value)) if suggested else ("did you mean" not in str(err.value))


def test_a_key_that_is_not_ed25519_is_refused_at_start(tmp_path):
    bad = tmp_path / "bad.pem"
    # prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
    bad.write_text("-----BEGIN PRIVATE KEY-----\nnot a key\n-----END PRIVATE KEY-----\n")
    # refused when the settings are read, as the tool server would load it
    with pytest.raises(mesh.MeshConfigError) as err:
        mesh.MeshConfig.from_env(_env(tmp_path, AIDC_MCP_MESH_KEY_FILE=str(bad)))
    assert str(bad) in str(err.value)


def test_the_mesh_description_never_offers_conversation_id_as_an_argument():
    for tool in mesh.mesh_tools(build_tools()):
        description = tool.mcp_schema().description
        assert tool.mcp_name().startswith("aidc.")
        assert not re.search(r"^\s*conversation_id\s*:", description, re.MULTILINE), (
            tool.mcp_name())
    # the transformation of the local face's own description, not a copy of it
    invoke = next(t for t in mesh.mesh_tools(build_tools())
                  if t.tool.local_name == "session_invoke_async")
    local = invoke.tool.static_description()
    assert "conversation_id:" in local
    shown = invoke.mcp_schema().description
    assert "    prompt: the prompt to run." in shown and "result is delivered" not in shown


async def test_a_tool_server_that_cannot_be_built_is_logged_and_tried_again(
        tmp_path, monkeypatch):
    face = mesh.MeshFace(mesh.MeshConfig.from_env(_env(tmp_path)), build_tools())
    builds = []

    def new_server():
        builds.append(1)
        raise mesh.MeshConfigError("the key went away")
    monkeypatch.setattr(face, "new_server", new_server)
    real_sleep = asyncio.sleep
    monkeypatch.setattr(mesh.asyncio, "sleep", lambda s: real_sleep(0))
    await face.start()
    for _ in range(50):
        if len(builds) >= 2:
            break
        await real_sleep(0)
    assert len(builds) >= 2                            # the restart path ran
    assert "the key went away" in face.status()["last_error"]
    logged = [json.loads(line) for line in (tmp_path / "access.log").read_text().splitlines()]
    assert any(e["kind"] == "mesh_face_stopped" and "the key went away" in e["error"]
               for e in logged)
    await face.stop()


async def test_a_face_task_that_failed_is_logged_and_said_again_at_stop(tmp_path, monkeypatch):
    face = mesh.MeshFace(mesh.MeshConfig.from_env(_env(tmp_path)), build_tools())

    async def broken_run():
        raise RuntimeError("outside the loop")
    monkeypatch.setattr(face, "_run", broken_run)
    await face.start()
    await asyncio.sleep(0)
    await asyncio.sleep(0)
    assert "outside the loop" in face.status()["last_error"]
    await face.stop()
    logged = [json.loads(line) for line in (tmp_path / "access.log").read_text().splitlines()]
    kinds = [e["kind"] for e in logged]
    assert "mesh_face_failed" in kinds and "mesh_face_stopped_after_failure" in kinds


async def test_the_restart_pause_starts_again_after_a_healthy_run(tmp_path, monkeypatch):
    face = mesh.MeshFace(mesh.MeshConfig.from_env(_env(tmp_path)), build_tools())
    clock = [0.0]
    monkeypatch.setattr(mesh.time, "monotonic", lambda: clock[0])
    pauses = []
    runs = []

    class Server:
        is_connected = is_ready = False
        refused_tools = ()

        async def serve(self):
            runs.append(1)
            # runs 1-3 fail at once; run 4 serves an hour, then fails
            clock[0] += 3600.0 if len(runs) == 4 else 0.0
            if len(runs) >= 6:
                face._stopping = True
                return
            raise ConnectionError("blip")

        async def shutdown(self):
            return None

    async def pause(seconds):
        pauses.append(seconds)
    monkeypatch.setattr(face, "new_server", Server)
    monkeypatch.setattr(mesh.asyncio, "sleep", pause)
    await face._run()
    assert pauses == [1.0, 2.0, 4.0, 1.0, 2.0]


def test_the_delivery_subject_is_the_servers_own():
    assert mesh.delivery_subject("ns", POD) == f"ns.tools.events.{POD}.deliveries"


def test_the_delivery_subject_is_what_3tears_renders_for_the_pod(tmp_path):
    """The subject is 3tears' own tool-pod event subject for this pod, inside the subtree its
    minted grant publishes and a granted consumer filters on, and captured by the stream the
    registry declares."""
    from threetears.nats import Subjects
    config = mesh.MeshConfig.from_env(_env(tmp_path, AIDC_MCP_MESH_NAMESPACE="meshns"))
    face = mesh.MeshFace(config, build_tools())
    assert face.channel.subject == str(
        Subjects.tool_pod_events(POD, "deliveries", namespace="meshns"))
    granted = str(Subjects.tool_pod_events_pod_wildcard(POD, namespace="meshns"))
    assert face.channel.subject.startswith(granted.removesuffix("*"))
    assert "." not in face.channel.subject.removeprefix(granted.removesuffix("*"))
    captured = str(Subjects.tool_pod_events_wildcard(namespace="meshns"))
    assert face.channel.subject.startswith(captured.removesuffix(">"))


async def test_the_face_starts_again_after_its_tool_server_stops_on_an_error(
        tmp_path, monkeypatch):
    face = mesh.MeshFace(mesh.MeshConfig.from_env(_env(tmp_path)), build_tools())
    starts = []

    class Server:
        is_connected = False
        is_ready = False
        refused_tools = ()

        def __init__(self):
            self.stopped = asyncio.Event()

        async def serve(self):
            starts.append(1)
            if len(starts) == 1:
                raise ConnectionError("platform not ready")
            await self.stopped.wait()

        async def shutdown(self):
            self.stopped.set()
    monkeypatch.setattr(face, "new_server", Server)
    monkeypatch.setattr(mesh, "_RESTART_PAUSE_MAX_S", 0.01)
    real_sleep = asyncio.sleep
    monkeypatch.setattr(mesh.asyncio, "sleep", lambda s: real_sleep(0))
    await face.start()
    for _ in range(50):
        if len(starts) >= 2:
            break
        await real_sleep(0)
    assert len(starts) == 2
    status = face.status()
    assert "platform not ready" in status["last_error"]
    assert status["delivery_subject"] == f"3tears.tools.events.{POD}.deliveries"
    assert "audit_publish_failures" in status
    assert face.channel in mesh.cbk.channels()
    await face.stop()
    assert face.channel not in mesh.cbk.channels()


def test_a_result_that_already_names_a_platform_code_keeps_it():
    """with_platform_code leaves a result that names its own platform code as it is, even
    when its aidc code maps to another one."""
    from threetears.tool_contract import ToolResult

    from aidc_mcp.tearstools.base import with_platform_code
    given = ToolResult(success=False, content="{}", error="busy", error_code="CONFLICT",
                       metadata={"error_code": "invalid_argument"})
    assert with_platform_code(given) is given


def test_a_mesh_config_built_directly_refuses_a_pod_id_that_is_not_canonical(tmp_path):
    with pytest.raises(mesh.MeshConfigError):
        mesh.MeshConfig(nats_url="nats://n:4222", namespace="ns", pod_id="Pod-7", issuer="i",
                        key_file=tmp_path / "k.pem", customer_id="c")
