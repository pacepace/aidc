"""Tests for the transcript delivery loop (design-09 chunk 2, MCP-17/18/19).

Exercises _drain_transcript_once and _deliver_with_retry with an injected
post function and no-op sleep, against fixture transcript files in tmp dirs.
"""
import asyncio
import json
import os
import sqlite3
import time
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from aidc_mcp import store as state_store
from aidc_mcp import transcript as ts
from aidc_mcp.service import callbacks as cbk
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import state as ss
from aidc_mcp.service import turns as tn
from tests.logs import log_event_patched, patch_log_event
from tests.statefiles import dead_letters, forget, put_raw, stored


class _EmptyStrError(Exception):
    """Reproduces the original incident: str(exc) == '' but repr identifies it."""

    def __str__(self):
        return ""


def _http_client(post_side_effect):
    client = AsyncMock()
    client.__aenter__ = AsyncMock(return_value=client)
    client.__aexit__ = AsyncMock(return_value=False)
    client.post = AsyncMock(side_effect=post_side_effect)
    return client


# --- fixtures ----------------------------------------------------------------

def _user(uuid, text):
    return {"type": "user", "uuid": uuid,
            "message": {"role": "user", "content": [{"type": "text", "text": text}]}}


def _assistant(uuid, text, stop="end_turn", **extra):
    blocks = [{"type": "text", "text": text}] if text is not None else [{"type": "tool_use", "id": "t"}]
    return {"type": "assistant", "uuid": uuid,
            "message": {"role": "assistant", "content": blocks, "stop_reason": stop}, **extra}


def _ask_line(uuid, question="Which wins?"):
    """An assistant line that blocks on AskUserQuestion (stop_reason tool_use)."""
    block = {"type": "tool_use", "id": "aq", "name": "AskUserQuestion",
             "input": {"questions": [{"question": question,
                                      "options": [{"label": "A", "description": "first"}]}]}}
    return {"type": "assistant", "uuid": uuid,
            "message": {"role": "assistant", "content": [block], "stop_reason": "tool_use"}}


def _mk_transcript(base, session, sid, objs, mtime=None):
    d = base / session
    d.mkdir(parents=True, exist_ok=True)
    p = d / f"{sid}.jsonl"
    p.write_text("\n".join(json.dumps(o) for o in objs) + "\n", encoding="utf-8")
    if mtime is not None:
        os.utime(p, (mtime, mtime))
    return p


async def _nosleep(_d):
    return None


class Recorder:
    """Injectable post_fn(turn, attempt) -> bool."""

    def __init__(self, fail_times=0, always_fail=False):
        self.delivered = []
        self.calls = 0
        self.fail_times = fail_times
        self.always_fail = always_fail

    async def __call__(self, turn, attempt):
        self.calls += 1
        if self.always_fail:
            return False
        if self.calls <= self.fail_times:
            return False
        self.delivered.append(turn.terminal_uuid)
        return True


# --- cbk.deliver_with_retry -----------------------------------------------------

class TestDeliverWithRetry:
    async def test_succeeds_first_try(self):
        rec = Recorder()
        assert await cbk.deliver_with_retry(ts.Turn("a1", "x"), post_fn=rec, sleep_fn=_nosleep) is True
        assert rec.calls == 1

    async def test_retries_then_succeeds(self):
        rec = Recorder(fail_times=2)
        assert await cbk.deliver_with_retry(ts.Turn("a1", "x"), post_fn=rec, sleep_fn=_nosleep) is True
        assert rec.calls == 3

    async def test_budget_exhausted_returns_false(self):
        rec = Recorder(always_fail=True)
        ok = await cbk.deliver_with_retry(ts.Turn("a1", "x"), post_fn=rec, sleep_fn=_nosleep, budget=5.0)
        assert ok is False
        assert rec.calls >= 2  # tried a couple times before the next backoff blew the budget

    async def test_permanent_failure_stops_after_one_attempt(self):
        """A permanent HTTP status (e.g. 404 conversation-gone) must NOT be retried:
        the identical POST cannot succeed, and retrying floods the endpoint (the 34x
        meltdown). One attempt, then dead-letter (False)."""
        calls = 0

        async def gone(turn, attempt):
            nonlocal calls
            calls += 1
            raise cbk._PermanentDeliveryError(404)

        ok = await cbk.deliver_with_retry(ts.Turn("a1", "x"), post_fn=gone, sleep_fn=_nosleep)
        assert ok is False
        assert calls == 1  # <-- did NOT retry the dead conversation


# --- dlv._drain_transcript_once (forward-only: first pass baselines, no replay) ----

async def _drain(base, state, rec, session="sess", conv="conv"):
    await dlv._drain_transcript_once(session, conv, "http://cb", transcripts_base=base,
                                 state_dir=state, post_fn=rec, sleep_fn=_nosleep)


class TestDrain:
    async def test_forward_only_first_watch_does_not_replay_history(self, tmp_path):
        """The replay bug: a first watch on a session with existing history must
        NOT deliver that history — only turns that complete afterward."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [
            _user("u1", "a"), _assistant("a1", "OLD-1"),
            _user("u2", "b"), _assistant("a2", "OLD-2"),
        ])
        rec = Recorder()
        await _drain(base, state, rec)              # first pass = baseline only
        assert rec.delivered == []                  # <-- no replay of OLD-1/OLD-2
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.last_delivered_uuid == "a2"     # anchored at current end
        assert mark.session_id == "sid1"

    async def test_delivers_only_turns_after_baseline_then_dedups(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        hist = [_user("u1", "a"), _assistant("a1", "OLD")]
        _mk_transcript(base, "sess", "sid1", hist)
        rec = Recorder()
        await _drain(base, state, rec)              # baseline past OLD
        assert rec.delivered == []
        # New turns after watching begins.
        _mk_transcript(base, "sess", "sid1", hist + [
            _user("u2", "b"), _assistant("a2", "NEW1"),
            _user("u3", "c"), _assistant("a3", "NEW2"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a2", "a3"]
        await _drain(base, state, rec)              # dedup
        assert rec.delivered == ["a2", "a3"]

    @staticmethod
    def _filler(uuid, at):
        """Claude Code's own line closing a turn that ended with no reply, written once the
        next prompt comes (live 2026-11-27, Claude Code 2.1.332)."""
        return _ts({"type": "assistant", "uuid": uuid, "message": {
            "role": "assistant", "model": ts.SYNTHETIC_MODEL, "stop_reason": "stop_sequence",
            "content": [{"type": "text", "text": ts.NO_RESPONSE_FILLER}]}}, at)

    async def test_a_turn_cut_off_before_the_watch_is_not_delivered_when_closed(self, tmp_path):
        """A turn cut off in an earlier run (its tool call rejected, then Claude restarted)
        is still open when the watch starts; the next prompt makes Claude Code close it with
        its filler. That is history: the watch delivers the new turn only."""
        base = tmp_path / "t"; state = tmp_path / "s"
        old = "2020-01-01T00:00:00.000Z"
        hist = [_ts(_user("u1", "a"), old), _ts(_assistant("a1", "OLD"), old),
                _ts(_user("u2", "git request 1 waits"), old),
                _ts(_assistant("a2", None, stop="tool_use"), old)]
        _mk_transcript(base, "sess", "sid1", hist)
        rec = Recorder()
        await _drain(base, state, rec)              # the watch starts
        new = "2100-01-01T00:00:00.000Z"
        _mk_transcript(base, "sess", "sid1", hist + [
            self._filler("f1", new), _ts(_user("u3", "git request 2 waits"), new),
            _ts(_assistant("a3", "NEW"), new)])
        await _drain(base, state, rec)
        assert rec.delivered == ["a3"]
        assert ts.load_watermark(state, "sess", "conv").last_delivered_uuid == "a3"

    async def test_a_turn_cut_off_within_the_clock_slack_is_delivered(self, tmp_path):
        """The transcript's times are the session's clock, the watch's anchor the MCP
        server's (different nodes on Kubernetes): a turn cut off a few seconds before the
        watch began is within their skew, so it is delivered, never skipped as history."""
        import datetime as _dt
        base = tmp_path / "t"; state = tmp_path / "s"
        near = (_dt.datetime.now(_dt.UTC) - _dt.timedelta(seconds=dlv.CLOCK_SLACK_S / 3)
                ).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        old = "2020-01-01T00:00:00.000Z"
        hist = [_ts(_user("u1", "a"), old), _ts(_assistant("a1", "OLD"), old),
                _ts(_user("u2", "git request 1 waits"), near),
                _ts(_assistant("a2", None, stop="tool_use"), near)]
        _mk_transcript(base, "sess", "sid1", hist)
        rec = Recorder()
        await _drain(base, state, rec)
        new = "2100-01-01T00:00:00.000Z"
        _mk_transcript(base, "sess", "sid1", hist + [
            self._filler("f1", new), _ts(_user("u3", "git request 2 waits"), new),
            _ts(_assistant("a3", "NEW"), new)])
        await _drain(base, state, rec)
        assert rec.delivered == ["f1", "a3"]

    async def test_a_turn_cut_off_while_watched_is_still_delivered_when_closed(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        old, new = "2020-01-01T00:00:00.000Z", "2100-01-01T00:00:00.000Z"
        hist = [_ts(_user("u1", "a"), old), _ts(_assistant("a1", "OLD"), old)]
        _mk_transcript(base, "sess", "sid1", hist)
        rec = Recorder()
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "sid1", hist + [
            _ts(_user("u2", "b"), new), _ts(_assistant("a2", None, stop="tool_use"), new),
            self._filler("f1", new)])
        await _drain(base, state, rec)
        assert rec.delivered == ["f1"]

    async def test_baseline_persists_across_restart_no_replay(self, tmp_path):
        """A re-baseline with no new history re-anchors to the same turn — so a
        re-register (e.g. after MCP restart) never replays already-seen history."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u1", "a"), _assistant("a1", "OLD")])
        rec = Recorder()
        await _drain(base, state, rec)              # baseline
        # Simulate restart: the watcher is gone but the mark file remains.
        await dlv._baseline_watermark("sess", "conv", transcripts_base=base, state_dir=state)
        await _drain(base, state, rec)
        assert rec.delivered == []                  # still no replay

    async def test_reconnect_reanchors_forward_and_skips_backlog(self, tmp_path):
        """Forward-only-on-connect (the catch-up fix): if history accumulates
        while the watcher is DOWN, a reconnect re-baseline re-anchors to the
        current end and must NOT replay that backlog to 'catch up' — only turns
        that complete AFTER the reconnect are delivered."""
        base = tmp_path / "t"; state = tmp_path / "s"
        hist = [_user("u1", "a"), _assistant("a1", "OLD")]
        _mk_transcript(base, "sess", "sid1", hist)
        rec = Recorder()
        await _drain(base, state, rec)              # baseline past OLD (last=a1)
        # Watcher down; the session keeps running and accumulates a BACKLOG.
        backlog = hist + [
            _user("u2", "b"), _assistant("a2", "GAP-1"),
            _user("u3", "c"), _assistant("a3", "GAP-2"),
        ]
        _mk_transcript(base, "sess", "sid1", backlog)
        # Reconnect: the re-baseline must SKIP the gap, not deliver GAP-1/GAP-2.
        await dlv._baseline_watermark("sess", "conv", transcripts_base=base, state_dir=state)
        await _drain(base, state, rec)
        assert rec.delivered == []                  # <-- backlog NOT caught up
        assert ts.load_watermark(state, "sess", "conv").last_delivered_uuid == "a3"
        # A genuinely NEW turn after the reconnect IS delivered.
        _mk_transcript(base, "sess", "sid1", backlog + [
            _user("u4", "d"), _assistant("a4", "AFTER"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a4"]

    async def test_reanchor_preserves_loop_guard_run(self, tmp_path):
        """The re-anchor must NOT reset the loop-guard run — otherwise a session
        that re-registers on every send would never trip the runaway backstop."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u1", "a"), _assistant("a1", "OLD")])
        await _drain(base, state, Recorder())       # baseline
        mark = ts.load_watermark(state, "sess", "conv")
        mark.consecutive_deliveries = 7
        mark.last_delivery_at = 12345.0
        ts.save_watermark(state, mark)
        # Reconnect re-baseline: run must survive.
        await dlv._baseline_watermark("sess", "conv", transcripts_base=base, state_dir=state)
        after = ts.load_watermark(state, "sess", "conv")
        assert after.consecutive_deliveries == 7
        assert after.last_delivery_at == 12345.0

    async def test_reanchor_keeps_session_pin_against_newer_mtime_sibling(self, tmp_path):
        """Reconnect re-anchor must PREFER the pinned session_id, not newest-mtime.
        A frozen sibling transcript re-touched to a newer mtime (the copy-forward
        mirror does this) would otherwise mis-pin the watcher and anchor past — and
        lose — the real session's response."""
        base = tmp_path / "t"; state = tmp_path / "s"
        # Active session sidA (older mtime) with history.
        _mk_transcript(base, "sess", "sidA",
                       [_user("u1", "a"), _assistant("a1", "OLD")], mtime=1000)
        await _drain(base, state, Recorder())       # baseline pins to sidA
        assert ts.load_watermark(state, "sess", "conv").session_id == "sidA"
        # A frozen sibling sidB gets a NEWER mtime (the mirror re-touch).
        _mk_transcript(base, "sess", "sidB",
                       [_user("x1", "z"), _assistant("b1", "SIBLING")], mtime=9000)
        # Reconnect re-baseline: must stay pinned to sidA, NOT jump to sidB.
        await dlv._baseline_watermark("sess", "conv", transcripts_base=base, state_dir=state)
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.session_id == "sidA"            # pin preserved by prefer_session_id
        assert mark.last_delivered_uuid == "a1"     # anchored at sidA's end, not sidB's

    async def test_reanchor_does_not_rewind_on_torn_read(self, tmp_path):
        """Prod 2026-07-18 (conv 019f6cf5): a reconnect re-baseline landed on a
        torn/partial copy-forward read of the SAME pinned file — one missing the
        tail already delivered past — and blindly took that read's last turn as
        the new anchor, rewinding it. The next drain then replayed every turn
        after the rewound anchor, INCLUDING three already-delivered ones, as a
        duplicate burst to the orchestrator. The re-anchor must detect the torn
        read (existing anchor absent from it) and leave the mark untouched."""
        base = tmp_path / "t"; state = tmp_path / "s"
        full = [
            _user("u1", "a"), _assistant("a1", "ONE"),
            _user("u2", "b"), _assistant("a2", "TWO"),
            _user("u3", "c"), _assistant("a3", "THREE"),
        ]
        _mk_transcript(base, "sess", "sid1", full)
        rec = Recorder()
        await _drain(base, state, rec)               # baseline past a3 (forward-only)
        assert rec.delivered == []
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.last_delivered_uuid == "a3"
        # Simulate the mirror caught mid-rewrite: the SAME session_id file now
        # reads back truncated, ending before a3 (and even before a1's line).
        _mk_transcript(base, "sess", "sid1", full[:1])  # only the leading user line
        await dlv._baseline_watermark("sess", "conv", transcripts_base=base, state_dir=state)
        after_torn = ts.load_watermark(state, "sess", "conv")
        assert after_torn.last_delivered_uuid == "a3"   # NOT rewound to "" or a1/a2
        assert after_torn.session_id == "sid1"
        # The mirror finishes catching up: full file is back, plus genuinely new
        # turns. A real drain must deliver only what's after a3 — no replay of
        # a1/a2/a3, and no loss of the new turns either.
        _mk_transcript(base, "sess", "sid1", full + [
            _user("u4", "d"), _assistant("a4", "FOUR"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a4"]

    async def test_empty_turn_skipped_but_advances(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await _drain(base, state, rec)              # baseline past SEED
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", None),   # tool-only -> empty
            _user("u2", "b"), _assistant("a2", "REAL"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a2"]              # empty a1 not posted
        assert ts.load_watermark(state, "sess", "conv").last_delivered_uuid == "a2"

    async def test_blocked_ask_delivered_then_resumes(self, tmp_path):
        """The AskUserQuestion deadlock, end-to-end: a turn that stops on an
        interactive-input tool (stop_reason tool_use, no user line after) must be
        delivered — not left waiting for a tool_result that only a human produces.
        Then it must dedup, and delivery must resume past it once answered.

        NOTE: the answer here (tool_result + continuation) models a HUMAN answering
        the widget at the keyboard. In the orchestrated (no-human) setup this
        watcher fix is a VISIBILITY safety net only — it surfaces the blocked
        question; it does not make the widget answerable over paste+Enter. The
        primary fix is preventing the widget entirely (aidc-claude --disallowedTools
        AskUserQuestion ExitPlanMode), after which the agent asks in plain text."""
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = Recorder()
        await _drain(base, state, rec)                       # baseline past SEED
        assert rec.delivered == []
        # demo blocks on a question — the transcript simply ends on the ask line.
        blocked = seed + [_user("u1", "go"), _ask_line("ask1")]
        _mk_transcript(base, "sess", "sid1", blocked)
        await _drain(base, state, rec)
        assert rec.delivered == ["ask1"]                     # <-- was silently dropped before
        await _drain(base, state, rec)
        assert rec.delivered == ["ask1"]                     # dedup, no re-deliver
        # The answer arrives (tool_result) and demo continues to a normal turn.
        answered = blocked + [
            {"type": "user", "uuid": "tr1", "message": {"role": "user",
             "content": [{"type": "tool_result", "content": "A"}]}},
            _assistant("cont1", "applied A"),
        ]
        _mk_transcript(base, "sess", "sid1", answered)
        await _drain(base, state, rec)
        assert rec.delivered == ["ask1", "cont1"]            # resumes cleanly

    async def test_failed_delivery_dead_lettered_and_not_head_of_line(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        await _drain(base, state, Recorder())       # baseline
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "WILLFAIL"),
        ])

        class AlwaysFail:
            async def __call__(self, turn, attempt):
                return False

        await _drain(base, state, AlwaysFail())
        dl = dead_letters(state)
        assert len(dl) == 1
        assert dl[0]["turn_uuid"] == "a1"
        assert ts.load_watermark(state, "sess", "conv").last_delivered_uuid == "a1"
        # A later turn still delivers (a1 didn't block the line).
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "WILLFAIL"),
            _user("u2", "b"), _assistant("a2", "OK"),
        ])
        rec = Recorder()
        await _drain(base, state, rec)
        assert rec.delivered == ["a2"]

    async def test_newer_sibling_file_does_not_divert_while_pinned(self, tmp_path):
        """The incident: the copy-forward mirror bumps an OTHER file's mtime newer
        than the active one. We must stay pinned to the session we're tracking and
        NOT rotate to (and replay) the sibling — that flap is what hammered the
        webhook. Rotation only happens when our own file is gone (next test)."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [
            _user("u1", "a"), _assistant("a1", "REAL-1"),
            _user("u2", "b"), _assistant("a2", "REAL-2"),
        ], mtime=1000)
        rec = Recorder()
        await _drain(base, state, rec)              # baseline on sid1 (past a1,a2)
        # A different transcript file gets a NEWER mtime (mirror re-touch).
        _mk_transcript(base, "sess", "sidOLD", [
            _user("z1", "x"), _assistant("z1a", "STALE"),
        ], mtime=9999)
        await _drain(base, state, rec)
        assert rec.delivered == []                  # <-- no flap, no replay
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.session_id == "sid1"            # still pinned
        assert mark.last_delivered_uuid == "a2"

    async def test_rotation_forward_baselines_when_pinned_file_gone(self, tmp_path):
        """Genuine rotation = our tracked file is gone. We adopt the new active file
        FORWARD (anchor at its end, deliver nothing from its history), then deliver
        only turns that complete afterward — never replay the new file wholesale."""
        base = tmp_path / "t"; state = tmp_path / "s"
        p1 = _mk_transcript(base, "sess", "sid1", [_user("u1", "a"), _assistant("a1", "OLD")], mtime=1000)
        rec = Recorder()
        await _drain(base, state, rec)              # baseline on sid1
        assert rec.delivered == []
        # sid1 removed; a fresh session file sid2 already has history.
        p1.unlink()
        _mk_transcript(base, "sess", "sid2", [_user("u9", "x"), _assistant("b1", "PRE")], mtime=2000)
        await _drain(base, state, rec)              # forward-baseline onto sid2
        assert rec.delivered == []                  # <-- sid2 history NOT replayed
        assert ts.load_watermark(state, "sess", "conv").session_id == "sid2"
        # A turn that completes after the rotation is delivered.
        _mk_transcript(base, "sess", "sid2", [
            _user("u9", "x"), _assistant("b1", "PRE"),
            _user("u10", "y"), _assistant("b2", "POST"),
        ], mtime=3000)
        await _drain(base, state, rec)
        assert rec.delivered == ["b2"]

    async def test_no_transcript_dir_is_noop(self, tmp_path):
        rec = Recorder()
        await _drain(tmp_path / "missing", tmp_path / "s", rec)
        assert rec.delivered == []

    async def test_torn_read_does_not_replay(self, tmp_path):
        """A half-written copy-forward can momentarily drop the last-delivered uuid
        from the file. That must NOT be read as new content and replay history."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await _drain(base, state, rec)              # baseline past a0
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "NEW"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1"]
        # Torn mirror write: a1 (already delivered) momentarily missing from file.
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1"]              # <-- a0 NOT replayed
        assert ts.load_watermark(state, "sess", "conv").last_delivered_uuid == "a1"

    async def test_stale_pin_recovers_to_newer_session(self, tmp_path):
        """A watcher pinned to a DEAD session — its transcript lingers on disk but
        the resume anchor is gone for good (torn final line / compaction) — must
        NOT torn_read_skip forever when a NEWER session transcript exists. After
        dlv._TORN_READ_RECOVER_POLLS consecutive misses it rotates: forward-baselines
        onto the newest session and resumes delivery there.

        Regression for prod 019f1fde: the demo watcher was welded to the runaway
        session's 34MB transcript (killed mid-write → torn final line → anchor
        unparseable) and stuck in torn_read_skip for 40+ min while the live session
        (a fresh transcript after the container rebuild) went undelivered."""
        base = tmp_path / "t"; state = tmp_path / "s"
        # Session A: baseline, then deliver one turn so the watermark pins to A@a1.
        _mk_transcript(base, "sess", "A",
                       [_user("u0", "seed"), _assistant("a0", "SEED")], mtime=1000)
        rec = Recorder()
        await _drain(base, state, rec)              # baseline on A
        _mk_transcript(base, "sess", "A", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "q"), _assistant("a1", "R"),
        ], mtime=1100)
        await _drain(base, state, rec)
        assert rec.delivered == ["a1"]
        assert ts.load_watermark(state, "sess", "conv").session_id == "A"
        # A dies: its file lingers but the anchor a1 is gone (torn/compacted); a
        # strictly-NEWER session B appears with its own history.
        _mk_transcript(base, "sess", "A",
                       [_user("u0", "seed"), _assistant("a0", "SEED")], mtime=1100)
        _mk_transcript(base, "sess", "B",
                       [_user("v0", "seed"), _assistant("b0", "SEED")], mtime=2000)
        # Below the threshold: keep skipping, stay pinned to A (no premature rotate,
        # so a transient torn read next to an mtime-flapped sibling can't divert us).
        for _ in range(dlv._TORN_READ_RECOVER_POLLS - 1):
            await _drain(base, state, rec)
        assert ts.load_watermark(state, "sess", "conv").session_id == "A"
        assert rec.delivered == ["a1"]
        # The threshold poll: rotate onto B (forward-baseline, no replay of B).
        await _drain(base, state, rec)
        assert ts.load_watermark(state, "sess", "conv").session_id == "B"
        assert rec.delivered == ["a1"]
        # A turn completed on B afterward is delivered — the watcher is live again.
        _mk_transcript(base, "sess", "B", [
            _user("v0", "seed"), _assistant("b0", "SEED"),
            _user("v1", "q"), _assistant("b1", "R2"),
        ], mtime=2100)
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "b1"]

    async def test_a_reply_left_in_a_damaged_transcript_is_still_delivered(
            self, tmp_path, monkeypatch):
        """A pinned transcript can lose the line the watcher resumes from for good (a
        torn final line from a session killed mid-write, a compaction). Replies it
        produced after the last delivery must still go out: skipping straight to the
        newer session lost them, and nothing else would ever send them."""
        monkeypatch.setattr(ts, "now_iso", lambda: "2026-09-17T04:00:00Z")
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "A", [
            _ts(_user("u0", "seed"), "2026-09-17T03:59:00.000Z"),
            _ts(_assistant("a0", "SEED"), "2026-09-17T03:59:01.000Z"),
        ], mtime=1000)
        rec = Recorder()
        await _drain(base, state, rec)                 # baseline on A at 04:00:00
        assert rec.delivered == []

        # A answers, loses its anchor line to a torn write, and Claude moves to B.
        _mk_transcript(base, "sess", "A", [
            _ts(_user("u0", "seed"), "2026-09-17T03:59:00.000Z"),
            _ts(_user("u1", "q"), "2026-09-17T04:01:00.000Z"),
            _ts(_assistant("a1", "STRANDED"), "2026-09-17T04:01:02.000Z"),
        ], mtime=1100)
        _mk_transcript(base, "sess", "B", [
            _ts(_user("v0", "later"), "2026-09-17T04:05:00.000Z"),
        ], mtime=2000)
        for _ in range(dlv._TORN_READ_RECOVER_POLLS):
            await _drain(base, state, rec)
        await _drain(base, state, rec)

        assert rec.delivered == ["a1"]
        assert ts.load_watermark(state, "sess", "conv").session_id == "A"

        # Once A holds nothing new, the pin follows B (B has the newer content).
        _mk_transcript(base, "sess", "B", [
            _ts(_user("v0", "later"), "2026-09-17T04:05:00.000Z"),
            _ts(_assistant("b1", "NEW"), "2026-09-17T04:05:01.000Z"),
        ], mtime=2100)
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 2):
            await _drain(base, state, rec)
        assert ts.load_watermark(state, "sess", "conv").session_id == "B"
        # B's own reply, written after this conversation connected, follows (MCP-35).
        assert rec.delivered == ["a1", "b1"]

    async def test_a_damaged_transcript_is_recovered_with_no_newer_session(
            self, tmp_path, monkeypatch):
        """A compaction can lose the resume line with no new session at all. Gating the
        recovery on a newer file (as first built) wedged the watcher for good in that
        case: replies on disk, watermark frozen, nothing said."""
        monkeypatch.setattr(ts, "now_iso", lambda: "2026-09-17T04:00:00Z")
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "A", [
            _ts(_user("u0", "seed"), "2026-09-17T03:59:00.000Z"),
            _ts(_assistant("a0", "SEED"), "2026-09-17T03:59:01.000Z"),
        ])
        rec = Recorder()
        await _drain(base, state, rec)                 # baseline at 04:00:00
        # The file is compacted: the anchor line is gone, a later reply is not.
        _mk_transcript(base, "sess", "A", [
            _ts(_user("u1", "q"), "2026-09-17T04:01:00.000Z"),
            _ts(_assistant("a1", "STRANDED"), "2026-09-17T04:01:02.000Z"),
        ])
        for _ in range(dlv._TORN_READ_RECOVER_POLLS + 1):
            await _drain(base, state, rec)

        assert rec.delivered == ["a1"]

    async def test_a_move_to_another_transcript_keeps_the_loop_guard_run(
            self, tmp_path, monkeypatch):
        """The loop guard resets only on a genuinely idle gap: a runaway that restarts
        Claude must not clear its own backstop by rotating the transcript."""
        monkeypatch.setattr(ts, "now_iso", lambda: "2026-07-04T04:00:02Z")
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "guard", "c"
        ss.consumed_idle_counts.pop((sess, conv), None)
        _mk_transcript(base, sess, "old", [
            _ts(_user("u1", "hi"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a1", "OLD"), "2026-07-04T04:00:01.000Z"),
        ])
        rec = Recorder()
        await _drain(base, state, rec, sess, conv)
        mark = ts.load_watermark(state, sess, conv)
        mark.consecutive_deliveries = 7
        mark.last_delivery_at = time.time()   # recent: not the idle gap that does reset
        ts.save_watermark(state, mark)
        ts.record_sent_prompt(state, sess, "go")   # the runaway's prompts are the orchestrator's
        _mk_transcript(base, sess, "new", [
            _ts(_user("u2", "go"), "2026-07-04T18:00:00.000Z"),
            _ts(_assistant("b1", "NEW"), "2026-07-04T18:00:01.000Z"),
        ])
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 1):
            await _drain(base, state, rec, sess, conv)

        moved = ts.load_watermark(state, sess, conv)
        assert moved.session_id == "new"
        assert moved.consecutive_deliveries == 8   # the run continued through the move

    async def test_a_damaged_transcript_with_nothing_left_is_not_replayed(
            self, tmp_path, monkeypatch):
        """The same recovery must not re-deliver what already went out: the turn is in
        the ledger, so the watcher moves on to the newer session instead."""
        monkeypatch.setattr(ts, "now_iso", lambda: "2026-09-17T04:00:00Z")
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "A", [
            _ts(_user("u0", "seed"), "2026-09-17T03:59:00.000Z"),
            _ts(_assistant("a0", "SEED"), "2026-09-17T03:59:01.000Z"),
        ], mtime=1000)
        rec = Recorder()
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "A", [
            _ts(_user("u0", "seed"), "2026-09-17T03:59:00.000Z"),
            _ts(_assistant("a0", "SEED"), "2026-09-17T03:59:01.000Z"),
            _ts(_user("u1", "q"), "2026-09-17T04:01:00.000Z"),
            _ts(_assistant("a1", "DELIVERED"), "2026-09-17T04:01:02.000Z"),
        ], mtime=1100)
        await _drain(base, state, rec)
        assert rec.delivered == ["a1"]

        # Now A loses its anchor, with nothing undelivered left in it.
        _mk_transcript(base, "sess", "A", [
            _ts(_user("u0", "seed"), "2026-09-17T03:59:00.000Z"),
            _ts(_user("u1", "q"), "2026-09-17T04:01:00.000Z"),
            _ts(_assistant("a1", "DELIVERED"), "2026-09-17T04:01:02.000Z"),
        ], mtime=1200)
        _mk_transcript(base, "sess", "B", [
            _ts(_user("v0", "later"), "2026-09-17T04:05:00.000Z"),
        ], mtime=2000)
        for _ in range(dlv._TORN_READ_RECOVER_POLLS + 1):
            await _drain(base, state, rec)

        assert rec.delivered == ["a1"]                 # not sent twice
        assert ts.load_watermark(state, "sess", "conv").session_id == "B"

    async def test_absorbed_terminal_recovers_no_wedge_no_replay(self, tmp_path):
        """If settle fires early and we deliver a partial group, a later append
        absorbs that end_turn into a bigger coalesced group. Line-anchored resume
        must still progress: deliver the continuation, never wedge, never replay."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        await dlv._baseline_watermark("sess", "conv", transcripts_base=base, state_dir=state)
        rec = Recorder()
        # Premature: only the first segment exists when we deliver (settle off).
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "go"), _assistant("a1", "FIRST"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1"]
        # Claude continues the SAME prompt -> a1 absorbed into a1+a2 group (terminal a2).
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "go"), _assistant("a1", "FIRST"), _assistant("a2", "SECOND"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "a2"]        # continuation delivered, no replay
        # A brand-new prompt later still flows (not wedged on the vanished terminal).
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "go"), _assistant("a1", "FIRST"), _assistant("a2", "SECOND"),
            _user("u2", "again"), _assistant("a3", "THIRD"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "a2", "a3"]

    async def test_settle_defers_delivery_until_transcript_quiet(self, tmp_path):
        """With a settle window, a turn is delivered only after the transcript has
        stopped growing for settle_seconds — so a still-streaming burst coalesces."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        await dlv._baseline_watermark("sess", "conv", transcripts_base=base, state_dir=state)
        clock = [100.0]
        rec = Recorder()

        async def drain():
            await dlv._drain_transcript_once("sess", "conv", "http://cb", transcripts_base=base,
                                         state_dir=state, post_fn=rec, sleep_fn=_nosleep,
                                         settle_seconds=4.0, now_fn=lambda: clock[0])

        # First the empty end_turn lands...
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("empty", None),
        ])
        await drain()                               # grew -> records size, waits
        assert rec.delivered == []
        clock[0] = 103.0                            # 3s later, still <4s
        await drain()
        assert rec.delivered == []
        # ...then Claude continues with the real answer (file grows again -> resets).
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("empty", None), _assistant("real", "ANSWER"),
        ])
        clock[0] = 104.0
        await drain()                               # grew again -> reset settle, wait
        assert rec.delivered == []
        clock[0] = 109.0                            # now quiet for 5s >= 4s
        await drain()
        # One coalesced delivery for the whole exchange (terminal uuid = the real one).
        assert rec.delivered == ["real"]


# --- cbk.post_turn instrumentation (MCP-19; the original "logs why" contract) ----

class TestPostTurnInstrumentation:
    async def _events_for(self, post_side_effect):
        logged = []
        with (
            patch("httpx.AsyncClient", return_value=_http_client(post_side_effect)),
            patch("aidc_mcp.auth.load_token", return_value="tok"),
            log_event_patched(side_effect=lambda k, **f: logged.append((k, f))),
        ):
            ok = await cbk.post_turn("http://cb", "conv", ts.Turn("a1", "hi"), attempt=0, session="demo")
        return ok, logged

    async def test_payload_carries_session_name(self):
        """The callback body must name WHICH session finished the turn.

        The orchestrator gates session_send on a per-session BUSY marker (set when
        its own send is accepted) and clears it on this callback — without the
        session name a multi-session conversation cannot tell whose reply arrived,
        and the wrong session would be released.
        """
        captured = {}

        async def ok_post(url, **kw):
            captured.update(kw.get("json") or {})
            return MagicMock(is_success=True, status_code=202, text="")

        with (
            patch("httpx.AsyncClient", return_value=_http_client(ok_post)),
            patch("aidc_mcp.auth.load_token", return_value="tok"),
            log_event_patched(),
        ):
            ok = await cbk.post_turn("http://cb", "conv", ts.Turn("a1", "hi"),
                                  attempt=0, session="demo")

        assert ok is True
        assert captured["session"] == "demo"
        # the existing contract fields are unchanged
        assert captured["content"] == "hi"
        assert captured["source"] == "agent_watch"

    async def test_payload_carries_prompt_origin(self):
        """Whose prompt the turn answers travels as its own field, so the
        orchestrator can render a terminal-typed exchange differently later
        without parsing the content framing."""
        captured = {}

        async def ok_post(url, **kw):
            captured.update(kw.get("json") or {})
            return MagicMock(is_success=True, status_code=202, text="")

        with (
            patch("httpx.AsyncClient", return_value=_http_client(ok_post)),
            patch("aidc_mcp.auth.load_token", return_value="tok"),
            log_event_patched(),
        ):
            await cbk.post_turn("http://cb", "conv",
                             ts.Turn("a1", "hi", prompt_origin="terminal"),
                             attempt=0, session="demo")
        assert captured["prompt_origin"] == "terminal"
        assert "sent_by" not in captured

    async def test_payload_says_who_a_persons_prompt_came_from(self):
        captured = {}

        async def ok_post(url, **kw):
            captured.update(kw.get("json") or {})
            return MagicMock(is_success=True, status_code=202, text="")

        with (
            patch("httpx.AsyncClient", return_value=_http_client(ok_post)),
            patch("aidc_mcp.auth.load_token", return_value="tok"),
            log_event_patched(),
        ):
            await cbk.post_turn("http://cb", "conv",
                             ts.Turn("a1", "hi", prompt_origin="person", sent_by="u-1"),
                             attempt=0, session="demo")
        assert (captured["prompt_origin"], captured["sent_by"]) == ("person", "u-1")

    async def test_failed_post_logs_type_and_nonempty_repr(self):
        async def boom(*a, **kw):
            raise _EmptyStrError()

        ok, logged = await self._events_for(boom)
        assert ok is False
        f = next(fields for k, fields in logged if k == "transcript_callback_failed")
        assert f["error_type"] == "_EmptyStrError"
        assert f["error"]  # repr is non-empty even though str(exc) == ""

    async def test_non_2xx_logs_http_error(self):
        async def bad(*a, **kw):
            return MagicMock(is_success=False, status_code=502, text="upstream down")

        ok, logged = await self._events_for(bad)
        assert ok is False           # 5xx is transient -> retryable, returns False
        f = next(fields for k, fields in logged if k == "transcript_callback_http_error")
        assert f["status"] == 502 and "upstream down" in f["body"]
        assert f["retryable"] is True

    async def test_404_raises_permanent_and_is_marked_non_retryable(self):
        """404 conversation-gone is permanent: cbk.post_turn raises rather than
        returning False, so the retry loop stops instead of hammering."""
        async def gone(*a, **kw):
            return MagicMock(is_success=False, status_code=404,
                             text='{"detail":"conversation not found"}')

        logged = []
        with (
            patch("httpx.AsyncClient", return_value=_http_client(gone)),
            patch("aidc_mcp.auth.load_token", return_value="tok"),
            log_event_patched(side_effect=lambda k, **f: logged.append((k, f))),
        ):
            try:
                await cbk.post_turn("http://cb", "conv", ts.Turn("a1", "hi"), attempt=0, session="demo")
                raised = False
            except cbk._PermanentDeliveryError as exc:
                raised = True
                assert exc.status == 404
        assert raised
        f = next(fields for k, fields in logged if k == "transcript_callback_http_error")
        assert f["status"] == 404 and f["retryable"] is False

    async def test_429_is_retryable(self):
        """Rate-limit (429) is transient — returns False (retry), does not raise."""
        async def throttled(*a, **kw):
            return MagicMock(is_success=False, status_code=429, text="slow down")

        ok, logged = await self._events_for(throttled)
        assert ok is False
        f = next(fields for k, fields in logged if k == "transcript_callback_http_error")
        assert f["retryable"] is True

    async def test_success_logs_ok(self):
        async def good(*a, **kw):
            return MagicMock(is_success=True, status_code=200, text="")

        ok, logged = await self._events_for(good)
        assert ok is True
        kinds = [k for k, _ in logged]
        assert "transcript_callback_attempt" in kinds and "transcript_callback_ok" in kinds


# --- loop guard (prod incident 2026-07-03: orchestrator<->session runaway) ----
# A runaway where the orchestrator (the orchestrator) and a session answer each other forever
# has no natural end, so the guard caps an unbroken run of deliveries; only a long
# idle gap resets it, so a slow runaway still trips. The run is durable so a short MCP
# restart stays latched. It counts only replies to the orchestrator's own prompts: a
# prompt typed at the terminal (or sent for a person) puts a human in the loop, which
# a runaway never has, and resets the run. 2026-10-08: counting every delivery dropped
# The orchestrator's reply to the 11th of Pace's prompts that morning, the 21st delivery
# counting the task notifications between them.

class TestLoopGuard:
    async def _drain_at(self, base, state, rec, wall):
        await dlv._drain_transcript_once(
            "sess", "conv", "http://cb", transcripts_base=base, state_dir=state,
            post_fn=rec, sleep_fn=_nosleep, wall_now_fn=lambda: wall,
        )

    def _turns(self, n, state=None):
        """seed + n completed user->assistant turns (terminal uuids a1..aN). With
        ``state``, each prompt not yet on record is recorded as the orchestrator's
        send, as session_send does: the runaway these tests describe is the
        orchestrator's prompts and the session's replies."""
        objs = [_user("u0", "seed"), _assistant("a0", "SEED")]
        for i in range(1, n + 1):
            objs += [_user(f"u{i}", f"q{i}"), _assistant(f"a{i}", f"r{i}")]
        if state is not None:
            recorded = self._recorded.setdefault(str(state), set())
            for i in range(1, n + 1):
                if i not in recorded:
                    ts.record_sent_prompt(state, "sess", f"q{i}")
                    recorded.add(i)
        return objs

    @pytest.fixture(autouse=True)
    def _fresh_record_tracking(self):
        self._recorded = {}

    async def test_rapid_burst_trips(self, tmp_path):
        """Rapid-fire deliveries (constant clock, no idle gap) stop at the cap; the
        overflow is dead-lettered, not POSTed, watermark advances."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        overflow = 5
        _mk_transcript(base, "sess", "sid1", self._turns(dlv._LOOP_GUARD_MAX_CONSECUTIVE + overflow, state))
        await self._drain_at(base, state, rec, wall=1000.0)          # constant clock -> one run
        assert rec.delivered == [f"a{i}" for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1)]
        assert len(dead_letters(state)) == overflow
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.last_delivered_uuid == f"a{dlv._LOOP_GUARD_MAX_CONSECUTIVE + overflow}"
        assert mark.consecutive_deliveries == dlv._LOOP_GUARD_MAX_CONSECUTIVE + overflow

    async def test_slow_deliveries_still_trip(self, tmp_path):
        """Regression for the 019f1fde dodge: deliveries spaced far beyond the old
        45s rate threshold (context-bloated turns) but within the idle reset STILL
        trip. Timing is not the signal — an unbroken run of deliveries is. The old
        rate-based guard reset on each of these gaps and never fired."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        wall = 1000.0
        overflow = 3
        # One new turn per pass, each spaced a quarter of the idle reset apart:
        # far slower than the old fast gap (would have reset every time), but not
        # idle, so the run accumulates and trips.
        slow_gap = dlv._LOOP_GUARD_IDLE_RESET_S / 4
        for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE + overflow + 1):
            _mk_transcript(base, "sess", "sid1", self._turns(i, state))     # one new turn per pass
            wall += slow_gap
            await self._drain_at(base, state, rec, wall=wall)
        assert rec.delivered == [f"a{i}" for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1)]
        assert len(dead_letters(state)) == overflow

    async def test_long_idle_resets_the_run(self, tmp_path):
        """A genuinely idle gap (orchestrator stopped driving, longer than any
        single turn) resets the run, so a session that goes quiet and later resumes
        is not latched and keeps delivering — the reset a slow runaway can't reach
        because its turns, though slow, never idle that long."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        wall = 1000.0
        # Deliver right up to the cap (not over), rapid.
        for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1):
            _mk_transcript(base, "sess", "sid1", self._turns(i, state))
            wall += 1.0
            await self._drain_at(base, state, rec, wall=wall)
        assert len(rec.delivered) == dlv._LOOP_GUARD_MAX_CONSECUTIVE
        assert dead_letters(state) == []                  # at cap, not over
        # A long idle, then one more turn: the idle resets the run, so the turn
        # delivers instead of tripping (it would trip without the reset).
        _mk_transcript(base, "sess", "sid1", self._turns(dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1, state))
        wall += dlv._LOOP_GUARD_IDLE_RESET_S + 1
        await self._drain_at(base, state, rec, wall=wall)
        assert rec.delivered[-1] == f"a{dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1}"
        assert dead_letters(state) == []

    async def test_empty_turns_do_not_count(self, tmp_path):
        """Empty (tool-only) turns are not deliveries and must not advance the
        run — otherwise a normal empty-then-real burst would false-trip."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        # MAX real turns, each PRECEDED by an empty tool-only turn, all rapid-fire.
        # If empties counted, 2*MAX would trip mid-way; they don't, so all MAX
        # reals deliver.
        objs = [_user("u0", "seed"), _assistant("a0", "SEED")]
        for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1):
            objs += [_user(f"ue{i}", "x"), _assistant(f"e{i}", None)]   # empty
            objs += [_user(f"ur{i}", "y"), _assistant(f"a{i}", f"r{i}")]  # real
            ts.record_sent_prompt(state, "sess", "x")                     # the orchestrator's
            ts.record_sent_prompt(state, "sess", "y")
        _mk_transcript(base, "sess", "sid1", objs)
        await self._drain_at(base, state, rec, wall=1000.0)
        assert rec.delivered == [f"a{i}" for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1)]
        assert dead_letters(state) == []

    async def test_short_restart_stays_latched(self, tmp_path):
        """The run is durable, so an MCP restart shorter than the idle reset (mark
        reloaded from disk) keeps the guard latched — no silent resume."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        _mk_transcript(base, "sess", "sid1", self._turns(dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1, state))
        await self._drain_at(base, state, rec, wall=1000.0)          # trips on the overflow
        assert len(rec.delivered) == dlv._LOOP_GUARD_MAX_CONSECUTIVE
        # "Restart": fresh Recorder + one more turn, gap < idle reset. The persisted
        # run is already past the cap, so the new turn is dropped — no resume.
        rec2 = Recorder()
        _mk_transcript(base, "sess", "sid1", self._turns(dlv._LOOP_GUARD_MAX_CONSECUTIVE + 2, state))
        await self._drain_at(base, state, rec2, wall=1001.0)         # 1s later, < idle reset
        assert rec2.delivered == []

    @staticmethod
    def _notified(uuid, n):
        """A task notification and Claude's reply to it: a turn no one prompted."""
        return [_user(f"n{uuid}", f"<task-notification>\n<task-id>t{n}</task-id>\n</task-notification>"),
                _assistant(uuid, f"noted {n}")]

    async def test_a_morning_at_the_terminal_never_trips(self, tmp_path):
        """2026-10-08 at the orchestrator: prompts typed at the terminal, each with task
        notifications answered between them, and no orchestrator prompt at all. Every
        reply is delivered, well past the cap, with nothing dead-lettered."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        objs = [_user("u0", "seed"), _assistant("a0", "SEED")]
        want = []
        for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE + 1):
            objs += [_user(f"u{i}", f"typed {i}"), _assistant(f"a{i}", f"r{i}")]
            objs += self._notified(f"c{i}", i)
            want += [f"a{i}", f"c{i}"]
        _mk_transcript(base, "sess", "sid1", objs)
        await self._drain_at(base, state, rec, wall=1000.0)          # constant clock: one run
        assert rec.delivered == want
        assert dead_letters(state) == []
        assert ts.load_watermark(state, "sess", "conv").consecutive_deliveries == 0

    async def test_a_typed_prompt_resets_an_orchestrator_run(self, tmp_path):
        """A person typing at the terminal in the middle of an orchestrator-driven run
        ends it: the orchestrator's prompts after it start a new run, so the two
        halves together deliver more than the cap without tripping."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        half = dlv._LOOP_GUARD_MAX_CONSECUTIVE - 2
        objs = [_user("u0", "seed"), _assistant("a0", "SEED")]
        for i in range(1, half + 1):
            objs += [_user(f"u{i}", f"orch {i}"), _assistant(f"a{i}", f"r{i}")]
            ts.record_sent_prompt(state, "sess", f"orch {i}")
        objs += [_user("uh", "a person typed this"), _assistant("ah", "answered")]
        for i in range(half + 1, 2 * half + 1):
            objs += [_user(f"u{i}", f"orch {i}"), _assistant(f"a{i}", f"r{i}")]
            ts.record_sent_prompt(state, "sess", f"orch {i}")
        _mk_transcript(base, "sess", "sid1", objs)
        await self._drain_at(base, state, rec, wall=1000.0)
        assert len(rec.delivered) == 2 * half + 1
        assert dead_letters(state) == []
        assert ts.load_watermark(state, "sess", "conv").consecutive_deliveries == half

    async def test_a_prompt_sent_for_a_person_resets_the_run_too(self, tmp_path):
        """A prompt the orchestrator relays for a named person (session_send's
        sent_by) is a human's, like one typed at the terminal: it ends the run."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        half = dlv._LOOP_GUARD_MAX_CONSECUTIVE - 2
        objs = [_user("u0", "seed"), _assistant("a0", "SEED")]
        for i in range(1, half + 1):
            objs += [_user(f"u{i}", f"orch {i}"), _assistant(f"a{i}", f"r{i}")]
            ts.record_sent_prompt(state, "sess", f"orch {i}")
        objs += [_user("up", "from a person"), _assistant("ap", "answered")]
        ts.record_sent_prompt(state, "sess", "from a person", sent_by="u-1")
        for i in range(half + 1, 2 * half + 1):
            objs += [_user(f"u{i}", f"orch {i}"), _assistant(f"a{i}", f"r{i}")]
            ts.record_sent_prompt(state, "sess", f"orch {i}")
        _mk_transcript(base, "sess", "sid1", objs)
        await self._drain_at(base, state, rec, wall=1000.0)
        assert len(rec.delivered) == 2 * half + 1
        assert dead_letters(state) == []

    async def test_a_runaway_misread_as_typed_still_hits_the_backstop(self, tmp_path):
        """Origin rests on matching each prompt to the send record. If that match
        fails (a record write that failed, an expired entry, a paste Claude Code wrote
        differently), a runaway's prompts read as typed at the terminal and never trip
        the cap; the backstop counts every delivery and stops it anyway."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        overflow = 3
        _mk_transcript(base, "sess", "sid1", self._turns(dlv._LOOP_GUARD_BACKSTOP + overflow))  # no record
        await self._drain_at(base, state, rec, wall=1000.0)
        assert len(rec.delivered) == dlv._LOOP_GUARD_BACKSTOP
        assert len(dead_letters(state)) == overflow
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.consecutive_deliveries == 0                       # read as typed
        assert mark.deliveries_since_idle == dlv._LOOP_GUARD_BACKSTOP + overflow

    async def test_an_idle_gap_resets_the_backstop_too(self, tmp_path):
        """A person who pauses for longer than the idle reset starts over on the
        backstop as well, so a long day at the terminal with breaks never reaches it."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        n = dlv._LOOP_GUARD_BACKSTOP
        _mk_transcript(base, "sess", "sid1", self._turns(n))
        await self._drain_at(base, state, rec, wall=1000.0)          # right at the backstop
        _mk_transcript(base, "sess", "sid1", self._turns(n + 1))
        await self._drain_at(base, state, rec, wall=1000.0 + dlv._LOOP_GUARD_IDLE_RESET_S + 1)
        assert len(rec.delivered) == n + 1
        assert dead_letters(state) == []
        assert ts.load_watermark(state, "sess", "conv").deliveries_since_idle == 1

    async def test_the_orchestrators_continuations_still_count(self, tmp_path):
        """A turn no one prompted takes the origin of the prompt before it, so task
        notifications answered inside an orchestrator-driven run count toward the cap
        like the replies around them: the runaway cannot hide in them."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await self._drain_at(base, state, rec, wall=1000.0)          # baseline
        objs = [_user("u0", "seed"), _assistant("a0", "SEED")]
        for i in range(1, dlv._LOOP_GUARD_MAX_CONSECUTIVE // 2 + 2):
            objs += [_user(f"u{i}", f"orch {i}"), _assistant(f"a{i}", f"r{i}")]
            ts.record_sent_prompt(state, "sess", f"orch {i}")
            objs += self._notified(f"c{i}", i)
        _mk_transcript(base, "sess", "sid1", objs)
        await self._drain_at(base, state, rec, wall=1000.0)
        assert len(rec.delivered) == dlv._LOOP_GUARD_MAX_CONSECUTIVE
        assert dead_letters(state) != []

    async def test_old_watermark_without_new_fields_loads(self, tmp_path):
        """A watermark written before the loop-guard fields existed (missing
        consecutive_deliveries / last_delivery_at) loads with zero defaults, no
        crash — existing prod watermark files must not KeyError after deploy."""
        state = tmp_path / "s"; state.mkdir()
        p = state / "sess__conv.json"   # a 1.x watermark file, read in on upgrade
        p.write_text(json.dumps({
            "session": "sess", "conversation_id": "conv", "session_id": "sid1",
            "byte_offset": 100, "last_delivered_uuid": "a1", "updated_at": "x",
        }), encoding="utf-8")
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.consecutive_deliveries == 0
        assert mark.deliveries_since_idle == 0
        assert mark.last_delivery_at == 0.0
        assert mark.last_delivered_uuid == "a1"     # existing fields still load

    async def test_pre_rename_watermark_maps_fast_consecutive(self, tmp_path):
        """Back-compat: a watermark written by the previous (rate-based) build
        stored the run as ``fast_consecutive``. It must map onto the renamed
        ``consecutive_deliveries`` so a deploy mid-incident doesn't silently reset
        a latched run and let another cap's worth of echoes through."""
        state = tmp_path / "s"; state.mkdir()
        p = state / "sess__conv.json"   # a 1.x watermark file, read in on upgrade
        p.write_text(json.dumps({
            "session": "sess", "conversation_id": "conv", "session_id": "sid1",
            "byte_offset": 100, "last_delivered_uuid": "a1",
            "fast_consecutive": 17, "last_delivery_at": 1234.5, "updated_at": "x",
        }), encoding="utf-8")
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.consecutive_deliveries == 17
        assert mark.last_delivery_at == 1234.5


# --- stale-pin rotation follow (prod 019f1fde: pin welded to a dead session) ---

def _ts(o, timestamp):
    o["timestamp"] = timestamp
    return o


class TestStalePinRotation:
    """The pin selects the pinned transcript while it EXISTS, and Claude never
    deletes a rotated-away transcript — so a watcher can weld itself to a fully
    consumed, frozen session and deliver nothing forever. The watcher must follow
    a genuine rotation forward, WITHOUT false-firing on the copy-forward mirror's
    mtime churn."""

    @pytest.fixture(autouse=True)
    def clock(self, monkeypatch):
        """The watermark stamps its saves and baselines with the wall clock; these
        stories are set in the past, so the clock reads just after their first lines."""
        now = {"iso": "2026-07-04T04:00:02Z"}
        monkeypatch.setattr(ts, "now_iso", lambda: now["iso"])
        return now

    async def _drain_rot(self, base, state, rec, sess, conv):
        await dlv._drain_transcript_once(sess, conv, "http://cb", transcripts_base=base,
                                     state_dir=state, post_fn=rec, sleep_fn=_nosleep)

    async def test_follows_rotation_when_pinned_fully_consumed(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "rot", "c"
        ss.consumed_idle_counts.pop((sess, conv), None)
        # OLD session, fully consumed. First watch baselines onto it (only file).
        _mk_transcript(base, sess, "old", [
            _ts(_user("u1", "hi"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a1", "OLD"), "2026-07-04T04:00:01.000Z"),
        ])
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)
        assert ts.load_watermark(state, sess, conv).session_id == "old"
        assert rec.delivered == []                    # forward-only baseline, no replay

        # Claude rotates: a NEW session file appears with strictly-newer content.
        _mk_transcript(base, sess, "new", [
            _ts(_user("u2", "go"), "2026-07-04T18:00:00.000Z"),
            _ts(_assistant("a2", "NEW"), "2026-07-04T18:00:01.000Z"),
        ])
        # Gated: no rotation before the sustained-poll threshold.
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS - 1):
            await self._drain_rot(base, state, rec, sess, conv)
        assert ts.load_watermark(state, sess, conv).session_id == "old"
        # One more poll trips it — rotate forward onto "new".
        await self._drain_rot(base, state, rec, sess, conv)
        assert ts.load_watermark(state, sess, conv).session_id == "new"

        # Rotation forward-baselines (no replay of "new"'s history); a turn AFTER delivers.
        _mk_transcript(base, sess, "new", [
            _ts(_user("u2", "go"), "2026-07-04T18:00:00.000Z"),
            _ts(_assistant("a2", "NEW"), "2026-07-04T18:00:01.000Z"),
            _ts(_user("u3", "more"), "2026-07-04T18:05:00.000Z"),
            _ts(_assistant("a3", "FRESH"), "2026-07-04T18:05:01.000Z"),
        ])
        await self._drain_rot(base, state, rec, sess, conv)
        assert "a3" in rec.delivered

    async def test_follows_rotation_with_trailing_non_turn_tail(self, tmp_path):
        """Real prod shape (demo 1b968f61): the pinned session's tail holds a bare
        user line AFTER the last delivered turn — so `suffix` is non-empty yet there
        are NO deliverable turns. Rotation must still follow (gate is 'no new turns',
        not 'empty suffix' — the bug the first fix shipped with)."""
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "tail", "c"
        ss.consumed_idle_counts.pop((sess, conv), None)
        _mk_transcript(base, sess, "old", [
            _ts(_user("u1", "hi"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a1", "OLD"), "2026-07-04T04:00:01.000Z"),
            _ts(_user("u2", "leftover prompt, never answered"), "2026-07-04T04:00:02.000Z"),
        ])
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)   # baseline anchors on a1
        mark = ts.load_watermark(state, sess, conv)
        assert mark.session_id == "old" and mark.last_delivered_uuid == "a1"
        # A strictly-newer session appears (the real rotation).
        _mk_transcript(base, sess, "new", [
            _ts(_user("u3", "go"), "2026-07-04T18:00:00.000Z"),
            _ts(_assistant("a2", "NEW"), "2026-07-04T18:00:01.000Z"),
        ])
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS):
            await self._drain_rot(base, state, rec, sess, conv)
        assert ts.load_watermark(state, sess, conv).session_id == "new"

    async def test_does_not_rotate_on_mtime_flap(self, tmp_path):
        """A frozen sibling re-touched to a NEWER mtime (the mirror flap the pin was
        added to survive) must NOT trigger rotation — content timestamps decide."""
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "flap", "c"
        ss.consumed_idle_counts.pop((sess, conv), None)
        # Active (pinned) session has the NEWEST content, older mtime.
        _mk_transcript(base, sess, "active", [
            _ts(_user("u1", "hi"), "2026-07-04T18:00:00.000Z"),
            _ts(_assistant("a1", "ACTIVE"), "2026-07-04T18:00:01.000Z"),
        ], mtime=1000)
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)
        assert ts.load_watermark(state, sess, conv).session_id == "active"
        # A frozen OLD sibling, re-touched to a much NEWER mtime but OLDER content.
        _mk_transcript(base, sess, "old", [
            _ts(_user("u0", "old"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a0", "OLD"), "2026-07-04T04:00:01.000Z"),
        ], mtime=99999)
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 2):
            await self._drain_rot(base, state, rec, sess, conv)
        assert ts.load_watermark(state, sess, conv).session_id == "active"  # no flap rotation

    async def test_rotation_delivers_each_turn_exactly_once(self, tmp_path):
        """A turn the new session completed after the old one's last activity, before
        the watcher moved over (b1), is new work and is delivered; so is each later
        turn. Each exactly once: guard the count, not just membership, since a
        re-delivery would still satisfy `x in delivered`. (Until the joint test of
        2026-09-17 this asserted b1 was never delivered: anchoring at the new file's
        end lost the reply to the first prompt after a Claude restart.)"""
        from collections import Counter
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "rot1", "c"
        ss.consumed_idle_counts.pop((sess, conv), None)
        _mk_transcript(base, sess, "old", [
            _ts(_user("u1", "hi"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a1", "OLD"), "2026-07-04T04:00:01.000Z"),
        ])
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)          # baseline onto "old"
        # Claude rotates to a NEW session that already has one completed turn.
        new_objs = [_ts(_user("u2", "go"), "2026-07-04T18:00:00.000Z"),
                    _ts(_assistant("b1", "AT-ROTATION"), "2026-07-04T18:00:01.000Z")]
        _mk_transcript(base, sess, "new", new_objs)
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 1):
            await self._drain_rot(base, state, rec, sess, conv)
        assert ts.load_watermark(state, sess, conv).session_id == "new"
        # Then three fresh turns arrive on "new".
        for i in range(2, 5):
            new_objs += [_ts(_user(f"u{i}", "more"), f"2026-07-04T18:0{i}:00.000Z"),
                         _ts(_assistant(f"b{i}", f"FRESH{i}"), f"2026-07-04T18:0{i}:01.000Z")]
            _mk_transcript(base, sess, "new", new_objs)
            for _ in range(2):
                await self._drain_rot(base, state, rec, sess, conv)
        assert Counter(rec.delivered) == Counter(["b1", "b2", "b3", "b4"])
        assert "a1" not in rec.delivered

    async def test_new_transcript_history_from_before_the_move_is_not_replayed(self, tmp_path):
        """A new transcript can carry lines older than the old one's last activity
        (history a resumed session brings along). Those were seen; only what came
        after is delivered."""
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "hist", "c"
        ss.consumed_idle_counts.pop((sess, conv), None)
        _mk_transcript(base, sess, "old", [
            _ts(_user("u1", "hi"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a1", "OLD"), "2026-07-04T04:00:01.000Z"),
        ])
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)
        _mk_transcript(base, sess, "new", [
            _ts(_user("h1", "hi"), "2026-07-04T03:59:00.000Z"),
            _ts(_assistant("h2", "COPIED"), "2026-07-04T04:00:01.000Z"),
            _ts(_user("u2", "after the restart"), "2026-07-04T18:00:00.000Z"),
            _ts(_assistant("b1", "NEW"), "2026-07-04T18:00:01.000Z"),
        ])
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 2):
            await self._drain_rot(base, state, rec, sess, conv)
        assert rec.delivered == ["b1"]

    async def test_a_rewatch_is_never_caught_up_with_history_from_before_it(
            self, tmp_path, clock, monkeypatch):
        """Review rev-20260917T062841Z-0930096f: with no watcher open, Claude restarts
        into a new transcript and works there; the conversation then watches again,
        re-anchoring on the old file. Moving onto the new file must not deliver the work
        done before the re-watch (MCP-17), only what comes after."""
        logged = []
        patch_log_event(monkeypatch, lambda kind, **f: logged.append((kind, f)))
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "rewatch", "c"
        ss.consumed_idle_counts.pop((sess, conv), None)
        _mk_transcript(base, sess, "old", [
            _ts(_user("u1", "hi"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a1", "OLD"), "2026-07-04T04:00:01.000Z"),
        ])
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)
        new_objs = [_ts(_user("u2", "while nobody watched"), "2026-07-04T05:00:00.000Z"),
                    _ts(_assistant("b1", "UNWATCHED"), "2026-07-04T05:00:01.000Z")]
        _mk_transcript(base, sess, "new", new_objs)
        clock["iso"] = "2026-07-04T06:00:00Z"
        await dlv._baseline_watermark(sess, conv, transcripts_base=base, state_dir=state)
        new_objs += [_ts(_user("u3", "after the re-watch"), "2026-07-04T07:00:00.000Z"),
                     _ts(_assistant("b2", "WATCHED"), "2026-07-04T07:00:01.000Z")]
        _mk_transcript(base, sess, "new", new_objs)
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 2):
            await self._drain_rot(base, state, rec, sess, conv)
        assert rec.delivered == ["b2"]
        [(_, fields)] = [e for e in logged if e[0] == "transcript_stale_pin_recovered"]
        assert fields["anchor_uuid"] == "b1"
        assert fields["seen_until"] == "2026-07-04T06:00:00Z"
        assert fields["anchored_at_end"] is False
        assert "forward_baselined" not in fields

    async def test_reply_after_a_claude_restart_is_delivered_once(self, tmp_path, clock):
        """Joint test scenario 10 (2026-09-17): Claude exited, a prompt waited in the
        queue, Claude restarted into a new transcript, took the prompt and answered
        before the watcher had moved over. That reply was lost."""
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "restart", "c"
        clock["iso"] = "2026-09-17T05:52:38Z"
        ss.consumed_idle_counts.pop((sess, conv), None)
        _mk_transcript(base, sess, "before", [
            _ts(_user("u1", "Reply with exactly the word SEVEN-A."), "2026-09-17T05:52:34.000Z"),
            _ts(_assistant("a1", "SEVEN-A"), "2026-09-17T05:52:37.155Z"),
        ])
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)
        attachment = {"type": "attachment", "uuid": "at1", "timestamp": "2026-09-17T05:56:46.527Z"}
        _mk_transcript(base, sess, "after", [
            attachment,
            _ts(_user("u2", "Reply with exactly the word TEN."), "2026-09-17T05:56:51.380Z"),
            _ts(_assistant("a2", "TEN"), "2026-09-17T05:56:52.306Z"),
        ])
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 3):
            await self._drain_rot(base, state, rec, sess, conv)
        assert rec.delivered == ["a2"]

    async def test_rotation_to_a_replaced_file_resumes_from_the_last_save(self, tmp_path):
        """The pinned file is gone: the watermark's last save is when the watcher last
        saw activity. History before it is not replayed; a turn after it is."""
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "gone", "c"
        old = _mk_transcript(base, sess, "old", [
            _ts(_user("u1", "hi"), "2026-07-04T04:00:00.000Z"),
            _ts(_assistant("a1", "OLD"), "2026-07-04T04:00:01.000Z"),
        ])
        rec = Recorder()
        await self._drain_rot(base, state, rec, sess, conv)
        data = stored(state, "watermarks", sess, conv)
        data["updated_at"] = "2026-07-04T12:00:00Z"   # save_watermark stamps "now"
        put_raw(state, "watermarks", data, sess, conv, session=sess, conversation_id=conv)
        old.unlink()
        _mk_transcript(base, sess, "new", [
            _ts(_user("h1", "hi"), "2026-07-04T11:00:00.000Z"),
            _ts(_assistant("h2", "BEFORE"), "2026-07-04T11:00:01.000Z"),
            _ts(_user("u2", "go"), "2026-07-04T18:00:00.000Z"),
            _ts(_assistant("b1", "AFTER"), "2026-07-04T18:00:01.000Z"),
        ])
        await self._drain_rot(base, state, rec, sess, conv)   # rotates
        await self._drain_rot(base, state, rec, sess, conv)
        assert rec.delivered == ["b1"]


class TestDeliveryLedgerNeverReplays:
    """The structural guarantee: a reply is delivered to a conversation at most
    once, EVER — independent of the watermark.

    Every prior replay incident (mtime-flap rotation, torn-read rewind, reconnect
    catch-up, retry storm) was a different watermark bug that re-surfaced an
    already-delivered turn. Rather than keep fixing causes one at a time, the
    durable delivery ledger backstops all of them at the POST boundary: a turn
    whose fingerprint is already recorded is never sent again, no matter how the
    watermark was corrupted. These tests corrupt the watermark on purpose."""

    async def test_rewind_into_delivered_region_cannot_replay(self, tmp_path):
        """The re-delivery incidents (torn-read rewind, rotation replay): a
        watermark bug rewinds the resume anchor back INTO the already-delivered
        region, so the next drain re-reads and re-extracts turns that were already
        sent. Every one of them must be suppressed by the ledger; only
        genuinely-new content flows."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await _drain(base, state, rec)                       # baseline past SEED (anchor a0)
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "REPLY-ONE"),
            _user("u2", "b"), _assistant("a2", "REPLY-TWO"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "a2"]
        # Corrupt the watermark: rewind the resume anchor back to the baseline
        # point, so a1 and a2 (both already delivered) are re-read and re-extracted.
        # This is exactly the shape of the torn-read / rotation replay bugs.
        mark = ts.load_watermark(state, "sess", "conv")
        mark.last_delivered_uuid = "a0"
        ts.save_watermark(state, mark)
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "a2"]                 # <-- ledger blocked the replay
        # A brand-new turn still gets through (the ledger only blocks re-sends).
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "REPLY-ONE"),
            _user("u2", "b"), _assistant("a2", "REPLY-TWO"),
            _user("u3", "c"), _assistant("a3", "REPLY-THREE"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "a2", "a3"]

    async def test_ledger_is_durable_across_reload(self, tmp_path):
        """The ledger lives on disk, so it survives an MCP restart: a fresh process
        that reloads it (and even resets the watermark) still cannot replay."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await _drain(base, state, rec)                       # baseline
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "ONLY-ONCE"),
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1"]
        # The ledger file exists and holds exactly the delivered fingerprint.
        assert ts.load_delivered(state, "sess", "conv") == {ts.content_fingerprint("ONLY-ONCE")}
        # Simulate a restart: drop the watermark, re-baseline (as a reconnect
        # does), then rewind its anchor back into the delivered region so a1 is
        # re-read. Without the durable ledger this replays a1; with it, the
        # on-disk fingerprint held across the reload suppresses it.
        forget(state, "watermarks", "sess", "conv")
        rec2 = Recorder()
        await _drain(base, state, rec2)                      # first pass = baseline again (anchor a1)
        mark = ts.load_watermark(state, "sess", "conv")
        mark.last_delivered_uuid = "a0"                      # rewind behind a1
        ts.save_watermark(state, mark)
        await _drain(base, state, rec2)
        assert rec2.delivered == []                          # <-- durable ledger held

    async def test_failed_delivery_not_recorded_so_can_still_deliver(self, tmp_path):
        """Only a CONFIRMED delivery is recorded — a dead-lettered turn stays
        eligible, so a genuine delivery failure does not permanently swallow it."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        await _drain(base, state, Recorder())                # baseline
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "IMPORTANT"),
        ])

        class AlwaysFail:
            async def __call__(self, turn, attempt):
                return False

        await _drain(base, state, AlwaysFail())              # fails -> dead-letter, NOT recorded
        assert ts.load_delivered(state, "sess", "conv") == set()
        # The watermark advanced past a1 (dead-lettered), so a re-read won't retry
        # it — but the ledger did NOT record it, so it was never marked delivered.
        # Prove the ledger's contract directly: the same content, seen fresh in a
        # NEW conversation, still delivers (it was never confirmed anywhere).
        rec = Recorder()
        await _drain(base, state, rec, conv="conv2")         # baseline for conv2
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "IMPORTANT"),
            _user("u2", "b"), _assistant("a2", "MORE"),
        ])
        await _drain(base, state, rec, conv="conv2")
        assert rec.delivered == ["a2"]

    async def test_identical_content_in_answer_to_two_prompts_is_delivered(self, tmp_path):
        """MCP-50 (owner ruling 2026-12-23, which replaced "the same words are never sent
        twice"): two prompts answered with the same words are two replies, and both arrive.
        Each is still delivered once, however often it is read again."""
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", [_user("u0", "seed"), _assistant("a0", "SEED")])
        rec = Recorder()
        await _drain(base, state, rec)                       # baseline
        _mk_transcript(base, "sess", "sid1", [
            _user("u0", "seed"), _assistant("a0", "SEED"),
            _user("u1", "a"), _assistant("a1", "on it"),
            _user("u2", "b"), _assistant("a2", "on it"),     # same text, another prompt
        ])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "a2"]
        for anchor in ("a0", "a1"):
            await _rewound(base, state, rec, anchor)
            assert rec.delivered == ["a1", "a2"]


async def _rewound(base, state, rec, anchor):
    """A drain whose resume anchor a watermark bug moved back to line `anchor`."""
    mark = ts.load_watermark(state, "sess", "conv")
    mark.last_delivered_uuid = anchor
    ts.save_watermark(state, mark)
    await _drain(base, state, rec)


def _at(obj, when):
    return {**obj, "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(when))}


class Bodies(Recorder):
    """The callback bodies a webhook was sent, a failed attempt's included."""

    def __init__(self, **kw):
        super().__init__(**kw)
        self.bodies = []

    async def __call__(self, turn, attempt):
        self.bodies.append(cbk.callback_body(turn, "sess"))
        return await super().__call__(turn, attempt)


class TestTheSameWordsToAnotherPrompt:
    """MCP-50: a reply is told by its prompt and its words. Same words, another prompt: another
    reply. Same prompt, same words: the same reply read again, whatever re-surfaced it."""

    SEED = [_user("u0", "seed"), _assistant("a0", "SEED")]

    async def _start(self, tmp_path, rec=None):
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", self.SEED)
        await _drain(base, state, rec or Recorder())
        return base, state

    async def test_the_same_prompt_sent_twice_and_answered_alike_gives_two_replies(self, tmp_path):
        base, state = await self._start(tmp_path)
        rec = Recorder()
        lines = [*self.SEED, _user("u1", "continue"), _assistant("a1", "Done.")]
        _mk_transcript(base, "sess", "sid1", lines)
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "sid1", [*lines, _user("u2", "continue"),
                                              _assistant("a2", "Done.")])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "a2"]

    async def test_each_has_its_turn_uuid_and_a_delivery_id_of_its_own(self, tmp_path):
        base, state = await self._start(tmp_path)
        rec = Bodies()
        _mk_transcript(base, "sess", "sid1", [
            *self.SEED, _user("u1", "a"), _assistant("a1", "Done."),
            _user("u2", "b"), _assistant("a2", "Done.")])
        await _drain(base, state, rec)
        assert [b["turn_uuid"] for b in rec.bodies] == ["a1", "a2"]
        assert len({b["delivery_id"] for b in rec.bodies}) == 2

    async def test_a_reply_that_never_arrived_does_not_lend_its_delivery_id_to_the_next(
            self, tmp_path):
        """The webhook may have taken the first one and its answer been lost: with one id for
        both, a consumer would drop the second as a repeat."""
        base, state = await self._start(tmp_path)
        lines = [*self.SEED, _user("u1", "a"), _assistant("a1", "Done.")]
        _mk_transcript(base, "sess", "sid1", lines)
        lost = Bodies(always_fail=True)
        await _drain(base, state, lost)
        _mk_transcript(base, "sess", "sid1", [*lines, _user("u2", "b"), _assistant("a2", "Done.")])
        rec = Bodies()
        await _drain(base, state, rec)
        assert rec.delivered == ["a2"]
        assert rec.bodies[0]["delivery_id"] != lost.bodies[0]["delivery_id"]
        # ... and the first, read again, keeps its own
        again = Bodies()
        await _rewound(base, state, again, "a0")
        assert again.delivered == ["a1"]
        assert again.bodies[0]["delivery_id"] == lost.bodies[0]["delivery_id"]

    async def test_a_turn_that_only_grew_or_was_reopened_is_not_another_reply(self, tmp_path):
        """No prompt of its own (a task notification after the reply): the prompt before it is
        the one it answers, and the same words are the reply already delivered."""
        base, state = await self._start(tmp_path)
        rec = Recorder()
        lines = [*self.SEED, _user("u1", "a"), _assistant("a1", "Waiting.")]
        _mk_transcript(base, "sess", "sid1", lines)
        await _drain(base, state, rec)
        note = {**_user("n1", "<task-notification>done</task-notification>"),
                "promptSource": "system", "origin": {"kind": "task-notification"}}
        _mk_transcript(base, "sess", "sid1", [*lines, note, _assistant("a2", "Waiting.")])
        await _drain(base, state, rec)
        assert rec.delivered == ["a1"]

    async def test_a_copy_in_a_new_transcript_with_new_ids_is_the_same_reply(self, tmp_path):
        """Claude restarted onto a new file that carries the old lines over, under new uuids:
        told by the prompt's time and words, not by its uuid."""
        base, state = await self._start(tmp_path)
        now = time.time()
        rec = Recorder()
        _mk_transcript(base, "sess", "sid1", [*self.SEED, _at(_user("u1", "a"), now),
                                              _at(_assistant("a1", "Done."), now + 1)])
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "sid2", [
            _at(_user("x0", "older"), now - 60), _at(_user("x1", "a"), now),
            _at(_assistant("y1", "Done."), now + 1), _at(_user("x2", "b"), now + 5),
            _at(_assistant("y2", "Done."), now + 6)])
        mark = ts.load_watermark(state, "sess", "conv")
        mark.session_id = "sid2"; mark.last_delivered_uuid = "x0"
        ts.save_watermark(state, mark)
        await _drain(base, state, rec)
        assert rec.delivered == ["a1", "y2"]

    @pytest.mark.parametrize("asked_after, delivered", [
        (-3600.0, []), (3600.0, ["a1"])])
    async def test_a_ledger_entry_of_the_old_form_is_told_by_when_the_prompt_was_written(
            self, tmp_path, asked_after, delivered):
        """An upgrade: the entry names no prompt. A prompt written before the entry is the one
        it was made for; one written after it is another."""
        base, state = await self._start(tmp_path)
        ts.record_delivered(state, "sess", "conv", ts.content_fingerprint("Done."))
        asked = time.time() + asked_after
        rec = Recorder()
        _mk_transcript(base, "sess", "sid1", [*self.SEED, _at(_user("u1", "a"), asked),
                                              _at(_assistant("a1", "Done."), asked + 1)])
        await _drain(base, state, rec)
        assert rec.delivered == delivered
        await _rewound(base, state, rec, "a0")
        assert rec.delivered == delivered

    async def test_an_old_entry_and_a_prompt_with_no_time_count_as_delivered(self, tmp_path):
        base, state = await self._start(tmp_path)
        ts.record_delivered(state, "sess", "conv", ts.content_fingerprint("Done."))
        rec = Recorder()
        _mk_transcript(base, "sess", "sid1", [*self.SEED, _user("u1", "a"),
                                              _assistant("a1", "Done.")])
        await _drain(base, state, rec)
        assert rec.delivered == []

    async def test_a_resend_knows_the_two_apart(self, tmp_path):
        base, state = await self._start(tmp_path)
        lines = [*self.SEED, _user("u1", "a"), _assistant("a1", "Done.")]
        _mk_transcript(base, "sess", "sid1", lines)
        await _drain(base, state, Recorder())
        _mk_transcript(base, "sess", "sid1", [*lines, _user("u2", "b"), _assistant("a2", "Done.")])
        await _drain(base, state, Recorder(always_fail=True))
        rec = Recorder()

        async def resend(uuid):
            return (await dlv.resend_reply("sess", "conv", "http://cb", turn_uuid=uuid,
                                           transcripts_base=base, state_dir=state, post_fn=rec,
                                           sleep_fn=_nosleep))[0]
        assert await resend("a1") == "already_delivered"
        assert await resend("a2") == "resent"
        assert await resend("a2") == "already_delivered"
        assert rec.delivered == ["a2"]

    def test_a_notice_about_a_prompt_has_no_turn_uuid(self):
        body = cbk.callback_body(ts.Turn("p-1", "x", ok=False, error_code="prompt_dropped"), "s")
        assert "turn_uuid" not in body


class TestExactlyOnceUnderConcurrentPasses:
    """Regression: every reply delivered TWICE. The durable watermark makes
    delivery exactly-once, but advancing it is a read-modify-write across the
    await-heavy POST. When two delivery passes for the same (session,
    conversation) overlap — a session_watch replacement handing off to a fresh
    watcher, or any duplicate watcher — both load the pre-delivery mark and both
    POST the same turn. The per-key drain lock must serialize them so the second
    pass sees the advanced mark and dedups."""

    async def test_two_overlapping_passes_deliver_turn_once(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "dup", "c"
        ss._drain_locks.pop((sess, conv), None)
        hist = [_user("u1", "a"), _assistant("a1", "OLD")]
        _mk_transcript(base, sess, "sid1", hist)

        delivered: list[str] = []
        started = asyncio.Event()

        async def slow_post(turn, attempt):
            # Yield control WHILE "posting" so a second pass can interleave — the
            # exact window the old code delivered twice in (mark not yet advanced).
            started.set()
            await asyncio.sleep(0)
            delivered.append(turn.terminal_uuid)
            return True

        async def drain():
            await dlv._drain_transcript_once(sess, conv, "http://cb", transcripts_base=base,
                                         state_dir=state, post_fn=slow_post, sleep_fn=_nosleep)

        await drain()                                   # baseline past OLD
        assert delivered == []
        _mk_transcript(base, sess, "sid1", hist + [_user("u2", "b"), _assistant("a2", "NEW")])
        # Two delivery passes racing on the same key (the overlap the fix guards).
        await asyncio.gather(drain(), drain())
        assert delivered == ["a2"]                      # exactly once, not twice

    async def test_lock_serializes_does_not_drop(self, tmp_path):
        """The lock must not swallow a turn: after two racing passes the mark is
        advanced and a later turn still delivers (exactly-once, no drop)."""
        base = tmp_path / "t"; state = tmp_path / "s"
        sess, conv = "dup2", "c"
        ss._drain_locks.pop((sess, conv), None)
        _mk_transcript(base, sess, "sid1", [_user("u1", "a"), _assistant("a1", "OLD")])
        rec = Recorder()

        async def drain():
            await dlv._drain_transcript_once(sess, conv, "http://cb", transcripts_base=base,
                                         state_dir=state, post_fn=rec, sleep_fn=_nosleep)

        await drain()
        _mk_transcript(base, sess, "sid1", [
            _user("u1", "a"), _assistant("a1", "OLD"),
            _user("u2", "b"), _assistant("a2", "NEW1"),
        ])
        await asyncio.gather(drain(), drain())
        assert rec.delivered == ["a2"]
        _mk_transcript(base, sess, "sid1", [
            _user("u1", "a"), _assistant("a1", "OLD"),
            _user("u2", "b"), _assistant("a2", "NEW1"),
            _user("u3", "c"), _assistant("a3", "NEW2"),
        ])
        await drain()
        assert rec.delivered == ["a2", "a3"]            # later turn still delivered once


# --- terminal-typed prompt attribution (the "where did that come from?" bug) ---
# A person attached to the session's tmux pane types straight into Claude; the
# reply comes over the same webhook, and the orchestrator — which never saw the
# prompt — read it as an answer to whatever IT last sent. The drain now prepends
# any prompt the MCP did not inject itself.

class ContentRecorder:
    """post_fn that keeps the whole delivered Turn, not just its uuid."""

    def __init__(self):
        self.turns = []

    async def __call__(self, turn, attempt):
        self.turns.append(turn)
        return True


def _typed(uuid, text):
    """A user line exactly as Claude Code writes a typed OR pasted prompt."""
    return {"type": "user", "uuid": uuid, "promptSource": "typed",
            "origin": {"kind": "human"}, "message": {"role": "user", "content": text}}


class TestTerminalPromptAttribution:
    async def _seeded(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)          # baseline past SEED
        return base, state, rec, seed

    async def test_typed_prompt_is_prepended_to_the_reply(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "what is the NATS rewrite?"), _assistant("a1", "It is X."),
        ])
        await _drain(base, state, rec)
        assert len(rec.turns) == 1
        out = rec.turns[0]
        assert out.text == ts.render_delivery("It is X.", ["what is the NATS rewrite?"])
        assert out.text.startswith(ts.TERMINAL_PROMPT_NOTE)
        assert out.prompt_origin == "terminal"

    async def test_orchestrator_prompt_is_delivered_bare(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "fix the failing test")   # what session_send did
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "fix the failing test"), _assistant("a1", "Fixed."),
        ])
        await _drain(base, state, rec)
        assert [t.text for t in rec.turns] == ["Fixed."]
        assert rec.turns[0].prompt_origin == "orchestrator"
        # The record entry was consumed by the match.
        assert ts.consume_sent_prompt(state, "sess", "fix the failing test") is False

    async def test_orchestrator_prompt_claude_code_wrapped_is_delivered_bare(self, tmp_path):
        """Live 2026-10-08: Claude Code transcribed the MCP's 844-character paste inside
        a <pasted_content> wrapper, the record did not match, and the reply went out
        under the terminal note as the person's."""
        base, state, rec, seed = await self._seeded(tmp_path)
        sent = ("New project on saoirsesaur/sandbox. Work in a git worktree: create a "
                "branch, build the change, and reply READY when done.")
        ts.record_sent_prompt(state, "sess", sent)
        wrapped = f'\n\n<pasted_content id="fab9">\n{sent}\n</pasted_content id="fab9">\n'
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", wrapped), _assistant("a1", "Started."),
        ])
        await _drain(base, state, rec)
        assert [t.text for t in rec.turns] == ["Started."]
        assert rec.turns[0].prompt_origin == "orchestrator"
        assert rec.turns[0].speaker != "human"
        assert ts.sent_prompts_remaining(state, "sess") == 0

    async def test_a_wrapped_paste_typed_at_the_terminal_is_quoted_without_tags(
            self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        wrapped = '\n\n<pasted_content id="3074">\nhttps://example.test/hook\n</pasted_content id="3074">\n'
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", wrapped), _assistant("a1", "Saved."),
        ])
        await _drain(base, state, rec)
        assert rec.turns[0].text == ts.render_delivery("Saved.", ["https://example.test/hook"])
        assert rec.turns[0].prompt_origin == "terminal"

    async def test_record_entry_is_consumed_once(self, tmp_path):
        """The orchestrator sends 'next' once; the person then types 'next' too.
        Only the first is the orchestrator's."""
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "next")
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "next"), _assistant("a1", "step 2"),
            _typed("u2", "next"), _assistant("a2", "step 3"),
        ])
        await _drain(base, state, rec)
        assert [t.prompt_origin for t in rec.turns] == ["orchestrator", "terminal"]
        assert rec.turns[0].text == "step 2"
        assert rec.turns[1].text == ts.render_delivery("step 3", ["next"])

    async def test_mixed_prompts_prepend_only_the_typed_ones(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "queued ask")
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "/login"), _typed("u2", "queued ask"),
            _assistant("a1", "done"),
        ])
        await _drain(base, state, rec)
        assert rec.turns[0].text == ts.render_delivery("done", ["/login"])
        assert rec.turns[0].prompt_origin == "terminal"

    async def test_system_sourced_turn_has_unknown_origin_and_no_note(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        note = {"type": "user", "uuid": "u1", "promptSource": "system",
                "origin": {"kind": "task-notification"},
                "message": {"role": "user", "content": "<task-notification>x</task-notification>"}}
        _mk_transcript(base, "sess", "sid1", seed + [note, _assistant("a1", "The task finished.")])
        await _drain(base, state, rec)
        assert rec.turns[0].text == "The task finished."
        assert rec.turns[0].prompt_origin == ""

    async def test_a_continuation_answers_whoever_prompted_its_turn(self, tmp_path):
        """A reply with no prompt of its own continues the last prompted turn.

        Delivered with no origin, a night of continuations of turns the person
        typed (2026-10-08) read to the orchestrator as replies to its own prompts."""
        base, state, rec, seed = await self._seeded(tmp_path)
        note = {"type": "user", "uuid": "u2", "promptSource": "system",
                "origin": {"kind": "task-notification"},
                "message": {"role": "user", "content": "<task-notification>x</task-notification>"}}
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "check the build"), _assistant("a1", "Checking."),
        ])
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "check the build"), _assistant("a1", "Checking."),
            note, _assistant("a2", "The build passed."),
        ])
        await _drain(base, state, rec)
        assert [t.prompt_origin for t in rec.turns] == ["terminal", "terminal"]
        # It carries the origin, not the note: its prompt was quoted once already.
        assert rec.turns[1].text == "The build passed."

    async def test_a_continuation_of_the_orchestrators_turn_is_the_orchestrators(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "run the suite")
        note = {"type": "user", "uuid": "u2", "promptSource": "system",
                "origin": {"kind": "task-notification"},
                "message": {"role": "user", "content": "<task-notification>x</task-notification>"}}
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "run the suite"), _assistant("a1", "Running."),
            note, _assistant("a2", "412 passed."),
        ])
        await _drain(base, state, rec)
        assert [t.prompt_origin for t in rec.turns] == ["orchestrator", "orchestrator"]

    async def test_the_next_prompted_turn_replaces_the_carried_origin(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "run the suite")
        note = {"type": "user", "uuid": "u3", "promptSource": "system",
                "origin": {"kind": "task-notification"},
                "message": {"role": "user", "content": "<task-notification>x</task-notification>"}}
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "what changed?"), _assistant("a1", "Two files."),
            _typed("u2", "run the suite"), _assistant("a2", "Running."),
            note, _assistant("a3", "412 passed."),
        ])
        await _drain(base, state, rec)
        assert [t.prompt_origin for t in rec.turns] == ["terminal", "orchestrator", "orchestrator"]

    async def test_a_prompt_sent_for_a_person_is_answered_to_that_person(self, tmp_path):
        """Sent through session_send for a person in the conversation: the reply
        answers them, not the orchestrator, and says who they are."""
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "run the tests", sent_by="u-1")
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "run the tests"), _assistant("a1", "412 passed."),
        ])
        await _drain(base, state, rec)
        assert [(t.text, t.prompt_origin, t.sent_by) for t in rec.turns] == [
            ("412 passed.", "person", "u-1")]

    async def test_a_continuation_of_a_persons_turn_is_still_theirs(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "run the suite", sent_by="u-1")
        note = {"type": "user", "uuid": "u2", "promptSource": "system",
                "origin": {"kind": "task-notification"},
                "message": {"role": "user", "content": "<task-notification>x</task-notification>"}}
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "run the suite"), _assistant("a1", "Running."),
            note, _assistant("a2", "412 passed."),
        ])
        await _drain(base, state, rec)
        assert [(t.prompt_origin, t.sent_by) for t in rec.turns] == [("person", "u-1"), ("person", "u-1")]

    async def test_a_turn_opened_by_a_paste_names_a_prompt_joined_into_it_too(self, tmp_path):
        """deliver="join" pastes into the running turn, which answers the joined prompt
        in the reply it ends with. That reply names the turn's own paste and then the
        joined prompt; the next reply does not name the joined one again."""
        base, state = tmp_path / "t", ss.WATCHER_STATE_DIR
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        own = {"pasted_at": "2026-10-25T10:00:00Z",
               "prompts": [{"prompt_id": "p-open", "sent_by": "", "conversation_id": "conv"}]}
        join = {"pasted_at": "2026-10-25T10:01:00Z",
                "prompts": [{"prompt_id": "p-join", "sent_by": "u-1", "conversation_id": "conv"}]}
        ts.record_sent_prompt(state, "sess", "open the task", batch=own)
        ts.record_sent_prompt(state, "sess", "also check the docs", sent_by="u-1", batch=join)
        queued = {"type": "queue-operation", "operation": "enqueue",
                  "content": "also check the docs"}
        running = seed + [_typed("u1", "open the task"), queued]
        assert tn._prompt_arrived("sess", "also check the docs", 0.0, running)

        _mk_transcript(base, "sess", "sid1", running + [_assistant("a1", "Done, docs too.")])
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "sid1", running + [
            _assistant("a1", "Done, docs too."), _typed("u2", "typed by hand"),
            _assistant("a2", "Hi.")])
        await _drain(base, state, rec)
        assert [[p["prompt_id"] for p in t.batch] for t in rec.turns] == [
            ["p-open", "p-join"], []]
        assert rec.turns[0].pasted_at == own["pasted_at"]

    async def test_a_held_prompt_no_one_sent_is_not_the_orchestrators(self, tmp_path):
        """Live 2026-11-27: the git container's watcher pasted a request notice while the
        agent was answering the orchestrator's prompt; Claude Code held it and ran it next
        as a line marked promptSource "queued", and the turn it opened was delivered as
        the orchestrator's, naming that earlier prompt's id. Nobody's send record holds
        it, so it reads as typed at the terminal, with no batch."""
        base, state = tmp_path / "t", ss.WATCHER_STATE_DIR
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        own = {"pasted_at": "2026-11-27T23:37:37Z",
               "prompts": [{"prompt_id": "p-8bec", "sent_by": "", "conversation_id": "conv"}]}
        ts.record_sent_prompt(state, "sess", "Approve", batch=own)
        notice = "git request 1234 waits for the user's decision: run git-requests prompt 1234"
        held = {**_typed("u2", notice), "promptSource": "queued"}
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "Approve"), _assistant("a1", "Nothing is waiting."),
            held, _assistant("a2", "[Question] Git request 1234?")])
        await _drain(base, state, rec)
        assert [(t.prompt_origin, [p["prompt_id"] for p in t.batch]) for t in rec.turns] == [
            ("orchestrator", ["p-8bec"]), ("terminal", [])]
        assert rec.turns[1].text == ts.render_delivery("[Question] Git request 1234?", [notice])
        assert rec.turns[1].pasted_at == "" and rec.turns[1].speaker == "human"

    async def test_a_held_line_takes_the_newest_held_entry_and_beside_a_typed_one(self, tmp_path):
        """An older held entry of the same words may be one Claude Code answered inside
        a running turn, which no line takes: the newest is matched. Held lines that open a
        turn beside a typed line are matched too, not left to wait out the record."""
        base, state = tmp_path / "t", ss.WATCHER_STATE_DIR
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        def b(i):
            return {"pasted_at": f"2026-11-27T10:0{i}:00Z",
                    "prompts": [{"prompt_id": f"p-{i}", "sent_by": "", "conversation_id": "conv"}]}
        for i in (1, 2):
            ts.record_sent_prompt(state, "sess", "continue", batch=b(i))
            assert ts.hold_sent_entry(state, "sess", "continue") is not None
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "by hand"), {**_typed("u2", "continue"), "promptSource": "queued"},
            _assistant("a1", "Done.")])
        await _drain(base, state, rec)
        assert [p["prompt_id"] for p in rec.turns[0].batch] == ["p-2"]
        assert rec.turns[0].prompt_origin == "terminal"      # "by hand" is quoted
        assert rec.turns[0].text == ts.render_delivery("Done.", ["by hand"])

    @pytest.mark.parametrize("seen", ["queue-operation", "queued-line", "not-yet"])
    async def test_a_held_paste_of_the_mcps_answers_its_own_prompt(self, tmp_path, seen):
        """The MCP's own paste held the same way is still the orchestrator's, with its own
        batch: whether the send path saw it first as Claude Code's queue-operation or as
        the held line (_prompt_arrived holds its entry), or not at all before the turn is
        delivered (the line then takes the entry itself)."""
        base, state = tmp_path / "t", ss.WATCHER_STATE_DIR
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        first = {"pasted_at": "2026-11-27T10:00:00Z",
                 "prompts": [{"prompt_id": "p-1", "sent_by": "", "conversation_id": "conv"}]}
        second = {"pasted_at": "2026-11-27T10:01:00Z",
                  "prompts": [{"prompt_id": "p-2", "sent_by": "", "conversation_id": "conv"}]}
        ts.record_sent_prompt(state, "sess", "first", batch=first)
        ts.record_sent_prompt(state, "sess", "second", batch=second)
        enqueue = {"type": "queue-operation", "operation": "enqueue", "content": "second"}
        running = seed + [_typed("u1", "first"), enqueue]
        lines = running + [_assistant("a1", "One."),
                           {**_typed("u2", "second"), "promptSource": "queued"}]
        if seen != "not-yet":
            ts.record_prompt_origin(state, "sess", "orchestrator", batch=first)
            assert tn._prompt_arrived("sess", "second", 0.0,
                                      running if seen == "queue-operation" else lines)
            # Held: a typed line of the same words is not the MCP's.
            assert ts.take_sent_entry(state, "sess", "second") is None
            assert ts.sent_prompts_remaining(state, "sess") == 1      # "first" only
        _mk_transcript(base, "sess", "sid1", lines + [_assistant("a2", "Two.")])
        await _drain(base, state, rec)
        # Seen as a queue-operation, it may yet be answered in the running turn, so that
        # turn's reply names it too (deliver="join"'s rule); its own turn names it alone.
        joined = ["p-2"] if seen == "queue-operation" else []
        assert [(t.prompt_origin, t.text, [p["prompt_id"] for p in t.batch])
                for t in rec.turns] == [("orchestrator", "One.", ["p-1", *joined]),
                                        ("orchestrator", "Two.", ["p-2"])]
        assert ts.sent_prompts_remaining(state, "sess") == 0

    async def test_a_continuation_of_a_batch_turn_names_the_same_batch(self, tmp_path):
        """The reply that finishes a pasted batch's work may come in a continuation
        with no prompt of its own; it names the batch's prompts and paste time too, and
        the next prompted turn without a batch names none."""
        base, state, rec, seed = await self._seeded(tmp_path)
        batch = {"pasted_at": "2026-10-25T10:00:00Z",
                 "prompts": [{"prompt_id": "p-a", "sent_by": "", "conversation_id": "conv"},
                             {"prompt_id": "p-b", "sent_by": "u-1", "conversation_id": "c2"}]}
        ts.record_sent_prompt(state, "sess", "a [next message] b", sent_by="u-1", batch=batch)
        note = {"type": "user", "uuid": "u2", "promptSource": "system",
                "origin": {"kind": "task-notification"},
                "message": {"role": "user", "content": "<task-notification>x</task-notification>"}}
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "a [next message] b"), _assistant("a1", "Running."),
            note, _assistant("a2", "412 passed."),
            _typed("u3", "typed by hand"), _assistant("a3", "Hi."),
        ])
        await _drain(base, state, rec)
        assert [(t.pasted_at, t.batch) for t in rec.turns] == [
            (batch["pasted_at"], tuple(batch["prompts"])),
            (batch["pasted_at"], tuple(batch["prompts"])),
            ("", ())]

    async def test_the_orchestrators_next_prompt_is_not_the_persons(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "run the suite", sent_by="u-1")
        ts.record_sent_prompt(state, "sess", "now push")
        note = {"type": "user", "uuid": "u3", "promptSource": "system",
                "origin": {"kind": "task-notification"},
                "message": {"role": "user", "content": "<task-notification>x</task-notification>"}}
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "run the suite"), _assistant("a1", "412 passed."),
            _typed("u2", "now push"), _assistant("a2", "Pushed."),
            note, _assistant("a3", "CI is green."),
        ])
        await _drain(base, state, rec)
        assert [(t.prompt_origin, t.sent_by) for t in rec.turns] == [
            ("person", "u-1"), ("orchestrator", ""), ("orchestrator", "")]

    async def test_a_prompt_typed_at_the_terminal_outranks_a_persons(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "queued ask", sent_by="u-1")
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "/login"), _typed("u2", "queued ask"), _assistant("a1", "done"),
        ])
        await _drain(base, state, rec)
        assert (rec.turns[0].prompt_origin, rec.turns[0].sent_by) == ("terminal", "")
        assert rec.turns[0].text == ts.render_delivery("done", ["/login"])

    async def test_empty_turn_still_consumes_its_record_entry(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "just run it")
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "just run it"), _assistant("a1", None),   # tool-only, no text
        ])
        await _drain(base, state, rec)
        assert rec.turns == []
        assert ts.consume_sent_prompt(state, "sess", "just run it") is False

    async def test_ledger_dedups_on_the_bare_reply_after_a_rewind(self, tmp_path):
        """Exactly-once must survive attribution: a re-surfaced turn's record entry
        is gone by then (so its framing would differ), and the ledger must still
        recognise it. The fingerprint is therefore on the bare reply."""
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "q")
        _mk_transcript(base, "sess", "sid1", seed + [_typed("u1", "q"), _assistant("a1", "R")])
        await _drain(base, state, rec)
        assert [t.text for t in rec.turns] == ["R"]
        mark = ts.load_watermark(state, "sess", "conv")
        mark.last_delivered_uuid = "a0"                 # rewind into delivered region
        ts.save_watermark(state, mark)
        await _drain(base, state, rec)
        assert [t.text for t in rec.turns] == ["R"]     # not re-posted, framed or not

    async def test_resurfaced_turn_does_not_consume_a_fresh_record_entry(self, tmp_path):
        """After a watermark rewind the already-delivered turn is re-read. Its own
        record entry was consumed the first time; if attribution ran again it would
        eat the entry for the orchestrator's NEXT identical send, and that later
        reply would go out framed as the person's."""
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "continue")
        _mk_transcript(base, "sess", "sid1", seed + [_typed("u1", "continue"), _assistant("a1", "R1")])
        await _drain(base, state, rec)
        assert rec.turns[0].prompt_origin == "orchestrator"
        # The orchestrator sends "continue" again; then the watermark rewinds.
        ts.record_sent_prompt(state, "sess", "continue")
        mark = ts.load_watermark(state, "sess", "conv")
        mark.last_delivered_uuid = "a0"
        ts.save_watermark(state, mark)
        await _drain(base, state, rec)                       # deduped, no attribution
        assert len(rec.turns) == 1
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "continue"), _assistant("a1", "R1"),
            _typed("u2", "continue"), _assistant("a2", "R2"),
        ])
        await _drain(base, state, rec)
        assert rec.turns[1].text == "R2"                     # entry was still there
        assert rec.turns[1].prompt_origin == "orchestrator"

    async def test_terminal_prompt_event_reports_record_health(self, tmp_path):
        base, state, rec, seed = await self._seeded(tmp_path)
        ts.record_sent_prompt(state, "sess", "never matched")   # a stuck entry
        _mk_transcript(base, "sess", "sid1", seed + [_typed("u1", "typed"), _assistant("a1", "R")])
        events = []
        with log_event_patched(side_effect=lambda k, **f: events.append((k, f))):
            await _drain(base, state, rec)
        ev = next(f for k, f in events if k == "transcript_terminal_prompt")
        assert ev["prompts"] == 1 and ev["record_remaining"] == 1

    async def test_dead_letter_carries_the_framed_content(self, tmp_path):
        base, state, _, seed = await self._seeded(tmp_path)
        _mk_transcript(base, "sess", "sid1", seed + [_typed("u1", "typed q"), _assistant("a1", "R")])
        rec = Recorder(always_fail=True)
        await dlv._drain_transcript_once("sess", "conv", "http://cb", transcripts_base=base,
                                     state_dir=state, post_fn=rec, sleep_fn=_nosleep)
        dead = [d for d in dead_letters(state, session="sess") if d["turn_uuid"] == "a1"]
        assert len(dead) == 1
        assert dead[0]["content"] == ts.render_delivery("R", ["typed q"])

    async def test_unwritable_record_counts_prompt_as_the_orchestrators(self, tmp_path):
        """Never err toward 'the person said this': if the record cannot be
        updated the prompt is treated as the MCP's own (no note)."""
        base, state, rec, seed = await self._seeded(tmp_path)
        _mk_transcript(base, "sess", "sid1", seed + [_typed("u1", "q"), _assistant("a1", "R")])
        real_get = state_store.StateStore._get

        async def record_unreadable(self, table, key):   # what the SQLite L3 raises
            if table == "sent_prompts":
                raise sqlite3.OperationalError("disk I/O error")
            return await real_get(self, table, key)
        with patch.object(state_store.StateStore, "_get", record_unreadable):
            await _drain(base, state, rec)
        assert rec.turns[0].text == "R"
        assert rec.turns[0].prompt_origin == "orchestrator"


# --- Stop-hook pushback, end-of-turn record, interrupts (design-10 D1-D3) -------

def _feedback(uuid, reason="BLOCKED: run the review first"):
    return {"type": "user", "uuid": uuid, "isMeta": True,
            "message": {"role": "user", "content": f"Stop hook feedback:\n{reason}"}}


def _summary(errors=()):
    return {"type": "system", "subtype": "stop_hook_summary", "hookErrors": list(errors)}


_TURN_DURATION = {"type": "system", "subtype": "turn_duration", "durationMs": 1200}


def _interrupt(uuid):
    return {"type": "user", "uuid": uuid, "interruptedMessageId": "msg_1",
            "message": {"role": "user",
                        "content": [{"type": "text", "text": "[Request interrupted by user]"}]}}


class _SettleHarness:
    """Drives dlv._drain_transcript_once with a settle window and a controllable clock."""

    def __init__(self, tmp_path, seed):
        self.base = tmp_path / "t"; self.state = tmp_path / "s"
        self.seed = list(seed)
        self.clock = [100.0]
        self.rec = ContentRecorder()
        _mk_transcript(self.base, "sess", "sid1", self.seed)

    async def baseline(self):
        await dlv._baseline_watermark("sess", "conv", transcripts_base=self.base, state_dir=self.state)

    def write(self, extra):
        _mk_transcript(self.base, "sess", "sid1", self.seed + list(extra))

    async def drain(self, at):
        self.clock[0] = at
        await dlv._drain_transcript_once("sess", "conv", "http://cb", transcripts_base=self.base,
                                     state_dir=self.state, post_fn=self.rec, sleep_fn=_nosleep,
                                     settle_seconds=4.0, now_fn=lambda: self.clock[0])


class TestPushbackDelivery:
    async def test_pushback_waits_past_the_settle_window_and_delivers_once(self, tmp_path):
        """The production failure: a Stop hook blocks the reply, Claude resumes ~13s
        later, and the 4s settle window used to deliver the pre-pushback text as the
        finished reply. Now nothing goes out until the real finish, and then one
        delivery carries the whole exchange."""
        h = _SettleHarness(tmp_path, [_user("u0", "seed"), _assistant("a0", "SEED")])
        await h.baseline()
        h.write([_user("u1", "fix it"), _assistant("a1", "Done."),
                 _feedback("f1"), _summary(["BLOCKED"])])
        await h.drain(100.0)
        await h.drain(106.0)          # quiet for 6s > settle window
        await h.drain(113.0)          # still quiet, Claude has not resumed
        assert h.rec.turns == []
        h.write([_user("u1", "fix it"), _assistant("a1", "Done."),
                 _feedback("f1"), _summary(["BLOCKED"]),
                 _assistant("a2", "Review clean."), _summary(), _TURN_DURATION])
        await h.drain(114.0)
        assert [(t.terminal_uuid, t.text) for t in h.rec.turns] == [
            ("a2", ts.render_delivery("Done.\nReview clean.", ["fix it"]))]
        await h.drain(130.0)          # exactly once
        assert len(h.rec.turns) == 1

    async def test_slow_hook_holds_the_reply_until_its_pushback(self, tmp_path):
        """Measured: a blocking hook that runs 8s writes its pushback 8s after the
        reply, past the 4s settle window. The reply must not go out while Claude Code
        has written no stop record for it yet."""
        h = _SettleHarness(tmp_path, [_user("u0", "seed"), _assistant("a0", "SEED"),
                                      _summary(), _TURN_DURATION])
        await h.baseline()
        h.write([_user("u1", "q"), _assistant("a1", "SLOWTEST")])
        await h.drain(100.0)
        await h.drain(108.0)          # 8s quiet, hook still running
        assert h.rec.turns == []
        h.write([_user("u1", "q"), _assistant("a1", "SLOWTEST"), _feedback("f1"),
                  _summary(["BLOCK"]), _assistant("a2", "ACK-SLOW"), _summary(),
                  _TURN_DURATION])
        await h.drain(110.0)
        assert [t.text for t in h.rec.turns] == [
            ts.render_delivery("SLOWTEST\nACK-SLOW", ["q"])]

    async def test_reply_with_no_stop_record_is_delivered_after_the_hook_wait(self, tmp_path):
        """If the stop record never comes, the reply still goes out once the hook
        wait has passed: a missing record costs time, never the reply."""
        from aidc_mcp.service.turns import STOP_HOOK_WAIT_S as _STOP_HOOK_WAIT_S
        h = _SettleHarness(tmp_path, [_user("u0", "seed"), _assistant("a0", "SEED"),
                                      _summary(), _TURN_DURATION])
        await h.baseline()
        h.write([_user("u1", "q"), _assistant("a1", "A.")])
        await h.drain(100.0)
        await h.drain(100.0 + _STOP_HOOK_WAIT_S - 1)
        assert h.rec.turns == []
        await h.drain(100.0 + _STOP_HOOK_WAIT_S)
        assert [t.terminal_uuid for t in h.rec.turns] == ["a1"]

    async def test_hook_that_failed_without_blocking_still_delivers(self, tmp_path):
        h = _SettleHarness(tmp_path, [_user("u0", "seed"), _assistant("a0", "SEED")])
        await h.baseline()
        h.write([_user("u1", "q"), _assistant("a1", "CRASHTEST"),
                 _summary(["Failed with non-blocking status code: exit 1"]), _TURN_DURATION])
        await h.drain(100.0)
        assert [t.terminal_uuid for t in h.rec.turns] == ["a1"]

    async def test_late_pushback_and_dropped_reply_are_logged(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        # Late pushback: the read window starts after an already-delivered reply.
        _mk_transcript(base, "sess", "sid1", seed + [
            _feedback("f0"), _assistant("a1", "more")])
        with log_event_patched() as log:
            await _drain(base, state, rec)
        assert "transcript_late_pushback" in [c.args[0] for c in log.call_args_list]
        # Dropped: pushed back, then a new prompt with no reply in between.
        _mk_transcript(base, "sess", "sid1", seed + [
            _feedback("f0"), _assistant("a1", "more"),
            _user("u2", "q"), _assistant("a2", "A."), _feedback("f1"),
            _user("u3", "next"), _assistant("a3", "B.")])
        with log_event_patched() as log:
            await _drain(base, state, rec)
        dropped = [c.kwargs for c in log.call_args_list
                   if c.args[0] == "transcript_withdrawn_reply_dropped"]
        assert [d["turn_uuid"] for d in dropped] == ["a2"]

    async def test_unexplained_continuation_is_logged(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "sid1", seed + [
            _user("u1", "q"), _assistant("a1", "A."), _assistant("a2", "B.")])
        with log_event_patched() as log:
            await _drain(base, state, rec)
        events = [c.args[0] for c in log.call_args_list]
        assert "transcript_terminal_superseded" in events


class TestTurnDurationShortcut:
    async def test_turn_duration_delivers_without_waiting_for_quiet(self, tmp_path):
        h = _SettleHarness(tmp_path, [_user("u0", "seed"), _assistant("a0", "SEED")])
        await h.baseline()
        h.write([_user("u1", "q"), _assistant("a1", "A."), _summary(), _TURN_DURATION])
        await h.drain(100.0)          # first sight of the growth, no quiet at all
        assert [t.terminal_uuid for t in h.rec.turns] == ["a1"]
        await h.drain(101.0)
        await h.drain(110.0)
        assert [t.terminal_uuid for t in h.rec.turns] == ["a1"]   # exactly once

    async def test_without_turn_duration_the_settle_window_still_applies(self, tmp_path):
        h = _SettleHarness(tmp_path, [_user("u0", "seed"), _assistant("a0", "SEED")])
        await h.baseline()
        h.write([_user("u1", "q"), _assistant("a1", "A."), _summary()])
        await h.drain(100.0)
        await h.drain(102.0)
        assert h.rec.turns == []
        await h.drain(105.0)
        assert [t.terminal_uuid for t in h.rec.turns] == ["a1"]


class TestInterruptDelivery:
    async def test_interrupt_is_delivered_with_the_note_and_flag(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        ts.record_sent_prompt(state, "sess", "refactor the parser")
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "refactor the parser"), _assistant("a1", "Reading it now.", stop="tool_use"),
            _assistant("a2", None, stop="tool_use"), _interrupt("i1")])
        await _drain(base, state, rec)
        assert len(rec.turns) == 1
        out = rec.turns[0]
        assert out.interrupted is True and out.ok is True
        assert out.prompt_origin == "orchestrator"
        assert out.text == ts.INTERRUPTED_NOTE + "\n\nReading it now."

    async def test_interrupt_with_nothing_written_is_delivered(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        _mk_transcript(base, "sess", "sid1", seed + [
            _typed("u1", "go"), _assistant("a1", None, stop="tool_use"), _interrupt("i1")])
        await _drain(base, state, rec)
        assert [t.text for t in rec.turns] == [ts.render_delivery(
            "", ["go"], interrupted=True)]
        assert ts.NOTHING_WRITTEN in rec.turns[0].text

    async def test_two_empty_interrupts_are_both_delivered_then_never_again(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)
        body = seed + [
            _user("u1", "one"), _assistant("a1", None, stop="tool_use"), _interrupt("i1"),
            _user("u2", "two"), _assistant("a2", None, stop="tool_use"), _interrupt("i2")]
        _mk_transcript(base, "sess", "sid1", body)
        await _drain(base, state, rec)
        assert [t.terminal_uuid for t in rec.turns] == ["i1", "i2"]
        # A watermark rewind must not replay either: the ledger holds both.
        mark = ts.load_watermark(state, "sess", "conv")
        mark.last_delivered_uuid = "a0"
        ts.save_watermark(state, mark)
        await _drain(base, state, rec)
        assert [t.terminal_uuid for t in rec.turns] == ["i1", "i2"]

    async def test_payload_always_carries_interrupted(self):
        captured = []

        async def ok_post(url, **kw):
            captured.append(kw.get("json") or {})
            return MagicMock(is_success=True, status_code=202, text="")

        with (
            patch("httpx.AsyncClient", return_value=_http_client(ok_post)),
            patch("aidc_mcp.auth.load_token", return_value="tok"),
            log_event_patched(),
        ):
            await cbk.post_turn("http://cb", "conv", ts.Turn("a1", "hi"), attempt=0, session="s")
            await cbk.post_turn("http://cb", "conv", ts.Turn("i1", "x", interrupted=True),
                             attempt=0, session="s")
        assert [c["interrupted"] for c in captured] == [False, True]
        assert [c["ok"] for c in captured] == [True, True]


class TestARewatchDoesNotStallTheServer:
    """Live 2026-10-21/22: the orchestrator calls session_unwatch and session_watch
    before each session_send. Unwatching dropped what the server knew of the
    session's earlier transcripts, so the new watcher's first pass read every one of
    them again (29 files, 775 MB for `orchestrator`; about 9 s measured) on the event loop,
    and the session_send waiting on it took 12-15 s to answer."""

    def _session_with_history(self, tmp_path, monkeypatch):
        base, state = tmp_path / "t", tmp_path / "s"
        monkeypatch.setattr(ss, "TRANSCRIPTS_BASE", base)
        for i in range(3):
            _mk_transcript(base, "sess", f"old{i}",
                           [_user(f"old{i}-u", "q"), _assistant(f"old{i}-a", "A")],
                           mtime=1000 + i)
        _mk_transcript(base, "sess", "live",
                       [_user("u0", "seed"), _assistant("a0", "SEED")], mtime=2000)
        return base, state

    async def test_unwatching_keeps_what_is_known_of_earlier_transcripts(self, tmp_path,
                                                                         monkeypatch):
        base, state = self._session_with_history(tmp_path, monkeypatch)
        rec = Recorder()
        await _drain(base, state, rec)      # baseline
        await _drain(base, state, rec)      # nothing new: the earlier files are scanned
        parsed = []
        real_parse = ts.parse_jsonl
        monkeypatch.setattr(ts, "parse_jsonl",
                            lambda text: parsed.append(text) or real_parse(text))

        ss.evict_session_state("sess")
        await _drain(base, state, rec)

        assert not [t for t in parsed if "old" in t]

    async def test_earlier_transcripts_are_read_off_the_event_loop(self, tmp_path,
                                                                   monkeypatch):
        import threading
        base, state = self._session_with_history(tmp_path, monkeypatch)
        on_loop = []
        real_newest = ts.newest_message_ts_of

        def newest(path):
            on_loop.append(threading.current_thread() is threading.main_thread())
            return real_newest(path)

        monkeypatch.setattr(ts, "newest_message_ts_of", newest)
        rec = Recorder()
        await _drain(base, state, rec)
        await _drain(base, state, rec)
        assert on_loop and not any(on_loop)


class TestAJoinedPromptIsAnsweredInTheRunningTurn:
    async def test_the_turn_it_joined_is_delivered_once_without_a_terminal_note(self, tmp_path):
        """session_send(deliver="join"): the prompt reaches the transcript only as a
        queue-operation and its queued_command attachment, and the answer is part of
        the running turn's reply. Fixture shapes from the orchestrator, 2026-10-22."""
        from pathlib import Path
        evening = [json.loads(ln) for ln in
                   (Path(__file__).parent / "fixtures" / "claude-2.1.300-notification-turn.jsonl")
                   .read_text().splitlines()]
        upto = next(i for i, o in enumerate(evening) if o.get("uuid") == "s2") + 1
        end = next(i for i, o in enumerate(evening) if o.get("uuid") == "s4") + 1
        base = tmp_path / "t"; state = tmp_path / "s"
        _mk_transcript(base, "sess", "sid1", evening[:upto])
        rec = ContentRecorder()
        await _drain(base, state, rec)          # baseline past the first turn
        _mk_transcript(base, "sess", "sid1", evening[:end])
        await _drain(base, state, rec)
        await _drain(base, state, rec)
        assert [t.terminal_uuid for t in rec.turns] == ["a9"]
        assert rec.turns[0].text.endswith("On your status check: I was on the merge.")
        assert not rec.turns[0].text.startswith(ts.TERMINAL_PROMPT_NOTE)
        assert rec.turns[0].prompt_origin != "terminal"


class TestAJoinedPromptsReplyIsTheJoiners:
    async def test_after_a_turn_typed_at_the_terminal_the_reply_is_the_orchestrators(
            self, tmp_path, monkeypatch):
        """A person typed the turn before; the orchestrator then joined the next one (a
        notification's). That turn has no prompt of its own and takes the session's
        recorded origin, which must be the joiner's, not "terminal"."""
        base = tmp_path / "t"; state = tmp_path / "s"
        monkeypatch.setattr(ss, "WATCHER_STATE_DIR", state)
        seed = [_user("u0", "seed"), _assistant("a0", "SEED")]
        _mk_transcript(base, "sess", "sid1", seed)
        rec = ContentRecorder()
        await _drain(base, state, rec)                       # baseline past SEED
        typed = seed + [_typed("u1", "what is the NATS rewrite?"), _assistant("a1", "It is X.")]
        _mk_transcript(base, "sess", "sid1", typed)
        await _drain(base, state, rec)
        assert rec.turns[-1].prompt_origin == "terminal"     # the person's turn
        joined = "also check the parser"
        ts.record_sent_prompt(state, "sess", joined)        # what deliver="join" pasted
        running = typed + [
            {"type": "user", "uuid": "n1", "promptSource": "system",
             "origin": {"kind": "task-notification"},
             "message": {"role": "user", "content": "<task-notification>\\n<status>completed"
                         "</status>\\n</task-notification>"}},
            _assistant("a2", None, stop="tool_use"),
            {"type": "queue-operation", "operation": "enqueue", "content": joined}]
        assert tn._prompt_arrived("sess", joined, time.time(), running)
        _mk_transcript(base, "sess", "sid1", running + [_assistant("a3", "Parser checked.")])
        await _drain(base, state, rec)
        assert rec.turns[-1].text.endswith("Parser checked.")
        assert rec.turns[-1].prompt_origin == "orchestrator"
        assert not rec.turns[-1].text.startswith(ts.TERMINAL_PROMPT_NOTE)


class TestAHeadlessRunsTranscriptIsNotTheSessions:
    """Live, 2026-10-23: a session_invoke wrote its own transcript into the session's
    project dir (entrypoint "sdk-cli"), the watcher followed it as the newest, and the
    invoke's answer "1" reached the orchestrator's conversation as the session's reply."""

    @staticmethod
    def _cli(objs, entry, at="2026-10-23T03:00:00.000Z"):
        return [{**o, "entrypoint": entry, "timestamp": at} for o in objs]

    async def test_the_watcher_never_delivers_a_headless_runs_answer(self, tmp_path):
        base = tmp_path / "t"; state = tmp_path / "s"
        seed = self._cli([_user("u0", "seed"), _assistant("a0", "SEED")], "cli")
        _mk_transcript(base, "sess", "sid1", seed, mtime=time.time() - 100)
        rec = ContentRecorder()
        await _drain(base, state, rec)                     # baseline on the session's
        headless = [{"type": "queue-operation", "operation": "enqueue", "content": "q"},
                    *self._cli([_user("h1", "What does f return?"),
                                _assistant("h2", "1")], "sdk-cli", "2026-10-23T03:31:00.000Z")]
        for _ in range(dlv._STALE_PIN_RECOVER_POLLS + 2):   # what moving over would take
            _mk_transcript(base, "sess", "sid2", headless, mtime=time.time())
            await _drain(base, state, rec)
        assert rec.turns == []
        _mk_transcript(base, "sess", "sid1", seed + self._cli(
            [_user("u1", "next"), _assistant("a1", "the session's reply")], "cli",
            "2026-10-23T03:32:00.000Z"),
            mtime=time.time() - 50)
        for _ in range(3):
            await _drain(base, state, rec)
        assert len(rec.turns) == 1 and rec.turns[0].text.endswith("the session's reply")

    def test_the_newest_transcript_is_the_sessions_not_a_headless_runs(self, tmp_path):
        d = tmp_path / "t" / "sess"
        _mk_transcript(tmp_path / "t", "sess", "sid1",
                       self._cli([_user("u0", "q")], "cli"), mtime=time.time() - 100)
        _mk_transcript(tmp_path / "t", "sess", "sid2",
                       self._cli([_user("h1", "q")], "sdk-cli"), mtime=time.time())
        assert ts.resolve_active_transcript(d).stem == "sid1"
        assert ts.resolve_active_transcript(d, prefer_session_id="sid2").stem == "sid1"
        assert [p.stem for p in ts.session_transcripts(d)] == ["sid1"]
        assert ts.transcript_kind(d / "sid2.jsonl") == "headless"
        assert ts.transcript_kind(d / "sid1.jsonl") == "interactive"

    def test_a_transcript_that_names_no_entrypoint_still_counts(self, tmp_path):
        """Older Claude Code, and the moment before a run's first message."""
        d = tmp_path / "t" / "sess"
        _mk_transcript(tmp_path / "t", "sess", "sid1", [_user("u0", "q")])
        assert ts.transcript_kind(d / "sid1.jsonl") == "unknown"
        assert ts.resolve_active_transcript(d).stem == "sid1"


class TestStateDirsResolveAtCallTime:
    """The base dirs are looked up when a delivery function runs, not bound as def-time
    defaults: patching ss.WATCHER_STATE_DIR / ss.TRANSCRIPTS_BASE (as a test or a
    restart with new settings does) must redirect start_watcher's baseline and the
    drain, which pass neither, as it already did resend_reply."""

    async def test_start_watcher_baselines_into_the_patched_dirs(self, tmp_path, monkeypatch):
        base, state = tmp_path / "t", tmp_path / "s"
        monkeypatch.setattr(ss, "TRANSCRIPTS_BASE", base)
        monkeypatch.setattr(ss, "WATCHER_STATE_DIR", state)
        _mk_transcript(base, "sess", "sid1", [_user("u1", "a"), _assistant("a1", "DONE")])

        async def instance(name):
            return None, "inst-1"

        async def fake_watcher(*a, **k):
            await asyncio.Event().wait()

        async def announce():
            return None

        monkeypatch.setattr(tn, "session_instance", instance)
        monkeypatch.setattr(dlv, "_run_transcript_watcher", fake_watcher)
        await dlv.start_watcher("sess", "conv", "http://cb", announce)
        ss.session_watchers.pop("sess").cancel()

        assert ts.watermark_exists(state, "sess", "conv")
        mark = ts.load_watermark(state, "sess", "conv")
        assert mark.last_delivered_uuid == "a1"
        assert mark.session_id == "sid1"

    async def test_the_drain_reads_and_writes_the_patched_dirs(self, tmp_path, monkeypatch):
        base, state = tmp_path / "t", tmp_path / "s"
        monkeypatch.setattr(ss, "TRANSCRIPTS_BASE", base)
        monkeypatch.setattr(ss, "WATCHER_STATE_DIR", state)
        p = _mk_transcript(base, "sess", "sid1", [_user("u1", "a"), _assistant("a1", "OLD")])
        rec = Recorder()
        await dlv._drain_transcript_once("sess", "conv", "http://cb", post_fn=rec,
                                         sleep_fn=_nosleep)
        assert ts.watermark_exists(state, "sess", "conv")
        with p.open("a", encoding="utf-8") as f:
            f.write(json.dumps(_user("u2", "b")) + "\n" + json.dumps(_assistant("a2", "NEW")) + "\n")
        await dlv._drain_transcript_once("sess", "conv", "http://cb", post_fn=rec,
                                         sleep_fn=_nosleep)
        assert rec.delivered == ["a2"]


def test_delivery_dirs_resolve_at_call_time(monkeypatch, tmp_path):
    """_dirs, which every delivery entry point resolves its dirs through, reads ss as it is
    at the call (a patched dir is seen), and a dir given wins."""
    monkeypatch.setattr(ss, "TRANSCRIPTS_BASE", tmp_path / "t")
    monkeypatch.setattr(ss, "WATCHER_STATE_DIR", tmp_path / "w")
    assert dlv._dirs(None, None) == (tmp_path / "t", tmp_path / "w")
    assert dlv._dirs(tmp_path / "a", tmp_path / "b") == (tmp_path / "a", tmp_path / "b")


def test_no_delivery_entry_point_defaults_a_dir_at_def_time():
    """No function in delivery.py takes ss.TRANSCRIPTS_BASE or ss.WATCHER_STATE_DIR as a
    parameter default (frozen at import): each defaults to None and calls _dirs."""
    import inspect
    for name, fn in inspect.getmembers(dlv, inspect.isfunction):
        if fn.__module__ != dlv.__name__:
            continue
        for p in inspect.signature(fn).parameters.values():
            if p.name in ("transcripts_base", "state_dir") and p.default is not p.empty:
                assert p.default is None, f"{name}({p.name}=...) defaults at def time"
