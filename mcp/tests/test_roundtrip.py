"""Deterministic aidc round-trip harness — proves the FULL send->reply->deliver
path WITHOUT invoking a real agent (no AI, no Claude, no network to a real service).

The pieces that are REAL here:
  - session_send's tool body (prompt injection flow, watcher auto-registration).
  - _start_watcher + _baseline_watermark (the forward-only anchor).
  - _drain_transcript_once / _drain_once_body (the watcher's actual delivery pass).
  - _post_turn (the outbound-to-orchestrator HTTP boundary, exact payload + URL).

The pieces that are STUBBED (the non-deterministic edges):
  - the tmux/Docker boundary (_is_claude_running / _check_free / _session_instance /
    _load_and_paste / _tmux_exec / _capture_screen) — no container.
  - the background poll TIMER (_run_transcript_watcher) — replaced with an
    alive-forever no-op so the drain is driven explicitly, deterministically.
  - the outbound httpx client — a FakeOrchestrator sink records every callback POST.
  - "Claude" — the agent is a fixture that appends a KNOWN reply line to the
    transcript file on disk. Deterministic, no AI.

This is the exact bug that burned prod for days: an orchestrator session hands a prompt
to aidc and either the reply never comes back, or old backlog replays. Both are
pinned below.
"""
import asyncio
import json
from unittest.mock import AsyncMock, MagicMock

import httpx
import pytest

from aidc_mcp import auth, server
from aidc_mcp import transcript as ts
from aidc_mcp.service import callbacks as cbk
from aidc_mcp.service import config as orc
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import sending as snd
from aidc_mcp.service import state as ss
from aidc_mcp.service import tmux as tmx
from aidc_mcp.service import turns as tn
from tests import hooks, toolcall
from tests.statefiles import dead_letters

# --- transcript fixture builders (a deterministic stand-in for Claude) --------

def _user(uuid, text):
    return {"type": "user", "uuid": uuid,
            "message": {"role": "user", "content": [{"type": "text", "text": text}]}}


def _sent(text, conversation_id="conv-1"):
    """`text` as session_send pastes it (and so as the transcript echoes it)."""
    return ts.frame_prompt(text, conversation_id=conversation_id)


def _assistant(uuid, text, stop="end_turn"):
    return {"type": "assistant", "uuid": uuid,
            "message": {"role": "assistant", "content": [{"type": "text", "text": text}],
                        "stop_reason": stop}}


def _ts(obj, timestamp):
    obj["timestamp"] = timestamp
    return obj


def _agent_writes(base, session, sid, objs):
    """The 'agent' (deterministic, no AI) writes/appends the session transcript."""
    d = base / session
    d.mkdir(parents=True, exist_ok=True)
    p = d / f"{sid}.jsonl"
    p.write_text("\n".join(json.dumps(o) for o in objs) + "\n", encoding="utf-8")
    # what the session's Claude reports as it writes: a finished reply fires Stop
    if objs and objs[-1].get("type") == "assistant":
        hooks.stopped(base, session)
    return p


async def _nosleep(_seconds):
    return None


class FakeOrchestrator:
    """Stands in for the orchestrator's callback endpoint: records every outbound POST so a
    test can assert the EXACT payload and URL that would reach the orchestrator."""

    def __init__(self, *, succeed=True):
        self.posts = []
        self.succeed = succeed

    def client_factory(self):
        outer = self

        def _make(*_a, **_k):
            client = AsyncMock()
            client.__aenter__ = AsyncMock(return_value=client)
            client.__aexit__ = AsyncMock(return_value=False)

            async def _post(url, json=None, headers=None):
                outer.posts.append({"url": url, "json": json, "headers": headers})
                return MagicMock(is_success=outer.succeed,
                                 status_code=200 if outer.succeed else 502, text="")

            client.post = AsyncMock(side_effect=_post)
            return client

        return _make


# --- send-side wiring (tmux/Docker + background timer stubbed) -----------------

@pytest.fixture
def harness(tmp_path, monkeypatch):
    """A round-trip rig: session_send injects with no container; the watcher's
    baseline/state are redirected to tmp dirs; the background poll timer is a
    no-op; the outbound HTTP boundary is a FakeOrchestrator sink. The drain is driven
    explicitly by the test for determinism."""
    base = tmp_path / "transcripts"
    state = tmp_path / "watcher-state"

    class Rig:
        pass

    rig = Rig()
    rig.session_state = tn.SESSION_EXISTS
    rig.instance = "id-1"
    orchestrator = FakeOrchestrator()
    paste_calls: list[str] = []

    async def is_running(container):
        return True

    async def check_free(container, name):
        return ""

    async def load_paste(container, text, window):
        paste_calls.append(text)
        return True

    async def tmux_exec(container, args):
        return 0

    async def capture(container, window):
        return ""

    async def fake_watcher(*a, **k):
        # Stand in for the background poll loop: stay alive (the conftest cancels
        # it) but never actually poll — the test drives the drain explicitly.
        await asyncio.Event().wait()

    # Redirect the REAL baseline onto the tmp dirs (session_send/_start_watcher
    # call it by module-global name, so this rebinding takes effect).
    real_baseline = dlv._baseline_watermark

    async def baseline_tmp(name, conversation_id):
        await real_baseline(name, conversation_id, transcripts_base=base, state_dir=state)

    monkeypatch.setattr(tmx, "is_claude_running", is_running)
    monkeypatch.setattr(snd, "_check_free", check_free)

    async def session_instance(name):
        return rig.session_state, rig.instance

    monkeypatch.setattr(tn, "session_instance", session_instance)
    monkeypatch.setattr(tmx, "load_and_paste", load_paste)
    monkeypatch.setattr(tmx, "tmux_exec", tmux_exec)
    monkeypatch.setattr(tmx, "capture_screen", capture)
    monkeypatch.setattr(dlv, "_run_transcript_watcher", fake_watcher)
    monkeypatch.setattr(dlv, "_baseline_watermark", baseline_tmp)
    monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "http://orchestrator.local")
    # The session_resend TOOL passes no base dirs — it resolves the module globals
    # at call time — so point those at the tmp dirs as well. (conftest already
    # redirects _WATCHER_STATE_DIR to this same tmp_path/"watcher-state".)
    monkeypatch.setattr(ss, "TRANSCRIPTS_BASE", base)
    monkeypatch.setattr(auth, "load_token", lambda: "tok")
    monkeypatch.setattr(httpx, "AsyncClient", orchestrator.client_factory())
    monkeypatch.setattr(asyncio, "sleep", _nosleep)

    send = toolcall.tool("session_send")
    resend_tool = toolcall.tool("session_resend")

    async def drain():
        """One REAL delivery pass (what the background watcher would run), pointed
        at the tmp dirs, using the REAL _post_turn -> FakeOrchestrator HTTP boundary."""
        await dlv._drain_transcript_once(
            "proj", "conv-1", "http://orchestrator.local",
            transcripts_base=base, state_dir=state, sleep_fn=_nosleep,
        )

    async def resend(turn_uuid=None, force=False):
        """The REAL resend path, pointed at the tmp dirs + FakeOrchestrator boundary."""
        return await dlv.resend_reply(
            "proj", "conv-1", "http://orchestrator.local", turn_uuid=turn_uuid, force=force,
            transcripts_base=base, state_dir=state, sleep_fn=_nosleep,
        )

    rig.face = server.Face()
    rig.base = base
    hooks.started(base, "proj")              # the session's Claude is up and idle
    rig.state = state
    rig.orchestrator = orchestrator
    rig.paste_calls = paste_calls
    rig.send = send
    rig.drain = drain
    rig.resend = resend
    rig.resend_tool = resend_tool
    return rig


# --- Deliverable 1: the full round-trip proves the reply comes back exactly once


async def test_fresh_session_reply_delivered_exactly_once(harness):
    """FULL round-trip on a FRESH aidc session (no transcript yet at connect):
    session_send injects the prompt and opens the webhook; the agent appends a
    KNOWN reply; the real watcher drain delivers it back to the orchestrator EXACTLY ONCE.

    This is the 'reply never comes back' bug: on a fresh session the baseline
    anchors with an empty session_id, and the first drain used to treat the very
    first transcript as a rotation and forward-baseline PAST the reply — silently
    swallowing it. Regression-locked here end-to-end."""
    h = harness
    # Fresh session: the transcript dir exists but is empty when we connect.
    (h.base / "proj").mkdir(parents=True, exist_ok=True)

    res = await h.send(name="proj", prompt="what does foo() do?", conversation_id="conv-1")
    assert res["ok"] is True
    assert res["data"]["status"] == "sent"
    assert "proj" in ss.session_watchers          # webhook opened
    assert h.paste_calls == [_sent("what does foo() do?")]    # prompt actually injected
    # Baseline anchored forward with nothing to skip (fresh session).
    mark = ts.load_watermark(h.state, "proj", "conv-1")
    assert mark.last_delivered_uuid == ""

    # The agent (deterministic, no AI) produces its reply: the injected prompt +
    # a KNOWN assistant answer land in a brand-new transcript file.
    _agent_writes(h.base, "proj", "sid-A", [
        _user("u1", h.paste_calls[-1]),
        _assistant("a1", "foo() returns the answer."),
    ])

    await h.drain()

    # The reply came BACK — exactly one callback POST, with the exact payload/URL
    # The orchestrator would receive.
    assert len(h.orchestrator.posts) == 1
    post = h.orchestrator.posts[0]
    assert post["url"] == "http://orchestrator.local/api/v1/internal/callback/conv-1"
    # prompt_origin: the prompt matched the one session_send injected above, and the
    # reply names it (prompts) with the time it was pasted.
    body = dict(post["json"])
    pasted_at = body.pop("pasted_at")
    assert ts.wall_time({"timestamp": pasted_at}) is not None
    # delivery_id (TRS-24): named by the reply itself, so the same reply read again after a
    # restart carries the same id
    assert body.pop("delivery_id") == cbk.delivery_id_for(
        "reply", "proj", "conv-1", ts.content_fingerprint("foo() returns the answer."))
    # turn_uuid (MCP-50): the turn's id, the one session_transcript gives it
    assert body.pop("turn_uuid") == "a1"
    assert body == {"content": "foo() returns the answer.", "ok": True,
                    "source": "agent_watch", "session": "proj",
                    "prompt_origin": "orchestrator", "interrupted": False,
                    "prompts": [{"prompt_id": res["data"]["prompt_id"], "sent_by": "",
                                 "conversation_id": "conv-1"}]}
    assert post["headers"]["Authorization"] == "Bearer tok"

    # Exactly-once: re-draining (the watcher polls repeatedly) does NOT re-deliver.
    await h.drain()
    await h.drain()
    assert len(h.orchestrator.posts) == 1


async def test_forward_only_backlog_not_replayed_only_new_reply(harness):
    """Forward-only-on-connect: pre-existing backlog written BEFORE the baseline is
    NEVER delivered on (re)connect; only a NEW reply that completes AFTER the
    watermark is. This is the 'old backlog replays' half of the prod disaster."""
    h = harness
    # The session already ran before the orchestrator connected: two OLD turns on disk.
    _agent_writes(h.base, "proj", "sid-A", [
        _user("u1", "old q1"), _assistant("old1", "OLD ANSWER 1"),
        _user("u2", "old q2"), _assistant("old2", "OLD ANSWER 2"),
    ])

    # The orchestrator connects and sends. The baseline must anchor PAST the backlog.
    res = await h.send(name="proj", prompt="new question", conversation_id="conv-1")
    assert res["ok"] is True
    mark = ts.load_watermark(h.state, "proj", "conv-1")
    assert mark.session_id == "sid-A"
    assert mark.last_delivered_uuid == "old2"          # anchored at current end

    # A drain right now must deliver NOTHING — the backlog is not caught up.
    await h.drain()
    assert h.orchestrator.posts == []

    # The agent answers the new prompt (appended after the backlog).
    _agent_writes(h.base, "proj", "sid-A", [
        _user("u1", "old q1"), _assistant("old1", "OLD ANSWER 1"),
        _user("u2", "old q2"), _assistant("old2", "OLD ANSWER 2"),
        _user("u3", _sent("new question")), _assistant("a3", "THE NEW ANSWER"),
    ])
    await h.drain()

    # Only the NEW reply is delivered; the OLD backlog is never posted.
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["THE NEW ANSWER"]


async def test_multi_turn_back_and_forth_each_reply_once(harness):
    """A back-and-forth conversation: each subsequent send's reply is delivered
    exactly once, in order, and no earlier turn is ever re-sent."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)

    # Turn 1.
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", _sent("q1")), _assistant("a1", "A1")])
    await h.drain()

    # Turn 2 (watcher already open — no re-baseline, continues forward).
    await h.send(name="proj", prompt="q2", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [
        _user("u1", _sent("q1")), _assistant("a1", "A1"),
        _user("u2", _sent("q2")), _assistant("a2", "A2"),
    ])
    await h.drain()

    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["A1", "A2"]


async def test_a_batch_reply_names_every_prompt_and_goes_to_the_watching_conversation(harness):
    """Prompts queued while the session was busy go in as one paste, so one turn
    answers them all. The reply goes where the session's webhook points (one per
    session, conv-1 here), with every prompt of the batch in `prompts` (its id, who
    it was sent for, which conversation sent it) and the time the batch was pasted.
    A person's prompt in the batch makes it the person's reply. The next reply names
    only its own prompt."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    transcript = [_user("u1", _sent("q1")), _assistant("a1", "A1")]
    _agent_writes(h.base, "proj", "sid-A", transcript)
    await h.drain()

    # Three prompts waited out a turn: the orchestrator's, one it sent for a person,
    # and one from a conversation that does not hold the webhook.
    now = ts.now_iso()
    ss.queue_loaded.add("proj")
    ss.pending_sends["proj"] = [
        ts.QueuedPrompt("[agent] two", now, conversation_id="conv-1",
                        session_instance="id-1", prompt_id="p-two"),
        ts.QueuedPrompt("[from pace] three", now, conversation_id="conv-1",
                        session_instance="id-1", sent_by="pace", prompt_id="p-three"),
        ts.QueuedPrompt("[agent] four", now, conversation_id="conv-2",
                        session_instance="id-1", prompt_id="p-four")]
    await snd._drain_pending_sends("aidc-proj-dev", "proj")
    joined = "[agent] two [next message] [from pace] three [next message] [agent] four"
    assert h.paste_calls[-1] == joined

    transcript += [_user("u2", joined), _assistant("a2", "BATCH ANSWER")]
    _agent_writes(h.base, "proj", "sid-A", transcript)
    await h.drain()
    post = h.orchestrator.posts[-1]
    assert post["url"] == "http://orchestrator.local/api/v1/internal/callback/conv-1"
    body = post["json"]
    assert body["content"] == "BATCH ANSWER"
    assert (body["prompt_origin"], body["sent_by"]) == ("person", "pace")
    assert body["prompts"] == [
        {"prompt_id": "p-two", "sent_by": "", "conversation_id": "conv-1"},
        {"prompt_id": "p-three", "sent_by": "pace", "conversation_id": "conv-1"},
        {"prompt_id": "p-four", "sent_by": "", "conversation_id": "conv-2"}]
    assert body["pasted_at"] == ts.pasted_at_of(h.state, "proj", "p-four")
    assert ts.wall_time({"timestamp": body["pasted_at"]}) is not None

    res = await h.send(name="proj", prompt="q5", conversation_id="conv-1")
    transcript += [_user("u3", _sent("q5")), _assistant("a3", "A5")]
    _agent_writes(h.base, "proj", "sid-A", transcript)
    await h.drain()
    last = h.orchestrator.posts[-1]["json"]
    assert last["content"] == "A5" and last["prompt_origin"] == "orchestrator"
    assert last["prompts"] == [{"prompt_id": res["data"]["prompt_id"], "sent_by": "",
                                "conversation_id": "conv-1"}]
    assert "sent_by" not in last
    assert len(h.orchestrator.posts) == 3


async def test_failed_callback_retries_then_dead_letters_never_silent(harness):
    """If the orchestrator is unreachable, the reply is NOT silently lost: it is retried and
    then dead-lettered (recorded on disk), and the watermark still advances so the
    line does not wedge. (Retry sleeps are a no-op here, so the bounded backoff
    runs instantly to budget exhaustion.)"""
    h = harness
    h.orchestrator.succeed = False                          # the orchestrator returns non-2xx forever
    (h.base / "proj").mkdir(parents=True, exist_ok=True)

    await h.send(name="proj", prompt="q", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", _sent("q")), _assistant("a1", "UNDELIVERABLE")])
    await h.drain()

    dead = dead_letters(h.state)
    assert len(dead) == 1
    assert dead[0]["content"] == "UNDELIVERABLE"
    assert ts.load_watermark(h.state, "proj", "conv-1").last_delivered_uuid == "a1"


async def test_webhook_survives_a_restart_and_a_reply_made_while_down_arrives_once(harness):
    """An aidc-mcp restart must not cost a reply. The webhook is saved when it opens and
    reopened at startup from its saved watermark, not re-anchored to the end of the
    transcript, so a reply written while the MCP was down is delivered exactly once.
    (Joint test with the orchestrator, 2026-09-17: a queued prompt pasted after a restart was
    answered, and the answer never came back.)"""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="reply SEVEN", conversation_id="conv-1")
    [saved], _ = ts.load_watches(h.state)
    assert saved["session_instance"] == "id-1"

    # The MCP goes down: every in-memory watcher is gone, the saved files are not.
    for task in ss.session_watchers.values():
        task.cancel()
    ss.session_watchers.clear()
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", _sent("reply SEVEN")),
                                            _assistant("a1", "SEVEN")])

    await h.face.resume()
    assert "proj" in ss.session_watchers
    assert "proj" in next(t for t in h.face.listing() if t.name == "session_send").description
    await h.drain()
    await h.drain()

    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["SEVEN"]
    assert h.orchestrator.posts[0]["url"].endswith("/callback/conv-1")


async def test_unwatch_forgets_the_saved_webhook(harness):
    h = harness
    await h.send(name="proj", prompt="q", conversation_id="conv-1")
    await toolcall.tool("session_unwatch")(name="proj")
    assert not ts.has_watch(h.state, "proj")
    ss.session_watchers.clear()
    await dlv.resume_watches(lambda: None)
    assert "proj" not in ss.session_watchers


async def test_resume_skips_webhooks_of_removed_or_out_of_scope_sessions(harness, monkeypatch):
    h = harness
    ts.save_watch(h.state, "proj", "conv-1", "http://orchestrator.local")
    ts.save_watch(h.state, "other", "conv-2", "http://orchestrator.local")
    monkeypatch.setenv("AIDC_MCP_ALLOWED_SESSIONS", "proj")
    h.session_state = tn.SESSION_GONE

    await dlv.resume_watches(lambda: None)

    assert not ss.session_watchers
    assert not ts.has_watch(h.state, "proj")   # its session is gone
    assert ts.has_watch(h.state, "other")      # another server's to resume


async def test_resume_drops_a_webhook_whose_session_was_recreated(harness):
    """A session killed and created again under the same name was never asked to report
    to the old conversation."""
    h = harness
    ts.save_watch(h.state, "proj", "conv-1", "http://orchestrator.local", session_instance="id-1")
    h.instance = "id-2"
    await dlv.resume_watches(lambda: None)
    assert "proj" not in ss.session_watchers
    assert not ts.has_watch(h.state, "proj")


async def test_resume_keeps_a_webhook_when_the_id_cannot_be_read(harness):
    h = harness
    ts.save_watch(h.state, "proj", "conv-1", "http://orchestrator.local", session_instance="id-1")
    h.instance = ""
    await dlv.resume_watches(lambda: None)
    assert "proj" in ss.session_watchers


# --- speaker (design 10 D4), sent only with orchestrator.send_speaker on -------------

async def _deliver_turn(h, objs):
    _agent_writes(h.base, "proj", "sid-A", objs)
    await h.drain()
    return h.orchestrator.posts[-1]["json"]


async def test_speaker_says_who_asked_when_enabled(harness, monkeypatch):
    h = harness
    monkeypatch.setattr(orc, "orchestrator_send_speaker", lambda: True)
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="from the orchestrator", conversation_id="conv-1")
    objs = [_user("u1", _sent("from the orchestrator")), _assistant("a1", "ONE")]
    assert (await _deliver_turn(h, objs))["speaker"] == "agent"

    objs += [_user("u2", "typed by a person"), _assistant("a2", "TWO")]
    body = await _deliver_turn(h, objs)
    assert (body["speaker"], body["prompt_origin"]) == ("human", "terminal")

    # Mixed: one prompt from each. The typed one is in the content; the turn is the
    # agent's.
    await h.send(name="proj", prompt="orchestrator again", conversation_id="conv-1")
    objs += [_user("u3", _sent("orchestrator again")), _user("u4", "and a person"),
             _assistant("a3", "THREE")]
    body = await _deliver_turn(h, objs)
    assert (body["speaker"], body["prompt_origin"]) == ("agent", "terminal")
    assert len(h.orchestrator.posts) == 3


async def test_speaker_on_an_interrupted_typed_turn(harness, monkeypatch):
    h = harness
    monkeypatch.setattr(orc, "orchestrator_send_speaker", lambda: True)
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="warm up", conversation_id="conv-1")
    objs = [_user("u1", "warm up"), _assistant("a1", "OK")]
    await _deliver_turn(h, objs)
    interrupt = {"type": "user", "uuid": "i1",
                 "message": {"role": "user", "content": [
                     {"type": "text", "text": "[Request interrupted by user]"}]}}
    objs += [_user("u2", "typed, then stopped"),
             _assistant("a2", "Starting", stop="tool_use"), interrupt]
    body = await _deliver_turn(h, objs)
    assert (body["speaker"], body["interrupted"]) == ("human", True)


async def test_speaker_is_not_sent_when_disabled(harness, monkeypatch):
    h = harness
    monkeypatch.setattr(orc, "orchestrator_send_speaker", lambda: False)
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q", conversation_id="conv-1")
    await _deliver_turn(h, [_user("u1", "q"), _assistant("a1", "A"),
                            _user("u2", "typed"), _assistant("a2", "B")])
    assert all("speaker" not in p["json"] for p in h.orchestrator.posts)


# --- prompt_waiting (design 10 D5, MCP-36) ---------------------------------------

LONG_AGO = "2026-09-17T04:00:00Z"


async def test_a_long_wait_is_reported_once_as_a_status_not_an_error(harness):
    h = harness
    ss.pending_sends["proj"] = [
        ts.QueuedPrompt("first", LONG_AGO, waiting_reason="input_has_text",
                        conversation_id="conv-1", session_instance="id-1",
                        prompt_id="p-first"),
        ts.QueuedPrompt("second", LONG_AGO, waiting_reason="queued_behind",
                        conversation_id="conv-1", session_instance="id-1"),
        ts.QueuedPrompt("just now", ts.now_iso(), waiting_reason="queued_behind",
                        conversation_id="conv-1", session_instance="id-1"),
        ts.QueuedPrompt("no webhook", LONG_AGO, waiting_reason="queued_behind",
                        session_instance="id-1")]

    snd._notify_long_waits("proj")
    await _settle_background()
    snd._notify_long_waits("proj")
    await _settle_background()

    bodies = [p["json"] for p in h.orchestrator.posts]
    assert [b["content"].split("\n\n")[-1] for b in bodies] == ["first", "second"]
    first = bodies[0]
    # one delivery_id per notice, a different one for each prompt
    assert len({b["delivery_id"] for b in bodies}) == 2
    assert {k: v for k, v in first.items() if k not in ("content", "delivery_id")} == {
        "ok": True, "source": "agent_watch", "session": "proj",
        "prompt_origin": "orchestrator", "interrupted": False,
        "error_code": "prompt_waiting",
        "prompts": [{"prompt_id": "p-first", "sent_by": "", "conversation_id": "conv-1"}]}
    assert first["content"].startswith(
        "[Still waiting: this prompt has been queued for the session 'proj' for ")
    assert ("because someone has unsent text in Claude's input box" in first["content"])
    assert "(held because someone has unsent text" in bodies[1]["content"]
    saved = ts.load_send_queues(h.state)[0]["proj"]
    assert [q.waiting_notified for q in saved] == [True, True, False, True]


async def test_a_restart_does_not_repeat_the_waiting_notice(harness):
    h = harness
    ts.save_send_queue(h.state, "proj", [
        ts.QueuedPrompt("first", LONG_AGO, waiting_reason="claude_busy",
                        conversation_id="conv-1", session_instance="id-1",
                        waiting_notified=True)])
    ss.pending_sends["proj"] = ts.load_send_queues(h.state)[0]["proj"]
    snd._notify_long_waits("proj")
    await _settle_background()
    assert h.orchestrator.posts == []


async def _settle_background():
    await asyncio.gather(*list(ss.background_tasks))


async def test_a_prompt_whose_session_is_removed_is_reported_not_delivered(harness):
    """A queued prompt that can never be pasted is reported back to the conversation
    that sent it, with its text, and recorded in the send dead-letter directory."""
    h = harness
    ss.pending_sends["proj"] = [
        ts.QueuedPrompt("reply EIGHT", "2026-09-17T04:00:00Z", conversation_id="conv-1",
                        session_instance="id-1", prompt_id="p-eight"),
        ts.QueuedPrompt("no webhook", "2026-09-17T04:00:01Z", session_instance="id-1")]
    h.session_state = tn.SESSION_GONE

    await snd._drop_prompts_of_removed_session("aidc-proj-dev", "proj")
    await _settle_background()

    assert "proj" not in ss.pending_sends
    assert [{k: v for k, v in p["json"].items() if k != "delivery_id"}
            for p in h.orchestrator.posts] == [{
        "content": ("[Not delivered: the session 'proj' was removed before this prompt "
                    "could be pasted. It was never seen by the agent.]\n\nreply EIGHT"),
        "ok": False, "source": "agent_watch", "session": "proj",
        "prompt_origin": "orchestrator", "interrupted": False,
        "error_code": "prompt_dropped",
        "prompts": [{"prompt_id": "p-eight", "sent_by": "", "conversation_id": "conv-1"}]}]
    assert h.orchestrator.posts[0]["json"]["delivery_id"]
    assert h.orchestrator.posts[0]["url"].endswith("/callback/conv-1")
    assert len(dead_letters(h.state, kind="send", session="proj")) == 2


async def test_a_recreated_session_is_not_handed_the_old_sessions_prompts(harness):
    h = harness
    ss.pending_sends["proj"] = [
        ts.QueuedPrompt("for the old one", "2026-09-17T04:00:00Z", conversation_id="conv-1",
                        session_instance="id-1"),
        ts.QueuedPrompt("for the new one", "2026-09-17T04:00:05Z", conversation_id="conv-1",
                        session_instance="id-2")]
    h.instance = "id-2"   # killed and created again under the same name

    await snd._drop_prompts_of_removed_session("aidc-proj-dev", "proj")
    await _settle_background()

    assert [q.text for q in ss.pending_sends["proj"]] == ["for the new one"]
    assert [p["json"]["error_code"] for p in h.orchestrator.posts] == ["prompt_dropped"]
    assert "for the old one" in h.orchestrator.posts[0]["json"]["content"]


async def test_docker_not_answering_drops_nothing(harness, monkeypatch):
    h = harness
    ss.pending_sends["proj"] = [ts.QueuedPrompt("keep", "2026-09-17T04:00:00Z",
                                                    session_instance="id-1")]
    h.session_state = tn.SESSION_UNKNOWN
    h.instance = ""
    await snd._drop_prompts_of_removed_session("aidc-proj-dev", "proj")
    assert [q.text for q in ss.pending_sends["proj"]] == ["keep"]
    assert not h.orchestrator.posts


# --- Deliverable 2: resend a lost/missed reply, WITHOUT a backlog replay -------
#
# The governing rule: a resend must NEVER put a second copy of a reply into the
# conversation. The delivery ledger (confirmed 2xx acks) decides — a turn in it
# demonstrably reached the orchestrator, so re-POSTing it can only duplicate. A turn
# absent from it was genuinely lost, which is what this tool is for.


async def test_resend_of_an_already_delivered_reply_posts_nothing(harness):
    """The regression this rule exists for (prod 2026-08-22 conv 01a01cf6): a
    no-uuid resend re-POSTed a reply the orchestrator had already acked, putting a verbatim
    duplicate of the previous answer into the conversation. The content must come
    back to the CALLER instead, with no callback at all."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [
        _user("u1", _sent("q1")), _assistant("a1", "ANSWER ONE"),
        _user("u2", "q2"), _assistant("a2", "ANSWER TWO"),
    ])
    await h.drain()
    # q1 was sent by the orchestrator; q2 was NOT (the "agent" fixture wrote it as
    # if a person typed it at the pane), so its reply is delivered with q2 prepended.
    assert [p["json"]["content"] for p in h.orchestrator.posts] == [
        "ANSWER ONE", ts.render_delivery("ANSWER TWO", ["q2"]),
    ]
    mark_before = ts.load_watermark(h.state, "proj", "conv-1").last_delivered_uuid

    status, turn = await h.resend()

    assert status == "already_delivered"
    assert turn.terminal_uuid == "a2"
    assert turn.text == "ANSWER TWO"          # content still available to the caller
    assert len(h.orchestrator.posts) == 2          # <-- nothing new was posted
    # And the watermark is untouched, so the watcher is undisturbed either way.
    assert ts.load_watermark(h.state, "proj", "conv-1").last_delivered_uuid == mark_before
    await h.drain()
    assert len(h.orchestrator.posts) == 2


async def test_resend_tool_returns_the_text_inline_instead_of_duplicating(harness):
    """The tool surface of the same rule: the model gets the reply to read, the
    conversation does not get a second copy of it."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", _sent("q1")), _assistant("a1", "ANSWER")])
    await h.drain()

    res = await h.resend_tool(name="proj", conversation_id="conv-1")

    assert res["ok"] is True
    assert res["data"]["status"] == "already_delivered"
    assert res["data"]["already_delivered"] is True
    assert res["data"]["content"] == "ANSWER"          # readable inline
    assert len(h.orchestrator.posts) == 1                   # not re-delivered
    assert "NOT re-sent" in res["data"]["note"]
    # Steer the caller at the real cause of a "missing" reply — an un-run send.
    assert "never requested" in res["data"]["note"]


async def test_resend_delivers_a_reply_that_never_reached_orchestrator(harness):
    """The legitimate recovery case must still work: a completed turn the watcher
    has NOT delivered is absent from the ledger, so the resend posts it."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    await h.drain()                                  # baseline, nothing delivered
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", "q1"), _assistant("a1", "THE REPLY")])

    status, turn = await h.resend()

    assert status == "resent"
    assert turn.terminal_uuid == "a1"
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["THE REPLY"]


async def test_resend_reaches_a_reply_in_the_transcript_before_a_restart(harness):
    """Joint test scenario 10 (2026-09-17): Claude restarted into a new transcript and
    the reply in the old one was never delivered. session_resend is the tool for
    fetching exactly that, so it must look past the file the watcher is on."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    await h.drain()                                  # baseline on the first file
    _agent_writes(h.base, "proj", "sid-A", [
        _ts(_user("u1", "q1"), "2026-09-17T05:56:51.380Z"),
        _ts(_assistant("a1", "TEN"), "2026-09-17T05:56:52.306Z")])
    # Claude restarts: a newer file, and the watcher moves onto it with nothing in it.
    _agent_writes(h.base, "proj", "sid-B", [
        _ts(_user("u2", "q2"), "2026-09-17T06:04:00.000Z")])
    mark = ts.load_watermark(h.state, "proj", "conv-1")
    mark.session_id = "sid-B"
    ts.save_watermark(h.state, mark)

    status, turn = await h.resend()

    assert (status, turn.terminal_uuid) == ("resent", "a1")
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["TEN"]


async def test_resend_of_a_named_turn_reaches_an_earlier_transcript(harness):
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    await h.drain()
    _agent_writes(h.base, "proj", "sid-A", [
        _ts(_user("u1", "q1"), "2026-09-17T05:56:51.380Z"),
        _ts(_assistant("a1", "OLD"), "2026-09-17T05:56:52.306Z")])
    _agent_writes(h.base, "proj", "sid-B", [
        _ts(_user("u2", "q2"), "2026-09-17T06:04:00.000Z"),
        _ts(_assistant("b1", "NEW"), "2026-09-17T06:04:01.000Z")])

    status, turn = await h.resend(turn_uuid="a1")

    assert (status, turn.text) == ("resent", "OLD")


async def test_resend_of_an_interrupt_keeps_its_note_and_flag(harness):
    """An interrupt with nothing written has no reply text; resending it bare would
    post an empty message. It goes out with the interrupt note and the flag."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    await h.drain()
    interrupt = {"type": "user", "uuid": "i1", "interruptedMessageId": "m",
                 "message": {"role": "user", "content": [
                     {"type": "text", "text": "[Request interrupted by user]"}]}}
    _agent_writes(h.base, "proj", "sid-A", [
        _user("u1", "q1"), _assistant("a1", "", stop="tool_use"), interrupt])

    status, turn = await h.resend()

    assert status == "resent" and turn.terminal_uuid == "i1"
    [post] = h.orchestrator.posts
    assert post["json"]["content"] == ts.render_delivery("", [], interrupted=True)
    assert post["json"]["interrupted"] is True


async def test_resend_of_a_dead_lettered_reply_still_delivers(harness):
    """A turn whose delivery was ABANDONED is recorded in the watermark but NOT in
    the ledger — precisely so it stays recoverable. Gating on the watermark instead
    of the ledger would strand exactly the replies this tool exists to rescue."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    h.orchestrator.succeed = False                        # every POST fails -> dead-letter
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", "q1"), _assistant("a1", "LOST REPLY")])
    await h.drain()
    assert ts.load_watermark(h.state, "proj", "conv-1").last_delivered_uuid == "a1"
    h.orchestrator.succeed = True
    h.orchestrator.posts.clear()

    status, turn = await h.resend()

    assert status == "resent"                        # not suppressed
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["LOST REPLY"]


async def test_resend_then_watcher_does_not_double_deliver(harness):
    """A resent turn is recorded in the delivery ledger, so if the watcher later
    drains that same turn it dedups instead of delivering a second copy. The
    exactly-once invariant holds across BOTH paths."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    await h.drain()
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", "q1"), _assistant("a1", "THE REPLY")])

    status, turn = await h.resend()
    assert status == "resent" and turn.terminal_uuid == "a1"
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["THE REPLY"]

    await h.drain()
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["THE REPLY"]  # still one


async def test_force_reposts_an_already_delivered_reply(harness):
    """The escape hatch for the one case the ledger cannot see: the orchestrator acked the
    callback but lost the message downstream. Explicit, never the default."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", _sent("q1")), _assistant("a1", "ANSWER")])
    await h.drain()
    assert len(h.orchestrator.posts) == 1

    res = await h.resend_tool(name="proj", conversation_id="conv-1", force=True)

    assert res["data"]["status"] == "resent"
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["ANSWER", "ANSWER"]


async def test_resend_targets_a_specific_turn_under_the_same_rule(harness):
    """turn_uuid selects WHICH reply, it does not bypass the duplicate rule — the
    harm of a second copy is identical however the turn was chosen."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [
        _user("u1", "q1"), _assistant("a1", "FIRST REPLY"),
        _user("u2", "q2"), _assistant("a2", "SECOND REPLY"),
    ])
    await h.drain()
    h.orchestrator.posts.clear()

    status, turn = await h.resend(turn_uuid="a1")
    assert status == "already_delivered"
    assert turn.text == "FIRST REPLY"
    assert h.orchestrator.posts == []

    status, turn = await h.resend(turn_uuid="a1", force=True)
    assert status == "resent"
    assert [p["json"]["content"] for p in h.orchestrator.posts] == ["FIRST REPLY"]


async def test_resend_nothing_to_send_when_no_reply(harness):
    """Resend on a session with no completed reply reports nothing to send (no crash,
    no spurious POST)."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", "q1"), _assistant("a1", None)])

    status, turn = await h.resend()

    assert status == "no_reply" and turn is None
    assert h.orchestrator.posts == []


async def test_resend_tool_warns_when_the_session_is_still_working(harness, monkeypatch):
    """A session mid-turn has not answered yet, so the newest COMPLETED reply
    answers an EARLIER prompt. Handing that back unlabelled is how a conversation
    ends up responding to the wrong question."""
    h = harness
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="q1", conversation_id="conv-1")
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", "q1"), _assistant("a1", "OLD ANSWER")])
    await h.drain()

    async def busy(container, name):
        return tn.SessionState(True, None, tn.TURN_RUNNING, "log_growing")

    monkeypatch.setattr(tn, "session_state", busy)
    res = await h.resend_tool(name="proj", conversation_id="conv-1")

    assert res["ok"] is True
    assert res["data"]["content"] == "OLD ANSWER"
    assert res["data"]["session_busy"] is True
    assert "STILL WORKING" in res["data"]["note"]
    assert "not the one you are waiting for" in res["data"]["note"]


async def test_resend_tool_requires_conversation_id(harness):
    """The session_resend TOOL refuses without a conversation_id (the orchestrator injects
    it) rather than guessing where to deliver."""
    h = harness
    res = await h.resend_tool(name="proj")
    assert res["ok"] is False
    assert "conversation_id" in res["error"]


async def test_the_paste_and_the_delivered_reply_each_report_the_session_changed(harness,
                                                                                monkeypatch):
    """A session's status resource is live (MCP-09): the service reports a change when
    the prompt goes in and when its reply is delivered, so a subscribed client reads the
    status again at each."""
    h = harness
    seen = []
    monkeypatch.setattr(ss, "session_change_listeners", [seen.append])
    (h.base / "proj").mkdir(parents=True, exist_ok=True)
    await h.send(name="proj", prompt="what does foo() do?", conversation_id="conv-1")
    assert seen == ["proj"]          # pasted
    _agent_writes(h.base, "proj", "sid-A", [_user("u1", h.paste_calls[-1]),
                                            _assistant("a1", "foo() returns the answer.")])
    await h.drain()
    assert seen == ["proj", "proj"]  # delivered
    await h.drain()
    assert seen == ["proj", "proj"]  # nothing new, nothing reported
