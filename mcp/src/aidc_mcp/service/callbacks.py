"""Delivery to the orchestrator: the callback POST, its retry budget and dead letters, and
the copies of a callback that go out on the other channels.

Every callback (design-10 D5) carries a `delivery_id`, the same on every channel and every
retry, so a consumer of more than one channel handles the first copy and drops the rest. The
webhook is always a channel, and its delivery is what it was before there were others: its
POST, its retry, its ledger entry the moment it is confirmed, under the drain's lock. A face
can add more (the mesh face adds its subject, TRS-24). A copy for an extra channel is not
part of the webhook's delivery: it is written to the channel outbox (a table of the state
store) and published by a task of its own (`send_copies`), retried on the webhook's schedule
and budget, recorded in the delivery ledger under its own key (`ledger_key`) once published,
and dead-lettered on its own. So no channel's retry holds back the webhook, its ledger entry
or the next reply, and a copy that a restart cut short is published again from the outbox
(`resume_copies`) with the same delivery_id.

No MCP types here (test_service_boundary): the tools in tearstools/ adapt it, and an extra
channel is a plain object the face hands in.
"""

from __future__ import annotations

import asyncio
import time
import uuid
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import Any, Protocol

import httpx

from aidc_mcp import audit, auth
from aidc_mcp import store as state_store
from aidc_mcp import transcript as ts
from aidc_mcp.service import common as com
from aidc_mcp.service import config as orc

_DELIVERY_BUDGET_S = 1800.0

#: names a callback's delivery_id when it is derived from what the callback is about, so the
#: same callback built again (a reply re-read after a restart cut its delivery short) carries
#: the same id
_DELIVERY_NS = uuid.UUID("2f0c6b8e-1d3a-4e57-9a0b-a1dc0de11e7e")


def delivery_id_for(*parts: str) -> str:
    """The delivery_id of the callback `parts` name (its kind, session, conversation and what
    it carries): the same parts give the same id."""
    return str(uuid.uuid5(_DELIVERY_NS, "\x1f".join(parts)))


def new_delivery_id() -> str:
    """A delivery_id for a callback that is new each time it is made (a resend, an async
    invoke's result)."""
    return str(uuid.uuid4())


class Channel(Protocol):
    """A channel a callback goes out on beside the webhook. `publish` sends one copy of the
    body and returns once the channel has taken it (the broker's acknowledgement), raising
    on failure; it is retried by the caller."""

    name: str

    async def publish(self, body: dict[str, Any], *, delivery_id: str) -> None: ...


#: the extra channels the faces added (the mesh face's subject); the webhook is not one
_channels: list[Channel] = []
#: per channel: copies published, attempts that failed, and copies it gave up on
#: (dead-lettered), since the server started; the server's status shows them (channel_status)
_channel_counts: dict[str, dict[str, int]] = {}


def _counts(name: str) -> dict[str, int]:
    return _channel_counts.setdefault(name, {"published": 0, "failed_attempts": 0,
                                             "dead_lettered": 0})


def add_channel(channel: Channel) -> None:
    _channels.append(channel)
    _counts(channel.name)


def remove_channel(channel: Channel) -> None:
    if channel in _channels:
        _channels.remove(channel)


def channels() -> tuple[Channel, ...]:
    """The extra channels callbacks go out on now."""
    return tuple(_channels)


def channel_status(name: str | None = None) -> dict[str, Any]:
    """A copy of the channels' counts: every channel's by name, or `name`'s alone."""
    if name is not None:
        return dict(_channel_counts.get(name, {}))
    return {k: dict(v) for k, v in _channel_counts.items()}


def ledger_key(channel: Channel | None, fingerprint: str) -> str:
    """A delivered turn's entry in the conversation's delivery ledger for `channel` (None: the
    webhook, whose entry is the fingerprint itself, as before extra channels existed)."""
    return fingerprint if channel is None else f"{channel.name}:{fingerprint}"


def _count(channel_name: str, what: str) -> None:
    counts = _counts(channel_name)
    counts[what] = counts.get(what, 0) + 1


def callback_body(turn: ts.Turn, session: str) -> dict[str, Any]:
    """The callback's body (design-10 D5), the same on every channel."""
    # ``session`` names WHICH aidc session finished this turn. The orchestrator gates
    # ``session_send`` on a per-session BUSY marker (set when its own send is accepted)
    # and needs this to know which session just became READY -- without it a
    # multi-session conversation cannot tell whose reply arrived.
    # ``prompt_origin`` says whose prompt this turn answers: "terminal" (a person typed
    # it at the session's pane — the content then opens with that prompt), "person"
    # (this MCP injected it for the person session_send's ``sent_by`` named, which comes
    # back as ``sent_by``), "orchestrator" (a prompt this MCP injected for the caller),
    # or "" (unknown: a prompt Claude Code synthesized with no prompted turn before it).
    # Informational; the content already reads right.
    # ``interrupted`` is true when the person pressed Esc and cut the turn off. It is not
    # a failure, so ``ok`` stays true; the content opens with a note saying so, which is
    # all a receiver that ignores the field needs. ``speaker`` ("human" | "agent") only
    # when orchestrator.send_speaker is on. ``delivery_id`` is the same on every channel
    # and every retry (TRS-24). The whole body is pinned in design-10 D5 and agreed with
    # the orchestrator's side before any field changes.
    return {"content": turn.text, "ok": turn.ok, "source": "agent_watch",
            "session": session, "prompt_origin": turn.prompt_origin,
            "interrupted": turn.interrupted,
            **({"sent_by": turn.sent_by} if turn.sent_by else {}),
            **({"error_code": turn.error_code} if turn.error_code else {}),
            **({"pasted_at": turn.pasted_at} if turn.pasted_at else {}),
            **({"prompts": list(turn.batch)} if turn.batch else {}),
            **({"speaker": turn.speaker}
               if turn.speaker and orc.orchestrator_send_speaker() else {}),
            "delivery_id": turn.delivery_id}


# Non-2xx statuses worth retrying: transient server-side or rate-limit
# conditions that a later identical POST can plausibly succeed on. Every OTHER
# 4xx is PERMANENT — the request itself is unacceptable to the endpoint, so
# retrying the identical payload can only flood it. 404 in particular means the
# conversation is gone on the orchestrator's side (prod 2026-07-21, conv 019f6cf5: a
# discarded conversation returned 404 to all 34 retries of one turn over the full
# 30-minute budget — the "same message repeated" meltdown).
_RETRYABLE_STATUSES = frozenset({408, 429})


def _is_retryable_status(status: int) -> bool:
    """True for a transient HTTP status (5xx / 408 / 429); False for a permanent
    client error (other 4xx) that retrying the identical POST cannot fix."""
    return status >= 500 or status in _RETRYABLE_STATUSES


class _PermanentDeliveryError(Exception):
    """A callback failed with a permanent (non-retryable) HTTP status. Signals
    deliver_with_retry to stop immediately and dead-letter instead of retrying
    the identical payload for the whole budget. Carries the status for logging."""

    def __init__(self, status: int) -> None:
        super().__init__(f"permanent delivery failure: HTTP {status}")
        self.status = status


async def post_turn(
    callback_base: str, conversation_id: str, turn: ts.Turn, *, attempt: int, session: str
) -> bool:
    """One POST attempt for a turn. Returns True on 2xx, False on a TRANSIENT
    failure (retryable), and raises _PermanentDeliveryError on a permanent 4xx
    (non-retryable). Fully instrumented (MCP-19): logs attempt, ok/non-2xx/
    exception with status, timing, type+repr."""
    full_url = f"{callback_base}/api/v1/internal/callback/{conversation_id}"
    audit.log_event("transcript_callback_attempt", conversation_id=conversation_id, url=full_url,
              turn_uuid=turn.terminal_uuid, content_len=len(turn.text), attempt=attempt,
              delivery_id=turn.delivery_id)
    start = time.monotonic()
    try:
        bearer = auth.load_token()
        async with httpx.AsyncClient(timeout=30) as client:
            resp = await client.post(
                full_url,
                json=callback_body(turn, session),
                headers={"Authorization": f"Bearer {bearer}"},
            )
        elapsed_s = round(time.monotonic() - start, 3)
        if resp.is_success:
            audit.log_event("transcript_callback_ok", conversation_id=conversation_id,
                      turn_uuid=turn.terminal_uuid, status=resp.status_code,
                      elapsed_s=elapsed_s, attempt=attempt)
            return True
        retryable = _is_retryable_status(resp.status_code)
        audit.log_event("transcript_callback_http_error", conversation_id=conversation_id,
                  turn_uuid=turn.terminal_uuid, status=resp.status_code, elapsed_s=elapsed_s,
                  body=resp.text[:500], attempt=attempt, retryable=retryable)
        if not retryable:
            # Permanent (e.g. 404 conversation-gone): retrying the identical POST
            # can never succeed and only floods the endpoint. Stop now.
            raise _PermanentDeliveryError(resp.status_code)
        return False
    except _PermanentDeliveryError:
        raise
    except Exception as exc:  # prawduct:allow prawduct/broad-except -- log why + retry
        audit.log_event("transcript_callback_failed", conversation_id=conversation_id,
                  turn_uuid=turn.terminal_uuid, elapsed_s=round(time.monotonic() - start, 3),
                  error_type=type(exc).__name__, error=repr(exc), attempt=attempt)
        return False


async def deliver_with_retry(turn: ts.Turn, *, post_fn, sleep_fn=asyncio.sleep,
                              budget: float = _DELIVERY_BUDGET_S) -> bool:
    """Retry a turn on bounded backoff until confirmed (True), the budget is
    exhausted, or a PERMANENT failure is hit (False -> caller dead-letters).
    MCP-18: never silently drops. A permanent HTTP status (e.g. 404
    conversation-gone) stops retries immediately — hammering the identical POST
    for the whole budget only floods a dead endpoint."""
    elapsed = 0.0
    attempt = 0
    while True:
        delay = ts.delay_for_attempt(attempt)
        if delay:
            await sleep_fn(delay)
            elapsed += delay
        try:
            if await post_fn(turn, attempt):
                return True
        except _PermanentDeliveryError:
            return False  # non-retryable — dead-letter now, don't flood
        attempt += 1
        if elapsed + ts.delay_for_attempt(attempt) > budget:
            return False


#: how many dead letters of one reason are kept (data-model item 5): past it the oldest are
#: removed, and the removal is logged. Bounds a channel that refuses every copy for days.
DEAD_LETTERS_KEPT = 1000


def write_dead_letter(state_dir: Path, session: str, conversation_id: str, turn: ts.Turn) -> None:
    """Persist a reply the webhook never took so it is recorded, not silently lost (MCP-18)."""
    document: dict[str, Any] = {
        "session": session, "conversation_id": conversation_id,
        "turn_uuid": turn.terminal_uuid, "content": turn.text, "ok": turn.ok,
        "interrupted": turn.interrupted, "delivery_id": turn.delivery_id}
    state_store.for_dir(state_dir).add_dead_letter("reply", session, conversation_id,
                                                   "undelivered", document,
                                                   keep=DEAD_LETTERS_KEPT)


def write_channel_dead_letter(state_dir: Path, channel_name: str, copy: dict[str, Any]) -> None:
    """A copy an extra channel gave up on: its own dead letter (reason
    `undelivered:<channel>`), holding the body it would have published once."""
    document = {"session": copy["session"], "conversation_id": copy["conversation_id"],
                "turn_uuid": copy["turn_uuid"], "channel": channel_name,
                "delivery_id": copy["delivery_id"], "body": copy["body"]}
    _count(channel_name, "dead_lettered")
    state_store.for_dir(state_dir).add_dead_letter(
        "reply", copy["session"], copy["conversation_id"], f"undelivered:{channel_name}",
        document, keep=DEAD_LETTERS_KEPT)


async def publish_once(channel: Channel, body: dict[str, Any], *, session: str,
                       conversation_id: str, attempt: int) -> bool:
    """One attempt to put a callback's copy on `channel`: True once the channel took it,
    False on a failure (logged with why, counted), never raising."""
    delivery_id = str(body.get("delivery_id") or "")
    start = time.monotonic()
    try:
        await channel.publish(body, delivery_id=delivery_id)
    except asyncio.CancelledError:
        raise
    except Exception as exc:  # prawduct:allow prawduct/broad-except -- log why + retry
        _count(channel.name, "failed_attempts")
        audit.log_event("callback_channel_failed", channel=channel.name, session=session,
                        conversation_id=conversation_id, delivery_id=delivery_id,
                        attempt=attempt, elapsed_s=round(time.monotonic() - start, 3),
                        error_type=type(exc).__name__, error=repr(exc)[:500])
        return False
    _count(channel.name, "published")
    audit.log_event("callback_channel_ok", channel=channel.name, session=session,
                    conversation_id=conversation_id, delivery_id=delivery_id, attempt=attempt,
                    elapsed_s=round(time.monotonic() - start, 3),
                    content_len=len(str(body.get("content") or "")))
    return True


# --- the copies on the extra channels: the outbox ------------------------------------------

#: the state store's table of copies not yet published or given up on (data-model)
OUTBOX = "channel_outbox"

#: the copies being published by this process now, by outbox key: one task per copy
_copies: dict[str, asyncio.Task[None]] = {}


def outbox_key(channel_name: str, delivery_id: str) -> str:
    """A copy's row in the outbox: one per channel and callback."""
    return state_store.key_of(channel_name, delivery_id)


def copy_pending(state_dir: Path, channel: Channel, delivery_id: str) -> bool:
    """Whether the copy of callback `delivery_id` on `channel` is waiting to be published,
    here or in the outbox a restart left (so it is not sent twice)."""
    key = outbox_key(channel.name, delivery_id)
    return key in _copies or state_store.for_dir(state_dir).get(OUTBOX, key) is not None


def copies_in_flight() -> tuple[asyncio.Task[None], ...]:
    """The tasks publishing copies now."""
    return tuple(_copies.values())


def send_copies(body: dict[str, Any], *, state_dir: Path, session: str, conversation_id: str,
                turn_uuid: str, fingerprint: str = "", only: tuple[Channel, ...] | None = None,
                sleep_fn: Callable[[float], Awaitable[Any]] = asyncio.sleep) -> None:
    """Put a callback's copy on each extra channel (`only` those, when given) and return at
    once: each copy is written to the outbox, then published by a task of its own. A reply's
    copy names its `fingerprint`, and is recorded in the ledger under the channel's key once
    published. The caller never waits for a channel."""
    targets = channels() if only is None else only
    delivery_id = str(body.get("delivery_id") or "")
    for channel in targets:
        key = outbox_key(channel.name, delivery_id)
        if key in _copies:
            continue
        copy = {"channel": channel.name, "session": session,
                "conversation_id": conversation_id, "turn_uuid": turn_uuid,
                "delivery_id": delivery_id,
                "ledger_key": ledger_key(channel, fingerprint) if fingerprint else "",
                "body": body, "since": time.time()}
        try:
            state_store.for_dir(state_dir).put(OUTBOX, key, copy, channel=channel.name,
                                               session=session,
                                               conversation_id=conversation_id)
        except OSError as exc:
            # the store failed: the copy is published all the same, only not resumable, and
            # the webhook's delivery never stops for it
            audit.log_event("callback_channel_outbox_failed", channel=channel.name,
                            session=session, conversation_id=conversation_id,
                            delivery_id=delivery_id, error_type=type(exc).__name__,
                            error=repr(exc)[:500])
        _start_copy(channel, key, copy, state_dir, sleep_fn)


def _start_copy(channel: Channel, key: str, copy: dict[str, Any], state_dir: Path,
                sleep_fn: Callable[[float], Awaitable[Any]]) -> None:
    task = com.background_task(_deliver_copy(channel, key, copy, state_dir, sleep_fn),
                               session=str(copy["session"]), task="channel_copy")
    _copies[key] = task

    def done(t: asyncio.Task[None]) -> None:
        if _copies.get(key) is t:
            del _copies[key]
    task.add_done_callback(done)


async def _deliver_copy(channel: Channel, key: str, copy: dict[str, Any], state_dir: Path,
                        sleep_fn: Callable[[float], Awaitable[Any]]) -> None:
    """One copy, retried on the webhook's schedule within what is left of its budget (a copy
    resumed after a restart has had some of it): recorded in the ledger once published, or
    dead-lettered, then taken out of the outbox. A cancel (the server stopping) leaves it in
    the outbox for the next start."""
    session = str(copy["session"])
    conversation_id = str(copy["conversation_id"])
    budget = max(0.0, _DELIVERY_BUDGET_S - (time.time() - float(copy.get("since") or 0)))

    async def publish_fn(_turn: ts.Turn, attempt: int) -> bool:
        return await publish_once(channel, copy["body"], session=session,
                                  conversation_id=conversation_id, attempt=attempt)
    try:
        ok = await deliver_with_retry(ts.Turn(str(copy["turn_uuid"]), ""), post_fn=publish_fn,
                                      sleep_fn=sleep_fn, budget=budget)
        if ok:
            if copy.get("ledger_key"):
                ts.record_delivered(state_dir, session, conversation_id, copy["ledger_key"])
        else:
            write_channel_dead_letter(state_dir, channel.name, copy)
            audit.log_event("transcript_delivery_abandoned", session=session,
                            conversation_id=conversation_id, turn_uuid=copy["turn_uuid"],
                            channel=channel.name, delivery_id=copy["delivery_id"])
        state_store.for_dir(state_dir).delete(OUTBOX, key)
    except asyncio.CancelledError:
        raise
    except Exception as exc:  # prawduct:allow prawduct/broad-except -- left in the outbox
        audit.log_event("callback_channel_copy_failed", channel=channel.name, session=session,
                        conversation_id=conversation_id, delivery_id=copy["delivery_id"],
                        error_type=type(exc).__name__, error=repr(exc)[:500])


def resume_copies(state_dir: Path,
                  sleep_fn: Callable[[float], Awaitable[Any]] = asyncio.sleep) -> int:
    """At start: publish every copy the outbox holds for a channel served now (a restart cut
    it short), with what is left of its budget; the number resumed. A copy for a channel
    not served now (the mesh face is off) stays in the outbox, untouched, for when it is."""
    by_name = {ch.name: ch for ch in channels()}
    resumed = 0
    waiting = 0
    for row in state_store.for_dir(state_dir).rows(OUTBOX):
        copy = row.document
        channel = by_name.get(str(copy.get("channel")) if isinstance(copy, dict) else "")
        if channel is None:
            waiting += 1
            continue
        if row.key not in _copies:
            _start_copy(channel, row.key, copy, state_dir, sleep_fn)
            resumed += 1
    if resumed or waiting:
        audit.log_event("callback_channel_copies_resumed", resumed=resumed,
                        waiting_for_their_channel=waiting)
    return resumed
