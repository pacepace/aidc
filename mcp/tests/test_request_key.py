"""request_key on session_send, and session_send_status (MCP-49): a caller that lost an answer
repeats the call, and the prompt still runs once."""
import asyncio

import pytest

from aidc_mcp import backend
from aidc_mcp import transcript as ts
from aidc_mcp.service import callbacks as cbk
from aidc_mcp.service import config as orc
from aidc_mcp.service import gitapprove as ga
from aidc_mcp.service import sending as snd
from aidc_mcp.service import state as ss
from aidc_mcp.service import tmux as tmx
from aidc_mcp.service import turns as tn
from tests import toolcall
from tests.statefiles import dead_letters
from tests.test_git_approve import git  # noqa: F401 - fixture
from tests.test_session_send import (  # noqa: F401 - fixtures
    _REAL_SLEEP,
    _let_drainer_run,
    _StubTask,
    idle_state,
    wiring,
)


@pytest.fixture(autouse=True)
def _watched(request):
    ss.session_watchers["proj"] = _StubTask()
    yield
    for task in ss.pending_drainers.values():
        task.cancel()


async def _send(prompt, key="k-1", **kw):
    return await toolcall.tool("session_send")(name="proj", prompt=prompt, conversation_id="c1",
                                               request_key=key, **kw)


async def _status(key="k-1", name="proj"):
    return (await toolcall.tool("session_send_status")(name=name, request_key=key))["data"]


def _restart():
    """aidc-mcp stops and starts: what it held in memory is gone."""
    for task in ss.pending_drainers.values():
        task.cancel()
    for table in (ss.pending_sends, ss.pending_drainers, ss.queue_loaded, ss.session_send_locks):
        table.clear()


async def test_a_repeat_runs_nothing_and_says_the_first_went_in(wiring):  # noqa: F811
    first = (await _send("do it"))["data"]
    assert first["status"] == "sent" and first["request_key"] == "k-1"
    again = await _send("do it")
    assert again["ok"] is True
    d = again["data"]
    assert (d["status"], d["fate"], d["prompt_id"]) == ("already_sent", "pasted",
                                                        first["prompt_id"])
    assert d["pasted_at"]
    assert len(wiring.paste_calls) == 1
    # another key, or none, is another send
    await _send("do it", key="k-2")
    await _send("do it", key=None)
    assert len(wiring.paste_calls) == 3


async def test_the_key_with_another_prompt_is_refused(wiring):  # noqa: F811
    first = (await _send("do it"))["data"]
    res = await _send("do something else")
    assert res["ok"] is False and res["error_code"] == "request_key_reused"
    assert res["data"]["prompt_id"] == first["prompt_id"]
    assert len(wiring.paste_calls) == 1


async def test_a_waiting_prompts_key_survives_a_restart_and_is_told(wiring):  # noqa: F811
    wiring.idle_ok = "input_has_text"
    first = (await _send("later"))["data"]
    assert first["status"] == "queued"
    _restart()
    d = await _status()
    assert (d["fate"], d["prompt_id"], d["position"]) == ("queued", first["prompt_id"], 1)
    # looking starts nothing: the saved queue is not even loaded, so nothing can be pasted
    assert not ss.pending_sends and not ss.pending_drainers
    d = (await _send("later"))["data"]
    assert (d["status"], d["fate"], d["prompt_id"]) == ("already_sent", "queued",
                                                        first["prompt_id"])
    await snd.resume_send_queues()
    assert len(ss.pending_sends["proj"]) == 1
    wiring.idle_ok = True
    await _let_drainer_run("proj")
    assert (await _status())["fate"] == "pasted"
    assert len(wiring.paste_calls) == 1
    _restart()
    assert (await _status())["fate"] == "pasted"


async def test_two_sends_with_one_key_at_once_paste_once(wiring):  # noqa: F811
    results = await asyncio.gather(_send("do it"), _send("do it"))
    assert sorted(r["data"]["status"] for r in results) == ["already_sent", "sent"]
    assert len({r["data"]["prompt_id"] for r in results}) == 1
    assert len(wiring.paste_calls) == 1


async def test_a_cancelled_prompt_stays_cancelled(wiring, idle_state):  # noqa: F811
    wiring.idle_ok = False
    first = (await _send("never mind"))["data"]
    await toolcall.tool("session_queue_cancel")(name="proj", prompt_id=first["prompt_id"])
    d = await _status()
    assert d["fate"] == "cancelled" and d["cancelled_at"]
    wiring.idle_ok = True
    assert (await _send("never mind"))["data"]["fate"] == "cancelled"
    assert wiring.paste_calls == []


async def test_a_removed_sessions_waiting_prompt_is_dropped_and_its_notice_names_the_key(
        wiring, monkeypatch):  # noqa: F811
    monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "http://cb")
    posted = []

    async def post(base, conversation_id, turn, **kw):
        posted.append(cbk.callback_body(turn, "proj"))
        return True
    monkeypatch.setattr(cbk, "post_turn", post)
    wiring.idle_ok = False
    first = (await _send("too late"))["data"]
    wiring.session_state = tn.SESSION_GONE
    await _let_drainer_run("proj")
    for _ in range(20):
        await _REAL_SLEEP(0)
    assert posted[0]["error_code"] == "prompt_dropped"
    assert posted[0]["prompts"] == [{"prompt_id": first["prompt_id"], "sent_by": "",
                                     "conversation_id": "c1", "request_key": "k-1"}]
    assert dead_letters(ss.WATCHER_STATE_DIR, kind="send")[0]["request_key"] == "k-1"
    # told for a session that is gone; one created again under the name starts with no keys
    assert (await _status())["fate"] == "dropped"
    wiring.session_state, wiring.instance = tn.SESSION_EXISTS, "id-2"
    d = await _status()
    assert (d["fate"], d["prompt_id"]) == ("unknown", None)
    wiring.idle_ok = True
    assert (await _send("too late"))["data"]["status"] == "sent"


async def test_a_server_that_stopped_during_the_paste_never_sends_the_key_again(
        wiring, monkeypatch):  # noqa: F811
    async def killed(container, text, window):
        raise asyncio.CancelledError
    monkeypatch.setattr(tmx, "load_and_paste", killed)
    with pytest.raises(asyncio.CancelledError):
        await _send("half way")
    _restart()

    async def paste(container, text, window):
        raise AssertionError("pasted again")
    monkeypatch.setattr(tmx, "load_and_paste", paste)
    d = await _status()
    assert d["fate"] == "unknown" and d["prompt_id"]
    assert (await _send("half way"))["data"]["fate"] == "unknown"


async def test_a_prompt_pasted_as_the_server_stopped_is_not_pasted_again(wiring):  # noqa: F811
    """The queue is saved after the paste is recorded; stopped between the two, the saved
    queue still holds a prompt that went in."""
    wiring.idle_ok = False
    first = (await _send("once"))["data"]
    ts.record_pasted_ids(ss.WATCHER_STATE_DIR, "proj", [first["prompt_id"]], ts.now_iso())
    _restart()
    wiring.idle_ok = True
    await snd.resume_send_queues()
    await _let_drainer_run("proj")
    assert wiring.paste_calls == []


async def test_a_full_queue_leaves_the_key_unused(wiring):  # noqa: F811
    wiring.idle_ok = False
    for i in range(snd.PENDING_MAX_DEPTH):
        await _send(f"p{i}", key=None)
    assert (await _send("one more"))["error_code"] == "queue_full"
    assert (await _status())["prompt_id"] is None


async def test_the_reply_names_the_key_and_a_send_without_one_has_no_such_field(
        wiring):  # noqa: F811
    await _send("with")
    await _send("without", key=None)
    entries = [ts.take_sent_entry(ss.WATCHER_STATE_DIR, "proj", text)["batch"]["prompts"][0]
               for _, text, _ in wiring.paste_calls]
    assert entries[0]["request_key"] == "k-1"
    assert "request_key" not in entries[1]
    # as the stored record is read back for the reply's `prompts`
    assert ts._valid_batch({"pasted_at": "x", "prompts": [entries[0]]})["prompts"] == [entries[0]]


@pytest.mark.parametrize("key", ["x" * 201, "a\nb", "a\x1fb"])
async def test_a_key_that_is_no_name_is_refused(wiring, key):  # noqa: F811
    assert (await _send("do it", key=key))["error_code"] == "invalid_argument"
    res = await toolcall.tool("session_send_status")(name="proj", request_key=key)
    assert res["error_code"] == "invalid_argument"
    assert wiring.paste_calls == []


# --- an answer to the git agent's question ------------------------------------------

async def _approve(key="k-1"):
    return await toolcall.tool("session_send")(name=backend.GIT_SESSION, prompt="Approve",
                                               request_key=key)


async def test_an_approval_sent_twice_decides_once(git):  # noqa: F811
    """The second must not decide whatever request the agent asks about by then."""
    first = (await _approve())["data"]
    assert first["git_request"]["done"] is True
    decided = list(git.decisions)
    d = (await _approve())["data"]
    assert (d["status"], d["fate"], d["prompt_id"]) == ("already_sent", "pasted",
                                                        first["prompt_id"])
    assert git.decisions == decided


async def test_an_approval_that_decided_nothing_may_be_sent_again(git):  # noqa: F811
    git.decide_exit = ga.EXIT_USER_ONLY
    await _approve()
    assert (await _status(name=backend.GIT_SESSION))["prompt_id"] is None
