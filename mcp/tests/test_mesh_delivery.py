"""Mesh delivery (TRS-24 as ruled 2026-12-01): every callback carries a delivery_id, the same
on its webhook POST and its mesh subject copy and on every retry of either; with the mesh
face on, each callback also goes out on the user's own subject, from the same watermark and
ledger, exactly once there, retried and dead-lettered on its own, apart from the webhook: the
channel's copy goes to the outbox and is published by a task of its own, so it never holds back
the webhook, its ledger entry or the next reply.

The subject copy is published through mesh.SubjectChannel onto a fake NATS client that
records what the broker would store (no NATS server)."""
import asyncio
import json
import time
from types import SimpleNamespace
from typing import Any

import pytest

from aidc_mcp import mesh, store
from aidc_mcp import transcript as ts
from aidc_mcp.service import callbacks as cbk
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import invoke as inv
from aidc_mcp.service import state as ss
from tests.meshcall import POD_ID
from tests.statefiles import dead_letters
from tests.test_transcript_delivery import (
    Recorder,
    _assistant,
    _mk_transcript,
    _nosleep,
    _user,
)

SUBJECT = mesh.delivery_subject("ns", POD_ID)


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


class HangingBroker(FakeBroker):
    """A broker that never answers a publish: a mesh that takes the copy and never acks it."""

    async def jetstream_publish(self, *, subject, payload, timeout=None, headers=None):
        self.attempts.append({"subject": subject.path, "body": json.loads(payload),
                              "msg_id": (headers or {}).get("Nats-Msg-Id", "")})
        await asyncio.Event().wait()


async def _settled():
    """Wait until every copy in flight has been published or given up on."""
    while cbk.copies_in_flight():
        await asyncio.gather(*cbk.copies_in_flight(), return_exceptions=True)


async def _stop_copies():
    """What the process ending does to the copies in flight: they are cancelled."""
    tasks = cbk.copies_in_flight()
    for task in tasks:
        task.cancel()
    await asyncio.gather(*tasks, return_exceptions=True)


@pytest.fixture
async def subject():
    """The mesh face's subject channel, on while the test runs."""
    channel = mesh.SubjectChannel(SUBJECT)
    cbk.add_channel(channel)
    yield channel
    cbk.remove_channel(channel)
    await _stop_copies()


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
    await _settled()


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
    assert cbk.channel_status("mesh")["failed_attempts"] >= 2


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
    assert "content" not in letter                     # the reply is held once, in body
    assert letter["delivery_id"] == rec.bodies[0]["delivery_id"]
    # the watermark moved on; the turn is not published again (MCP-18: not head of line)
    assert ts.load_watermark(state, "sess", "conv").last_delivered_uuid == "a1"
    attempts = len(broker.attempts)
    await _drain(base, state, rec)
    assert len(broker.attempts) == attempts
    assert cbk.channel_status("mesh")["dead_lettered"] >= 1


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
    await _settled()
    assert status == "resent"
    first, again = rec.bodies
    assert again["delivery_id"] != first["delivery_id"]
    assert broker.attempts[-1]["msg_id"] == again["delivery_id"]


# --- session_invoke_async's result: delivered as a reply is (owner ruling 2026-12-01) ----------------
# On the real clock: the backoff is shortened (real sleeps of 20 ms), never stubbed out, so a
# coupling between the webhook, its retry and a channel cannot hide.

class _Resp:
    def __init__(self, status: int) -> None:
        self.status_code = status
        self.is_success = 200 <= status < 300
        self.text = "" if self.is_success else f"HTTP {status}"


class AsyncWebhook:
    """The orchestrator's webhook for an async invoke's result: answers each POST with the
    next of `script` (a status, "raise" for a connection error, "hang" for no answer),
    then with its last."""

    def __init__(self, *script: Any) -> None:
        self.script = list(script) or [200]
        self.posted: list[dict[str, Any]] = []
        self.taken: list[dict[str, Any]] = []

    def client(self):
        hook = self

        class Client:
            def __init__(self, *a, **k): ...
            async def __aenter__(self): return self
            async def __aexit__(self, *a): return None

            async def post(self, url, json, headers):
                hook.posted.append(json)
                step = hook.script[min(len(hook.posted), len(hook.script)) - 1]
                if step == "hang":
                    await asyncio.Event().wait()
                if step == "raise":
                    raise ConnectionError("refused")
                if 200 <= step < 300:
                    hook.taken.append(json)
                return _Resp(step)
        return Client


def _async_invoke_harness(monkeypatch, hook: AsyncWebhook) -> None:
    """invoke_async with its docker exec answering "answer" at once, its webhook `hook`, and
    the backoff shortened to 20 ms a step on the real clock."""
    monkeypatch.setattr(cbk.httpx, "AsyncClient", hook.client())
    monkeypatch.setattr(inv.orc, "orchestrator_callback_url", lambda: "http://cb")
    monkeypatch.setattr(cbk.auth, "load_token", lambda: "t")
    monkeypatch.setattr(ts, "delay_for_attempt",
                        lambda attempt, cap=60.0: 0.0 if attempt <= 0 else 0.02)

    async def claim(name, tool, prompt):
        return type("Run", (), {"stopped": False, "run_id": "session_invoke_async-1"})(), None
    monkeypatch.setattr(inv, "claim_headless", claim)
    monkeypatch.setattr(inv.headless, "exec_argv", lambda c, r: ["true"])
    monkeypatch.setattr(inv.headless, "forget", lambda r: None)

    class Proc:
        returncode = 0
        async def communicate(self): return b"answer", b""

    async def spawn(*a, **k):
        return Proc()
    monkeypatch.setattr(inv.asyncio, "create_subprocess_exec", spawn)


async def _invoke_async_and_finish():
    """Call session_invoke_async and wait, on the real clock, for its background job (the run
    and the webhook's delivery) to end. The limit is for a hang: a busy disk alone took five
    seconds over it."""
    res = await inv.invoke_async(name="proj", prompt="q", conversation_id="conv-9")
    assert res["ok"] is True
    await asyncio.wait_for(asyncio.gather(*list(ss.background_tasks)), timeout=30)


async def _until(predicate):
    for _ in range(500):
        if predicate():
            return
        await asyncio.sleep(0.01)
    raise AssertionError("never happened")


async def test_an_async_invoke_result_carries_a_delivery_id_on_both_channels(
        monkeypatch, subject):
    """session_invoke_async's result: its own body ({content, ok}), with the delivery_id, on
    the webhook and the subject."""
    broker = FakeBroker(); subject.bind(broker)
    hook = AsyncWebhook(200)
    _async_invoke_harness(monkeypatch, hook)
    await _invoke_async_and_finish()
    await _settled()
    (body,) = hook.posted
    assert set(body) == {"content", "ok", "delivery_id"} and body["content"] == "answer"
    (attempt,) = broker.attempts
    assert attempt["body"] == body and attempt["msg_id"] == body["delivery_id"]


async def test_an_async_result_the_webhook_refuses_twice_is_retried_with_one_delivery_id(
        monkeypatch):
    hook = AsyncWebhook(503, "raise", 200)
    _async_invoke_harness(monkeypatch, hook)
    await _invoke_async_and_finish()
    assert len(hook.posted) == 3
    assert len({b["delivery_id"] for b in hook.posted}) == 1
    assert hook.taken == [hook.posted[0]]
    state = ss.WATCHER_STATE_DIR
    assert dead_letters(state) == []
    assert store.for_dir(state).rows(cbk.OUTBOX) == []
    logged = [json.loads(line) for line in (state.parent / "access.log").read_text().splitlines()]
    outcomes = [e["tool"] for e in logged
                if str(e.get("tool", "")).startswith("session_invoke_async_callback")]
    assert outcomes == ["session_invoke_async_callback_http_error",
                        "session_invoke_async_callback_failed",
                        "session_invoke_async_callback_ok"]


async def test_an_async_result_refused_for_good_is_dead_lettered_after_one_attempt(monkeypatch):
    hook = AsyncWebhook(404)
    _async_invoke_harness(monkeypatch, hook)
    await _invoke_async_and_finish()
    (body,) = hook.posted
    state = ss.WATCHER_STATE_DIR
    (row,) = store.for_dir(state).dead_letters(reason="undelivered:async")
    assert (row["kind"], row["session"], row["conversation_id"]) == ("reply", "proj", "conv-9")
    letter = row["document"]
    assert letter["body"] == body and letter["delivery_id"] == body["delivery_id"]
    assert "answer" not in json.dumps({k: v for k, v in letter.items() if k != "body"})
    assert store.for_dir(state).rows(cbk.OUTBOX) == []
    logged = [json.loads(line) for line in (state.parent / "access.log").read_text().splitlines()]
    assert any(e.get("tool") == "session_invoke_async_callback_dead_lettered" for e in logged)


async def test_an_async_result_past_its_budget_is_dead_lettered(monkeypatch):
    monkeypatch.setattr(cbk, "_DELIVERY_BUDGET_S", 0.3)
    # Its clock stands still, so only the waits between tries spend the budget: on a busy machine
    # the time before the first try spent all of it.
    monkeypatch.setattr(cbk, "time", SimpleNamespace(time=lambda: 1e9, monotonic=time.monotonic))
    hook = AsyncWebhook(503)
    _async_invoke_harness(monkeypatch, hook)
    store.for_dir(ss.WATCHER_STATE_DIR)       # opened first: its opening spends no budget
    await _invoke_async_and_finish()
    assert len(hook.posted) > 1 and hook.taken == []
    (letter,) = dead_letters(ss.WATCHER_STATE_DIR)
    assert letter["body"] == hook.posted[0]
    assert store.for_dir(ss.WATCHER_STATE_DIR).rows(cbk.OUTBOX) == []


async def test_a_restart_while_an_async_result_retries_delivers_it_once_with_its_id(
        monkeypatch, tmp_path):
    hook = AsyncWebhook("hang")
    _async_invoke_harness(monkeypatch, hook)
    res = await inv.invoke_async(name="proj", prompt="q", conversation_id="conv-9")
    assert res["ok"] is True
    await _until(lambda: hook.posted)
    delivery_id = hook.posted[0]["delivery_id"]
    state = ss.WATCHER_STATE_DIR
    assert [r.key for r in store.for_dir(state).rows(cbk.OUTBOX)] == [
        cbk.outbox_key("webhook", delivery_id)]
    # the process ends: its tasks are cancelled and its store closed
    await _stop_copies()
    await asyncio.gather(*list(ss.background_tasks), return_exceptions=True)
    store.close_all(within=[tmp_path])
    # it starts again, with the webhook answering
    hook.script = ["hang", 200]
    assert cbk.resume_copies(state) == 1
    await asyncio.wait_for(_settled(), timeout=5)
    assert [b["delivery_id"] for b in hook.taken] == [delivery_id]
    assert hook.taken[0] == hook.posted[0]
    assert store.for_dir(state).rows(cbk.OUTBOX) == []
    assert dead_letters(state) == []


async def test_an_async_results_subject_copy_goes_through_the_outbox_and_never_holds_the_webhook(
        monkeypatch, subject):
    broker = HangingBroker(); subject.bind(broker)
    hook = AsyncWebhook(200)
    _async_invoke_harness(monkeypatch, hook)
    # the run and its webhook delivery end on the real clock while the broker never answers
    await _invoke_async_and_finish()
    (body,) = hook.taken
    rows = store.for_dir(ss.WATCHER_STATE_DIR).rows(cbk.OUTBOX)
    assert [r.key for r in rows] == [cbk.outbox_key(subject.name, body["delivery_id"])]
    assert rows[0].document["body"] == body
    assert cbk.copies_in_flight()
    await _until(lambda: broker.attempts)
    assert broker.attempts[0]["msg_id"] == body["delivery_id"]


# --- the webhook never waits for a channel (real time: no sleep is stubbed) ----------------------------

THIRD = [*NEW, _user("u2", "next"), _assistant("a2", "THE NEXT ANSWER")]


async def _drain_live(base, state, rec):
    """A drain pass on the real clock: it must finish well within the test's patience."""
    await asyncio.wait_for(
        dlv._drain_transcript_once("sess", "conv", "http://cb", transcripts_base=base,
                                   state_dir=state, post_fn=rec), timeout=5)


@pytest.mark.parametrize("broker_kind", ["hangs", "fails"])
async def test_the_webhooks_ledger_entry_is_written_while_the_subject_copy_still_retries(
        tmp_path, subject, broker_kind):
    broker = HangingBroker() if broker_kind == "hangs" else FakeBroker(always_fail=True)
    base = tmp_path / "t"; state = tmp_path / "s"
    _mk_transcript(base, "sess", "sid1", HIST)
    await _drain_live(base, state, Recorder())
    subject.bind(broker)
    rec = WebhookRecorder()
    _mk_transcript(base, "sess", "sid1", NEW)
    await _drain_live(base, state, rec)
    fp = ts.content_fingerprint("THE ANSWER")
    ledger = ts.load_delivered(state, "sess", "conv")
    assert fp in ledger and f"mesh:{fp}" not in ledger
    assert len(rec.bodies) == 1
    # the copy is still being retried, and its outbox row says so
    assert cbk.copies_in_flight()
    assert store.for_dir(state).rows(cbk.OUTBOX)
    assert dead_letters(state, kind="reply") == []


async def test_a_second_reply_goes_out_by_webhook_while_the_first_ones_copy_hangs(
        tmp_path, subject):
    base = tmp_path / "t"; state = tmp_path / "s"
    _mk_transcript(base, "sess", "sid1", HIST)
    await _drain_live(base, state, Recorder())
    subject.bind(HangingBroker())
    rec = WebhookRecorder()
    _mk_transcript(base, "sess", "sid1", NEW)
    await _drain_live(base, state, rec)
    _mk_transcript(base, "sess", "sid1", THIRD)
    await _drain_live(base, state, rec)
    assert [b["content"].split("\n")[-1] for b in rec.bodies] == ["THE ANSWER",
                                                                  "THE NEXT ANSWER"]
    assert len(cbk.copies_in_flight()) == 2


async def test_a_restart_while_the_copy_retries_reposts_no_webhook_and_resumes_the_copy(
        tmp_path, subject):
    base = tmp_path / "t"; state = tmp_path / "s"
    _mk_transcript(base, "sess", "sid1", HIST)
    await _drain_live(base, state, Recorder())
    subject.bind(HangingBroker())
    rec = WebhookRecorder()
    _mk_transcript(base, "sess", "sid1", NEW)
    await _drain_live(base, state, rec)
    first_id = rec.bodies[0]["delivery_id"]
    # the process ends: its tasks are cancelled and its store closed
    await _stop_copies()
    store.close_all(within=[tmp_path])
    # it starts again: the mesh connects, the outbox is resumed, the watcher drains
    broker = FakeBroker()
    subject.bind(broker)
    assert cbk.resume_copies(state) == 1
    await _drain_live(base, state, rec)
    # the transcript read again from before the turn (a watermark lost): still no re-post
    mark = ts.load_watermark(state, "sess", "conv")
    mark.last_delivered_uuid = "a0"
    ts.save_watermark(state, mark)
    await _drain_live(base, state, rec)
    await _settled()
    assert len(rec.bodies) == 1                            # the webhook was not re-posted
    assert [a["msg_id"] for a in broker.attempts] == [first_id]
    fp = ts.content_fingerprint("THE ANSWER")
    assert f"mesh:{fp}" in ts.load_delivered(state, "sess", "conv")
    assert store.for_dir(state).rows(cbk.OUTBOX) == []


@pytest.mark.parametrize("broker_kind", ["hangs", "fails", "works"])
async def test_a_notice_reaches_the_webhook_at_once_and_its_copy_goes_out_apart(
        tmp_path, monkeypatch, subject, broker_kind):
    """A notice about a queued prompt (prompt_waiting here) is posted to the webhook on the
    real clock whatever its subject copy does; the copy waits in the outbox under the
    notice's delivery_id, and once published it is gone from the outbox, stored once with
    that same id."""
    from aidc_mcp.service import sending as snd
    broker = {"hangs": HangingBroker(), "fails": FakeBroker(always_fail=True),
              "works": FakeBroker()}[broker_kind]
    subject.bind(broker)
    monkeypatch.setattr(snd.orc, "orchestrator_callback_url", lambda: "http://cb")
    posted: list[dict[str, Any]] = []

    async def post_turn(base, cid, turn, *, attempt, session):
        posted.append(cbk.callback_body(turn, session))
        return True

    monkeypatch.setattr(cbk, "post_turn", post_turn)
    q = ts.QueuedPrompt(text="hello", enqueued_at=ts.now_iso(), paste_text="hello",
                        conversation_id="conv")
    await asyncio.wait_for(snd._notify_prompts("sess", [(q, "[Still waiting]")],
                                               "prompt_waiting"), timeout=5)
    assert len(posted) == 1 and posted[0]["error_code"] == "prompt_waiting"
    notice_id = posted[0]["delivery_id"]
    assert notice_id
    if broker_kind == "works":
        await _settled()
        assert [b["delivery_id"] for b in broker.stored] == [notice_id]
        assert store.for_dir(ss.WATCHER_STATE_DIR).rows(cbk.OUTBOX) == []
    else:
        # the webhook did not wait: the copy is still in flight, kept under the same id
        assert cbk.copies_in_flight()
        rows = store.for_dir(ss.WATCHER_STATE_DIR).rows(cbk.OUTBOX)
        assert [r.key for r in rows] == [cbk.outbox_key(subject.name, notice_id)]
        # the copy's own task tries it, under the notice's id, after the webhook returned
        for _ in range(100):
            if broker.attempts:
                break
            await asyncio.sleep(0.01)
        assert broker.attempts and broker.attempts[0]["msg_id"] == notice_id


# --- dead letters: one copy of the reply, a bound on their number, none with the mesh off -------------

async def test_with_the_mesh_off_no_mesh_dead_letter_is_made(tmp_path):
    assert cbk.channels() == ()
    rec = WebhookRecorder(always_fail=True)
    _base, state = await _one_reply(tmp_path, rec)
    (letter,) = dead_letters(state, kind="reply")
    assert "channel" not in letter
    assert store.for_dir(state).rows(cbk.OUTBOX) == []
    # a copy a mesh-on run left in the outbox waits for its channel: never dead-lettered
    cbk.send_copies({"content": "x", "delivery_id": "d-1"}, state_dir=state, session="sess",
                    conversation_id="conv", turn_uuid="a9",
                    only=(mesh.SubjectChannel(SUBJECT),), sleep_fn=_nosleep)
    await _stop_copies()
    assert cbk.resume_copies(state) == 0
    assert len(store.for_dir(state).rows(cbk.OUTBOX)) == 1
    assert len(dead_letters(state, kind="reply")) == 1


def test_dead_letters_of_one_reason_are_kept_to_a_bound_and_the_pruning_is_logged(
        tmp_path, monkeypatch):
    monkeypatch.setattr(cbk, "DEAD_LETTERS_KEPT", 3)
    state = tmp_path / "s"
    for i in range(5):
        cbk.write_channel_dead_letter(state, "mesh", {
            "session": "sess", "conversation_id": "conv", "turn_uuid": f"m{i}",
            "delivery_id": f"d{i}", "body": {"content": f"c{i}"}})
        cbk.write_dead_letter(state, "sess", "conv", ts.Turn(f"w{i}", f"w{i}"))
    letters = dead_letters(state, kind="reply")
    assert [d["turn_uuid"] for d in letters if "channel" in d] == ["m2", "m3", "m4"]
    assert [d["turn_uuid"] for d in letters if "channel" not in d] == ["w2", "w3", "w4"]
    logged = [json.loads(line) for line in (tmp_path / "access.log").read_text().splitlines()]
    pruned = [e for e in logged if e["kind"] == "dead_letters_pruned"]
    assert {e["reason"] for e in pruned} == {"undelivered", "undelivered:mesh"}
