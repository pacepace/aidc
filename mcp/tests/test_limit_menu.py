"""Claude Code's usage-limit menu (K8S-17, owner ruling 2026-11-28): once the account broker
has moved the session to another account, aidc closes the menu and sends the refused prompt
again through the queue; where the account has not changed, or cannot be read, the menu is
left for a person.

Every exec is stubbed: the screen (tmux.capture_screen), the keys (tmux.tmux_exec), the
account files (tmux.limit_accounts) and the session's instance; the drainer the resend
starts is recorded, never run. No test reaches docker or kubectl.
"""
import asyncio
import json
from datetime import datetime
from pathlib import Path

import pytest

from aidc_mcp import transcript as ts
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import sending as snd
from aidc_mcp.service import state as ss
from aidc_mcp.service import tmux as tmx
from aidc_mcp.service import turns as tn
from tests.logs import patch_log_event

SCREENS = Path(__file__).parent / "fixtures" / "screens"
LIMIT_SCREEN = (SCREENS / "claude-2.1.332-limit-menu.ansi").read_text()
EMPTY_SCREEN = (SCREENS / "claude-2.1.27x-idle-empty.ansi").read_text()
TYPED_SCREEN = (SCREENS / "claude-2.1.27x-typed-unsent.ansi").read_text()
LIMIT_ACCOUNTS = tmx.limit_accounts

ERROR_AT = "2026-11-28T08:52:10.025Z"
ERROR_S = datetime.fromisoformat(ERROR_AT.replace("Z", "+00:00")).timestamp()
FRAMED = ts.frame_prompt("reply with the word TWO", conversation_id="conv-1")


def _prompt(uuid, text, **extra):
    return {"type": "user", "uuid": uuid, "timestamp": "2026-11-28T08:52:09.363Z",
            "message": {"role": "user", "content": [{"type": "text", "text": text}]}, **extra}


def _reply(uuid, text, stop="end_turn"):
    return {"type": "assistant", "uuid": uuid, "timestamp": "2026-11-28T08:50:48.943Z",
            "message": {"role": "assistant", "content": [{"type": "text", "text": text}],
                        "stop_reason": stop}}


def _limit_error(uuid="err-1", at=ERROR_AT, words="You've hit your weekly limit · resets "
                 "Dec 2, 10am (UTC)", **extra):
    return {"type": "assistant", "uuid": uuid, "timestamp": at, "isApiErrorMessage": True,
            "message": {"role": "assistant", "content": [{"type": "text", "text": words}],
                        "stop_reason": "stop_sequence"}, **extra}


REFUSED = [_prompt("u1", "reply with the word ONE"), _reply("a1", "ONE"),
           _prompt("u2", FRAMED), _limit_error()]


# --- the refusal in the transcript -------------------------------------------------------

def test_the_refusal_names_its_error_line_and_the_prompt_as_sent():
    refusal = ts.limit_refusal(REFUSED)
    assert refusal == ts.LimitRefusal(error_uuid="err-1", at=ERROR_S, prompt=FRAMED)


def test_claude_codes_error_name_alone_marks_a_limit():
    objs = [_prompt("u1", "go"), _limit_error(words="API Error", error="rate_limit")]
    assert ts.limit_refusal(objs).prompt == "go"


def test_the_prompt_of_a_turn_cut_off_by_the_limit_is_its_opening_prompt():
    tool_use = {"type": "assistant", "uuid": "a1",
                "message": {"role": "assistant", "stop_reason": "tool_use",
                            "content": [{"type": "tool_use", "id": "t1", "name": "Bash"}]}}
    result = {"type": "user", "uuid": "r1",
              "message": {"role": "user",
                          "content": [{"type": "tool_result", "tool_use_id": "t1"}]}}
    objs = [_prompt("u1", "run the tests"), tool_use, result, _limit_error()]
    assert ts.limit_refusal(objs).prompt == "run the tests"


def test_a_prompt_held_and_run_by_claude_code_counts():
    objs = [_prompt("u1", "held one", promptSource="queued"), _limit_error()]
    assert ts.limit_refusal(objs).prompt == "held one"


@pytest.mark.parametrize("objs", [
    # Sent again and answered: the refusal is no longer at the tail.
    [*REFUSED, _prompt("u3", FRAMED), _reply("a3", "TWO")],
    # Sent again, not answered yet.
    [*REFUSED, _prompt("u3", FRAMED)],
    # Another API error is no limit.
    [_prompt("u1", "go"), _limit_error(words="Overloaded")],
    # A finished reply.
    [_prompt("u1", "go"), _reply("a1", "done")],
    # A turn Claude Code opened itself: nobody sent a prompt.
    [_prompt("u1", "<task-notification>done</task-notification>",
             origin={"kind": "task-notification"}), _limit_error()],
    # An error line with no uuid cannot key a refusal.
    [_prompt("u1", "go"), {**_limit_error(), "uuid": None}],
    [],
])
def test_no_refusal(objs):
    assert ts.limit_refusal(objs) is None


# --- the account probe -------------------------------------------------------------------

def test_the_probe_reads_the_account_and_the_limit_record():
    out = 'second\n{"account":"main","at_s":5,"kind":"weekly"}\naidc-probe:ok\n'
    assert tmx.limit_accounts_answer(out) == ("second", {"account": "main", "at_s": 5,
                                                         "kind": "weekly"})


@pytest.mark.parametrize("out", [
    "",                                            # the exec failed, or a file was missing
    'second\n{"account":"main"}\n',                # no closing line
    "second\nnot json\naidc-probe:ok\n",
    'second\n["main"]\naidc-probe:ok\n',
])
def test_a_probe_that_did_not_answer_is_none(out):
    assert tmx.limit_accounts_answer(out) is None


async def test_a_failed_exec_is_none(monkeypatch):
    """The exec failing (container not running, docker not answering) prints nothing."""
    seen = {}

    class Proc:
        returncode = 1

        async def communicate(self):
            return b"", b"Error: No such container"

    async def create(*argv, **kwargs):
        seen["argv"] = argv
        return Proc()

    monkeypatch.setattr(asyncio, "create_subprocess_exec", create)
    assert await tmx.limit_accounts("c") is None
    assert "vscode" in seen["argv"] and tmx.LIMIT_FILE in seen["argv"]


# --- the recovery ------------------------------------------------------------------------

class Session:
    """A session showing the limit menu: Escape closes it (to `after_esc`)."""

    def __init__(self, monkeypatch, *, accounts=("second", {"account": "main",
                                                             "at_s": int(ERROR_S)}),
                 objs=REFUSED, after_esc=EMPTY_SCREEN):
        self.menu_up = True
        self.after_esc = after_esc
        self.keys: list[list[str]] = []
        self.accounts = accounts
        self.objs = list(objs)
        self.spawned: list[str] = []
        self.events: list[tuple[str, dict]] = []
        monkeypatch.setattr(tmx, "capture_screen", self.capture)
        monkeypatch.setattr(tmx, "tmux_exec", self.tmux)
        monkeypatch.setattr(tmx, "limit_accounts", self.read_accounts)
        monkeypatch.setattr(tn, "session_transcript", lambda name: (self.objs, 0.0, "ok"))
        monkeypatch.setattr(tn, "session_instance", self.instance)
        monkeypatch.setattr(snd, "_spawn_drainer",
                            lambda container, name, delay=0.0: self.spawned.append(name))
        monkeypatch.setattr(snd, "_LIMIT_ESC_POLL_S", 0)
        patch_log_event(monkeypatch, lambda event, **f: self.events.append((event, f)))

    async def capture(self, container, window):
        return LIMIT_SCREEN if self.menu_up else self.after_esc

    async def tmux(self, container, args):
        self.keys.append(args)
        if args[-1] == "Escape":
            self.menu_up = False
        return 0

    async def read_accounts(self, container):
        return self.accounts

    async def instance(self, name):
        return tn.SESSION_EXISTS, "inst-1"

    def named(self, event):
        return [f for e, f in self.events if e == event]


ESCAPE = ["send-keys", "-t", "main:claude", "Escape"]


@pytest.mark.real_limit_recovery
async def test_switched_closes_the_menu_and_queues_the_refused_prompt_first(monkeypatch):
    s = Session(monkeypatch)
    waiting = ts.QueuedPrompt(text="later", enqueued_at=ts.now_iso(), paste_text="later")
    ss.pending_sends["sess"] = [waiting]

    outcome, _, refusal = await snd.limit_menu_pass("c", "sess")

    assert outcome == "done" and refusal == "err-1"
    assert s.keys == [ESCAPE]
    head, behind = ss.pending_sends["sess"]
    assert head.paste() == FRAMED and head.text == "reply with the word TWO"
    assert head.session_instance == "inst-1" and behind is waiting
    assert behind.waiting_reason == "queued_behind"
    assert s.spawned == ["sess"]
    assert ss.limit_refusals_handled["sess"] == "err-1"
    assert s.named("session_limit_menu_closed")[0]["refusal_uuid"] == "err-1"
    assert s.named("session_limit_prompt_resent")[0]["prompt_id"] == head.prompt_id
    # persisted with the queue, so a restart still sends it
    queues, _ = ts.load_send_queues(ss.WATCHER_STATE_DIR)
    assert [q.paste() for q in queues["sess"]] == [FRAMED, "later"]


@pytest.mark.real_limit_recovery
@pytest.mark.parametrize("accounts, why", [
    (("main", {"account": "main", "at_s": int(ERROR_S)}), "not_switched"),
    (None, "accounts_unread"),                                   # unreadable, or exec failed
    (("", {"account": "main", "at_s": int(ERROR_S)}), "accounts_unread"),
    (("second", {"at_s": int(ERROR_S)}), "accounts_unread"),
    (("second", {"account": "", "at_s": int(ERROR_S)}), "accounts_unread"),
    # an earlier limit's record: its account says nothing about this refusal's
    (("second", {"account": "main", "at_s": int(ERROR_S) - 3600}), "limit_record_stale"),
    (("second", {"account": "main"}), "limit_record_stale"),
])
async def test_not_switched_or_unreadable_sends_no_keys(monkeypatch, accounts, why):
    s = Session(monkeypatch, accounts=accounts)
    outcome, reason, _ = await snd.limit_menu_pass("c", "sess")
    assert (outcome, reason) == ("waiting", why)
    assert s.keys == [] and "sess" not in ss.pending_sends and s.spawned == []


@pytest.mark.real_limit_recovery
async def test_a_failed_account_exec_sends_no_keys(monkeypatch):
    s = Session(monkeypatch)

    class Proc:
        returncode = 1

        async def communicate(self):
            return b"", b""

    async def create(*argv, **kwargs):
        return Proc()

    monkeypatch.setattr(tmx, "limit_accounts", LIMIT_ACCOUNTS)   # the real probe
    monkeypatch.setattr(asyncio, "create_subprocess_exec", create)
    outcome, reason, _ = await snd.limit_menu_pass("c", "sess")
    assert (outcome, reason) == ("waiting", "accounts_unread") and s.keys == []



@pytest.mark.real_limit_recovery
async def test_once_per_refusal(monkeypatch):
    s = Session(monkeypatch)
    assert (await snd.limit_menu_pass("c", "sess"))[0] == "done"
    s.menu_up = True   # the same refusal at the tail, and a menu again
    outcome, reason, _ = await snd.limit_menu_pass("c", "sess")
    assert (outcome, reason) == ("waiting", "already_resent")
    assert s.keys == [ESCAPE] and len(ss.pending_sends["sess"]) == 1


@pytest.mark.real_limit_recovery
async def test_a_new_refusal_on_the_new_account_is_handled_afresh(monkeypatch):
    s = Session(monkeypatch)
    await snd.limit_menu_pass("c", "sess")
    ss.pending_sends.pop("sess")
    # sent again, refused again on the new account, and the broker moved on once more
    s.objs = [*REFUSED, _prompt("u3", FRAMED),
              _limit_error("err-2", at="2026-11-28T08:53:10.000Z")]
    s.accounts = ("third", {"account": "second", "at_s": int(ERROR_S) + 60})
    s.menu_up = True
    assert (await snd.limit_menu_pass("c", "sess"))[0] == "done"
    assert s.keys == [ESCAPE, ESCAPE] and ss.limit_refusals_handled["sess"] == "err-2"


@pytest.mark.real_limit_recovery
async def test_text_in_the_box_after_esc_is_not_pasted_on(monkeypatch):
    s = Session(monkeypatch, after_esc=TYPED_SCREEN)
    assert (await snd.limit_menu_pass("c", "sess"))[0] == "done"
    assert s.keys == [ESCAPE] and "sess" not in ss.pending_sends
    assert s.named("session_limit_prompt_not_resent")[0]["input_box"] == "has_text"


@pytest.mark.real_limit_recovery
async def test_a_menu_esc_did_not_close_is_tried_again_later(monkeypatch):
    s = Session(monkeypatch)

    async def ignored(container, args):
        s.keys.append(args)
        return 0

    monkeypatch.setattr(tmx, "tmux_exec", ignored)
    outcome, reason, _ = await snd.limit_menu_pass("c", "sess")
    assert (outcome, reason) == ("waiting", "menu_still_open")
    assert "sess" not in ss.limit_refusals_handled and "sess" not in ss.pending_sends


@pytest.mark.real_limit_recovery
@pytest.mark.parametrize("screen, outcome", [(EMPTY_SCREEN, "gone"), ("", "waiting")])
async def test_no_menu_or_no_screen_sends_no_keys(monkeypatch, screen, outcome):
    s = Session(monkeypatch)
    s.menu_up = False
    s.after_esc = screen
    assert (await snd.limit_menu_pass("c", "sess"))[0] == outcome
    assert s.keys == []


@pytest.mark.real_limit_recovery
async def test_no_refusal_in_the_transcript_sends_no_keys(monkeypatch):
    s = Session(monkeypatch, objs=[_prompt("u1", "go"), _reply("a1", "done")])
    assert (await snd.limit_menu_pass("c", "sess"))[1] == "refusal_not_found"
    assert s.keys == []


@pytest.mark.real_limit_recovery
async def test_the_watch_leaves_a_menu_that_never_switches_for_a_person(monkeypatch):
    s = Session(monkeypatch, accounts=("main", {"account": "main", "at_s": int(ERROR_S)}))
    monkeypatch.setattr(snd, "LIMIT_POLL_S", 0.001)
    monkeypatch.setattr(snd, "LIMIT_WATCH_S", 0.005)
    snd.start_limit_recovery("c", "sess")
    snd.start_limit_recovery("c", "sess")   # one task per session
    task = ss.limit_recoveries["sess"]
    await task
    assert s.keys == [] and "sess" not in ss.limit_recoveries
    assert s.named("session_limit_menu_left") == [{"session": "sess",
                                                    "reason": "not_switched",
                                                    "refusal_uuid": "err-1"}]


@pytest.mark.real_limit_recovery
async def test_the_watch_recovers_once_the_broker_switches(monkeypatch):
    s = Session(monkeypatch, accounts=("main", {"account": "main", "at_s": int(ERROR_S)}))
    monkeypatch.setattr(snd, "LIMIT_POLL_S", 0.001)
    passes = 0
    real_pass = snd.limit_menu_pass

    async def counted(container, name):
        nonlocal passes
        passes += 1
        if passes == 3:   # the broker's pass came round
            s.accounts = ("second", {"account": "main", "at_s": int(ERROR_S)})
        return await real_pass(container, name)

    monkeypatch.setattr(snd, "limit_menu_pass", counted)
    snd.start_limit_recovery("c", "sess")
    await ss.limit_recoveries["sess"]
    assert s.keys == [ESCAPE] and ss.pending_sends["sess"][0].paste() == FRAMED
    assert s.named("session_limit_menu_left") == []


@pytest.mark.real_limit_recovery
async def test_a_saved_queue_not_read_yet_is_read_before_the_prompt_goes_back(monkeypatch):
    """A startup whose queue load failed leaves the saved queue unread: putting the refused
    prompt back reads it first, so saving the queue keeps its prompts behind the refused one."""
    s = Session(monkeypatch)
    saved = [ts.QueuedPrompt(text="saved one", enqueued_at=ts.now_iso(), paste_text="saved one"),
             ts.QueuedPrompt(text="saved two", enqueued_at=ts.now_iso(), paste_text="saved two")]
    ts.save_send_queue(ss.WATCHER_STATE_DIR, "sess", saved)
    assert "sess" not in ss.queue_loaded and "sess" not in ss.pending_sends

    assert (await snd.limit_menu_pass("c", "sess"))[0] == "done"

    assert [q.paste() for q in ss.pending_sends["sess"]] == [FRAMED, "saved one", "saved two"]
    queues, _ = ts.load_send_queues(ss.WATCHER_STATE_DIR)
    assert [q.paste() for q in queues["sess"]] == [FRAMED, "saved one", "saved two"]
    assert "sess" in ss.queue_loaded and s.keys == [ESCAPE]
    assert s.named("session_limit_prompt_resent")[0]["depth"] == 3


class SlowMenu(Session):
    """Esc closes the menu only after the pass that sent it has stopped looking."""

    def __init__(self, monkeypatch, **kwargs):
        super().__init__(monkeypatch, **kwargs)
        self.esc_seen = False

    async def tmux(self, container, args):
        self.keys.append(args)
        if args[-1] == "Escape":
            self.esc_seen = True
        return 0

    def redraw(self):
        """Claude Code finally draws the screen Esc left."""
        self.menu_up = not self.esc_seen


@pytest.mark.real_limit_recovery
async def test_esc_is_logged_when_it_is_sent(monkeypatch):
    s = SlowMenu(monkeypatch)
    outcome, reason, _ = await snd.limit_menu_pass("c", "sess")
    assert (outcome, reason) == ("waiting", "menu_still_open")
    assert s.named("session_limit_esc_sent") == [{"session": "sess", "refusal_uuid": "err-1"}]
    assert ss.limit_esc_sent["sess"] == "err-1"


@pytest.mark.real_limit_recovery
async def test_a_menu_closed_late_by_our_esc_still_sends_the_prompt_again(monkeypatch):
    s = SlowMenu(monkeypatch)
    await snd.limit_menu_pass("c", "sess")
    s.redraw()

    outcome, _, refusal = await snd.limit_menu_pass("c", "sess")

    assert (outcome, refusal) == ("done", "err-1")
    assert s.keys == [ESCAPE]
    assert [q.paste() for q in ss.pending_sends["sess"]] == [FRAMED]
    assert s.spawned == ["sess"]
    assert ss.limit_refusals_handled["sess"] == "err-1" and "sess" not in ss.limit_esc_sent
    closed = s.named("session_limit_menu_closed")
    assert closed == [{"session": "sess", "refusal_uuid": "err-1", "input_box": "empty",
                       "seen_late": True}]
    assert s.named("session_limit_prompt_resent")[0]["refusal_uuid"] == "err-1"


@pytest.mark.real_limit_recovery
async def test_a_menu_closed_late_onto_text_logs_why_the_prompt_was_not_sent(monkeypatch):
    s = SlowMenu(monkeypatch, after_esc=TYPED_SCREEN)
    await snd.limit_menu_pass("c", "sess")
    s.redraw()
    assert (await snd.limit_menu_pass("c", "sess"))[0] == "done"
    assert "sess" not in ss.pending_sends and s.spawned == []
    assert s.named("session_limit_prompt_not_resent") == [
        {"session": "sess", "refusal_uuid": "err-1", "input_box": "has_text",
         "reason": "input_box_not_empty"}]


@pytest.mark.real_limit_recovery
async def test_a_menu_closed_late_after_the_transcript_moved_on_logs_it(monkeypatch):
    """A prompt went in after the refusal (a person sent it again, say): ours is not sent
    again on top of it, and the log says so."""
    s = SlowMenu(monkeypatch)
    await snd.limit_menu_pass("c", "sess")
    s.redraw()
    s.objs = [*REFUSED, _prompt("u3", "typed by a person")]
    assert (await snd.limit_menu_pass("c", "sess"))[0] == "done"
    assert "sess" not in ss.pending_sends and s.spawned == []
    assert s.named("session_limit_prompt_not_resent") == [
        {"session": "sess", "refusal_uuid": "err-1", "reason": "refusal_not_at_tail"}]
    assert "sess" not in ss.limit_esc_sent


@pytest.mark.real_limit_recovery
async def test_the_watch_finishes_a_menu_closed_late(monkeypatch):
    """The watch's next pass, not a person, finishes what the late close left: the prompt is
    queued, and the watch ends without leaving a menu."""
    s = SlowMenu(monkeypatch)
    monkeypatch.setattr(snd, "LIMIT_POLL_S", 0.001)
    real_pass = snd.limit_menu_pass

    async def redrawn(container, name):
        result = await real_pass(container, name)
        s.redraw()
        return result

    monkeypatch.setattr(snd, "limit_menu_pass", redrawn)
    snd.start_limit_recovery("c", "sess")
    await ss.limit_recoveries["sess"]
    assert [q.paste() for q in ss.pending_sends["sess"]] == [FRAMED]
    assert s.named("session_limit_menu_left") == []


@pytest.mark.real_limit_recovery
async def test_a_menu_never_closed_by_aidc_still_ends_as_gone(monkeypatch):
    s = Session(monkeypatch)
    s.menu_up = False
    assert await snd.limit_menu_pass("c", "sess") == ("gone", "", "")
    assert s.events == [] and "sess" not in ss.pending_sends


# --- the triggers ------------------------------------------------------------------------

async def test_the_drainers_free_check_starts_the_recovery(monkeypatch):
    from claude_terminal import screen as scr
    started = []
    monkeypatch.setattr(snd, "start_limit_recovery",
                        lambda container, name: started.append((container, name)))

    async def state(container, name):
        return tn.SessionState(True, scr.classify(LIMIT_SCREEN), tn.TURN_IDLE, "log_finished")

    monkeypatch.setattr(tn, "session_state", state)
    assert await snd._check_free("c", "sess") == tn.WHY_NOT_AT_PROMPT
    assert started == [("c", "sess")]


async def test_a_free_check_without_the_menu_starts_nothing(monkeypatch):
    from claude_terminal import screen as scr
    started = []
    monkeypatch.setattr(snd, "start_limit_recovery",
                        lambda container, name: started.append((container, name)))

    async def state(container, name):
        return tn.SessionState(True, scr.classify(EMPTY_SCREEN), tn.TURN_IDLE, "turn_stopped")

    monkeypatch.setattr(tn, "session_state", state)
    assert await snd._check_free("c", "sess") == ""
    assert started == []


@pytest.mark.real_limit_recovery
async def test_nothing_queued_goes_in_before_a_late_closed_menus_refused_prompt(monkeypatch):
    """The Esc closes the menu after its pass stopped looking, with a prompt queued behind the
    refusal: the drainer's free check finds an empty box but does not paste; the watch's next
    pass puts the refused prompt back at the head, and then the box is free."""
    from claude_terminal import screen as scr
    s = SlowMenu(monkeypatch)
    behind = ts.QueuedPrompt(text="later", enqueued_at=ts.now_iso(), paste_text="later")
    ss.pending_sends["sess"] = [behind]
    await snd.limit_menu_pass("c", "sess")
    s.redraw()
    started = []
    monkeypatch.setattr(snd, "start_limit_recovery",
                        lambda container, name: started.append((container, name)))

    async def state(container, name):
        return tn.SessionState(True, scr.classify(EMPTY_SCREEN), tn.TURN_IDLE, "turn_stopped")

    monkeypatch.setattr(tn, "session_state", state)
    assert await snd._check_free("c", "sess") == snd.LIMIT_RECOVERY_PENDING
    assert started == [("c", "sess")]
    assert snd.LIMIT_RECOVERY_PENDING in snd.WAITING_EXPLAINED

    assert (await snd.limit_menu_pass("c", "sess"))[0] == "done"
    assert [q.paste() for q in ss.pending_sends["sess"]] == [FRAMED, "later"]
    assert await snd._check_free("c", "sess") == ""


@pytest.mark.real_limit_recovery
async def test_a_watch_that_gave_up_after_esc_is_started_again_by_the_free_check(monkeypatch):
    """The watch ended (LIMIT_WATCH_S) with aidc's Esc unhandled, and the menu closed after:
    the next free check starts a watch whose first pass puts the refused prompt back."""
    from claude_terminal import screen as scr
    s = SlowMenu(monkeypatch)
    await snd.limit_menu_pass("c", "sess")
    s.redraw()
    assert "sess" not in ss.limit_recoveries

    async def state(container, name):
        return tn.SessionState(True, scr.classify(EMPTY_SCREEN), tn.TURN_IDLE, "turn_stopped")

    monkeypatch.setattr(tn, "session_state", state)
    assert await snd._check_free("c", "sess") == snd.LIMIT_RECOVERY_PENDING
    await ss.limit_recoveries["sess"]
    assert [q.paste() for q in ss.pending_sends["sess"]] == [FRAMED]
    assert "sess" not in ss.limit_esc_sent


def _write(base, objs):
    d = base / "sess"
    d.mkdir(parents=True, exist_ok=True)
    (d / "s1.jsonl").write_text("\n".join(json.dumps(o) for o in objs) + "\n", encoding="utf-8")


async def _nosleep(_d):
    return None


@pytest.mark.parametrize("tail, starts", [
    (_limit_error(), True),
    (_limit_error(words="Overloaded"), False),
    (_reply("a2", "TWO"), False),
])
async def test_the_watcher_starts_the_recovery_on_a_limit_refusal(monkeypatch, tmp_path,
                                                                   tail, starts):
    from aidc_mcp import backend
    started = []
    monkeypatch.setattr(snd, "start_limit_recovery",
                        lambda container, name: started.append((container, name)))
    base, state_dir = tmp_path / "t", tmp_path / "w"
    delivered = []

    async def post(turn, attempt):
        delivered.append(turn)
        return True

    _write(base, REFUSED[:2])
    for _ in range(2):   # the first pass baselines
        await dlv._drain_transcript_once("sess", "conv", "http://cb", transcripts_base=base,
                                         state_dir=state_dir, post_fn=post,
                                         sleep_fn=_nosleep)
    _write(base, [*REFUSED[:3], tail])
    await dlv._drain_transcript_once("sess", "conv", "http://cb", transcripts_base=base,
                                     state_dir=state_dir, post_fn=post, sleep_fn=_nosleep)
    assert delivered, "the turn was delivered"
    assert started == ([(backend.target("sess"), "sess")] if starts else [])
