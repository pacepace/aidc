"""Mesh delivery (TRS-24 as ruled 2026-12-01): every callback carries a delivery_id, the same
on its webhook POST and its mesh subject copy and on every retry of either; with the mesh
face on, each callback also goes out on the user's own subject, from the same watermark and
ledger, exactly once there, retried and dead-lettered on its own.

The subject copy is published through mesh.SubjectChannel onto a fake NATS client that
records what the broker would store (no NATS server)."""
import json
from typing import Any

import pytest

from aidc_mcp import mesh
from aidc_mcp import transcript as ts
from aidc_mcp.service import callbacks as cbk
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import invoke as inv
from aidc_mcp.service import state as ss
from tests.statefiles import dead_letters
from tests.test_transcript_delivery import (
    Recorder,
    _assistant,
    _mk_transcript,
    _nosleep,
    _user,
)

SUBJECT = mesh.delivery_subject("ns", "pod-1")


class FakeBroker:
    """A NATS client's JetStream publish: what the stream stores, deduplicated by message id
    as JetStream does, and failures on demand."""

    def __init__(self, fail_times: int = 0, always_fail: bool = False) -> None:
        self.attempts: list[dict[str, Any]] = []
        self.stored: list[dict[str, Any]] = []
        self.fail_times = fail_times
        self.always_fail = always_fail
        self._ids: set[str] = set()

    async def jetstream_publish(self, *, subject, payload, timeout=None, headers=None):
        body = json.loads(payload)
        msg_id = (headers or {}).get("Nats-Msg-Id", "")
        self.attempts.append({"subject": subject.path, "body": body, "msg_id": msg_id})
        if self.always_fail or len(self.attempts) <= self.fail_times:
            raise ConnectionError("no responders")
        if msg_id not in self._ids:
            self._ids.add(msg_id)
            self.stored.append(body)


@pytest.fixture
def subject():
    """The mesh face's subject channel, on while the test runs."""
    channel = mesh.SubjectChannel(SUBJECT)
    cbk.add_channel(channel)
    yield channel
    cbk.remove_channel(channel)


class WebhookRecorder(Recorder):
    """The webhook: every body it was sent, as post_turn would send it."""

    def __init__(self, **kw):
        super().__init__(**kw)
        self.bodies: list[dict[str, Any]] = []

    async def __call__(self, turn, attempt):
        self.bodies.append(cbk.callback_body(turn, "sess"))
        return await super().__call__(turn, attempt)


HIST = [_user("u0", "seed"), _assistant("a0", "SEED")]
NEW = [*HIST, _user("u1", "question"), _assistant("a1", "THE ANSWER")]


async def _drain(base, state, rec):
    await dlv._drain_transcript_once("sess", "conv", "http://cb", transcripts_base=base,
                                     state_dir=state, post_fn=rec, sleep_fn=_nosleep)


async def _one_reply(tmp_path, rec, broker=None, channel=None):
    base = tmp_path / "t"; state = tmp_path / "s"
    _mk_transcript(base, "sess", "sid1", HIST)
    await _drain(base, state, Recorder())           # baseline
    if channel is not None:
        channel.bind(broker)
    _mk_transcript(base, "sess", "sid1", NEW)
    await _drain(base, state, rec)
    return base, state


# --- the field, mesh off ---------------------------------------------------------------------------

async def test_with_the_mesh_off_the_webhook_alone_gets_the_reply_with_its_delivery_id(tmp_path):
    rec = WebhookRecorder()
    await _one_reply(tmp_path, rec)
    assert cbk.channels() == ()
    (body,) = rec.bodies
    assert body["delivery_id"] == cbk.delivery_id_for(
        "reply", "sess", "conv", ts.content_fingerprint("THE ANSWER"))
    assert body["content"].endswith("THE ANSWER")


async def test_a_retried_webhook_post_carries_the_same_delivery_id(tmp_path):
    rec = WebhookRecorder(fail_times=2)
    await _one_reply(tmp_path, rec)
    assert len(rec.bodies) == 3
    assert len({b["delivery_id"] for b in rec.bodies}) == 1


# --- both channels, one body, one id -----------------------------------------------------------------

async def test_a_reply_goes_to_the_webhook_and_the_subject_with_one_body_and_one_id(
        tmp_path, subject):
    rec = WebhookRecorder(); broker = FakeBroker()
    await _one_reply(tmp_path, rec, broker, subject)
    (hook_body,) = rec.bodies
    (attempt,) = broker.attempts
    assert attempt["subject"] == SUBJECT
    assert attempt["body"] == hook_body
    # the broker deduplicates a retried copy by it
    assert attempt["msg_id"] == hook_body["delivery_id"]


async def test_the_subject_copy_is_retried_on_its_own_with_the_same_id(tmp_path, subject):
    rec = WebhookRecorder(); broker = FakeBroker(fail_times=2)
    await _one_reply(tmp_path, rec, broker, subject)
    assert len(rec.bodies) == 1                       # the webhook went through at once
    assert len(broker.attempts) == 3
    assert len({a["msg_id"] for a in broker.attempts}) == 1
    assert broker.stored == [rec.bodies[0]]
    assert cbk.channel_counts["mesh"]["failed_attempts"] >= 2


async def test_each_channel_is_delivered_exactly_once_across_passes(tmp_path, subject):
    rec = WebhookRecorder(); broker = FakeBroker()
    base, state = await _one_reply(tmp_path, rec, broker, subject)
    await _drain(base, state, rec)
    await _drain(base, state, rec)
    assert len(rec.bodies) == 1 and len(broker.attempts) == 1
    ledger = ts.load_delivered(state, "sess", "conv")
    fp = ts.content_fingerprint("THE ANSWER")
    assert {fp, f"mesh:{fp}"} <= ledger


async def test_a_subject_copy_that_cannot_be_published_is_dead_lettered_on_its_own(
        tmp_path, subject):
    rec = WebhookRecorder(); broker = FakeBroker(always_fail=True)
    base, state = await _one_reply(tmp_path, rec, broker, subject)
    assert len(rec.bodies) == 1                       # the webhook delivered it
    letters = dead_letters(state, kind="reply")
    (letter,) = letters
    assert letter["channel"] == "mesh" and letter["turn_uuid"] == "a1"
    assert letter["body"] == rec.bodies[0]            # the copy it would have published
    assert letter["delivery_id"] == rec.bodies[0]["delivery_id"]
    # the watermark moved on; the turn is not published again (MCP-18: not head of line)
    assert ts.load_watermark(state, "sess", "conv").last_delivered_uuid == "a1"
    attempts = len(broker.attempts)
    await _drain(base, state, rec)
    assert len(broker.attempts) == attempts
    assert cbk.channel_counts["mesh"]["dead_lettered"] >= 1


async def test_a_webhook_that_fails_does_not_stop_the_subject_copy(tmp_path, subject):
    rec = WebhookRecorder(always_fail=True); broker = FakeBroker()
    _base, state = await _one_reply(tmp_path, rec, broker, subject)
    assert len(broker.stored) == 1
    (letter,) = dead_letters(state, kind="reply")
    assert "channel" not in letter                     # the webhook's own dead letter


async def test_a_reply_the_webhook_has_but_the_subject_lacks_goes_to_the_subject_alone(
        tmp_path, subject):
    # a restart cut the delivery short between the two: the webhook's ledger entry is there,
    # the subject's is not, and the watermark still stands before the turn
    base = tmp_path / "t"; state = tmp_path / "s"
    _mk_transcript(base, "sess", "sid1", HIST)
    await _drain(base, state, Recorder())
    fp = ts.content_fingerprint("THE ANSWER")
    ts.record_delivered(state, "sess", "conv", fp)
    broker = FakeBroker(); subject.bind(broker)
    rec = WebhookRecorder()
    _mk_transcript(base, "sess", "sid1", NEW)
    await _drain(base, state, rec)
    assert rec.bodies == []                            # not POSTed twice
    (attempt,) = broker.attempts
    assert attempt["msg_id"] == cbk.delivery_id_for("reply", "sess", "conv", fp)
    assert f"mesh:{fp}" in ts.load_delivered(state, "sess", "conv")


async def test_before_the_mesh_connects_a_copy_waits_in_retry_rather_than_being_lost(
        tmp_path, subject):
    # the channel has no connection: each attempt fails, the copy is retried and finally
    # dead-lettered, never dropped without a record
    rec = WebhookRecorder()
    _base, state = await _one_reply(tmp_path, rec, None, subject)
    (letter,) = dead_letters(state, kind="reply")
    assert letter["channel"] == "mesh"


# --- the other callbacks: a resend, a notice, an async result -----------------------------------------

async def test_a_resend_is_a_new_callback_with_a_new_id_on_both_channels(tmp_path, subject):
    rec = WebhookRecorder(); broker = FakeBroker()
    base, state = await _one_reply(tmp_path, rec, broker, subject)
    status, _turn = await dlv.resend_reply("sess", "conv", "http://cb", force=True,
                                           transcripts_base=base, state_dir=state,
                                           post_fn=rec, sleep_fn=_nosleep)
    assert status == "resent"
    first, again = rec.bodies
    assert again["delivery_id"] != first["delivery_id"]
    assert broker.attempts[-1]["msg_id"] == again["delivery_id"]


async def test_an_async_invoke_result_carries_a_delivery_id_on_both_channels(
        monkeypatch, subject):
    """session_invoke_async's result: its own body ({content, ok}), with the delivery_id, on
    the webhook and the subject, one attempt each (its webhook has never retried)."""
    broker = FakeBroker(); subject.bind(broker)
    posted: list[dict[str, Any]] = []

    class Resp:
        is_success = True
        status_code = 200
        text = ""

    class Client:
        def __init__(self, *a, **k): ...
        async def __aenter__(self): return self
        async def __aexit__(self, *a): return None
        async def post(self, url, json, headers):
            posted.append(json)
            return Resp()

    monkeypatch.setattr(inv.httpx, "AsyncClient", Client)
    monkeypatch.setattr(inv.orc, "orchestrator_callback_url", lambda: "http://cb")
    monkeypatch.setattr(inv.auth, "load_token", lambda: "t")

    async def claim(name, tool, prompt):
        return type("Run", (), {"stopped": False})(), None
    monkeypatch.setattr(inv, "claim_headless", claim)
    monkeypatch.setattr(inv.headless, "exec_argv", lambda c, r: ["true"])
    monkeypatch.setattr(inv.headless, "forget", lambda r: None)

    class Proc:
        returncode = 0
        async def communicate(self): return b"answer", b""

    async def spawn(*a, **k):
        return Proc()
    monkeypatch.setattr(inv.asyncio, "create_subprocess_exec", spawn)
    res = await inv.invoke_async(name="proj", prompt="q", conversation_id="conv-9")
    assert res["ok"] is True
    import asyncio
    await asyncio.gather(*list(ss.background_tasks))
    await asyncio.gather(*list(ss.background_tasks))
    (body,) = posted
    assert set(body) == {"content", "ok", "delivery_id"} and body["content"] == "answer"
    (attempt,) = broker.attempts
    assert attempt["body"] == body and attempt["msg_id"] == body["delivery_id"]
