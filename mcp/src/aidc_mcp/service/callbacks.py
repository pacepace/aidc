"""Delivery to the orchestrator: the callback POST, its retry budget and dead letters, and
the other channels a callback also goes out on.

Every callback (design-10 D5) carries a `delivery_id`, the same on every channel and every
retry, so a consumer of more than one channel handles the first copy and drops the rest. The
webhook is always a channel. A face can add more (the mesh face adds its subject, TRS-24):
each extra channel gets the same body, is retried on the same schedule and dead-lettered on
its own, and is recorded in the delivery ledger on its own (`ledger_key`), so a turn is
delivered once on each channel whatever the other did.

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
#: per channel: copies that could not be published on one attempt, and callbacks it gave up on
#: (dead-lettered), since the server started; the server's status shows them
channel_counts: dict[str, dict[str, int]] = {}


def add_channel(channel: Channel) -> None:
    _channels.append(channel)
    channel_counts.setdefault(channel.name, {"published": 0, "failed_attempts": 0,
                                             "dead_lettered": 0})


def remove_channel(channel: Channel) -> None:
    if channel in _channels:
        _channels.remove(channel)


def channels() -> tuple[Channel, ...]:
    """The extra channels callbacks go out on now."""
    return tuple(_channels)


def ledger_key(channel: Channel | None, fingerprint: str) -> str:
    """A delivered turn's entry in the conversation's delivery ledger for `channel` (None: the
    webhook, whose entry is the fingerprint itself, as before extra channels existed)."""
    return fingerprint if channel is None else f"{channel.name}:{fingerprint}"


def _count(channel: Channel, what: str) -> None:
    counts = channel_counts.setdefault(channel.name, {"published": 0, "failed_attempts": 0,
                                                      "dead_lettered": 0})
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


def write_dead_letter(state_dir: Path, session: str, conversation_id: str, turn: ts.Turn,
                      *, channel: Channel | None = None) -> None:
    """Persist an undelivered turn so it is recorded, not silently lost (MCP-18). A copy an
    extra channel gave up on is its own dead letter (reason `undelivered:<channel>`), with
    the body it would have carried."""
    document: dict[str, Any] = {
        "session": session, "conversation_id": conversation_id,
        "turn_uuid": turn.terminal_uuid, "content": turn.text, "ok": turn.ok,
        "interrupted": turn.interrupted, "delivery_id": turn.delivery_id}
    reason = "undelivered"
    if channel is not None:
        reason = f"undelivered:{channel.name}"
        document = {**document, "channel": channel.name, "body": callback_body(turn, session)}
        _count(channel, "dead_lettered")
    state_store.for_dir(state_dir).add_dead_letter("reply", session, conversation_id, reason,
                                                   document)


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
        _count(channel, "failed_attempts")
        audit.log_event("callback_channel_failed", channel=channel.name, session=session,
                        conversation_id=conversation_id, delivery_id=delivery_id,
                        attempt=attempt, elapsed_s=round(time.monotonic() - start, 3),
                        error_type=type(exc).__name__, error=repr(exc)[:500])
        return False
    _count(channel, "published")
    audit.log_event("callback_channel_ok", channel=channel.name, session=session,
                    conversation_id=conversation_id, delivery_id=delivery_id, attempt=attempt,
                    elapsed_s=round(time.monotonic() - start, 3),
                    content_len=len(str(body.get("content") or "")))
    return True


async def deliver_on_channel(channel: Channel, turn: ts.Turn, *, session: str,
                             conversation_id: str,
                             sleep_fn: Callable[[float], Awaitable[Any]] = asyncio.sleep,
                             budget: float = _DELIVERY_BUDGET_S) -> bool:
    """A callback's copy on `channel`, retried on the webhook's schedule and budget (MCP-18):
    True once published, False once the budget is spent (the caller dead-letters it)."""
    body = callback_body(turn, session)

    async def publish_fn(_turn: ts.Turn, attempt: int) -> bool:
        return await publish_once(channel, body, session=session,
                                  conversation_id=conversation_id, attempt=attempt)
    return await deliver_with_retry(turn, post_fn=publish_fn, sleep_fn=sleep_fn, budget=budget)


async def deliver_everywhere(turn: ts.Turn, *, session: str, conversation_id: str, post_fn,
                             webhook: bool = True,
                             only: tuple[Channel, ...] | None = None,
                             sleep_fn: Callable[[float], Awaitable[Any]] = asyncio.sleep
                             ) -> tuple[bool | None, dict[Channel, bool]]:
    """One callback on the webhook (unless `webhook` is False) and on each extra channel
    (`only` those, when given), at once, each retried on its own: the webhook's outcome
    (None when not sent) and each channel's."""
    targets = channels() if only is None else only
    jobs: list[Awaitable[bool]] = []
    if webhook:
        jobs.append(deliver_with_retry(turn, post_fn=post_fn, sleep_fn=sleep_fn))
    jobs += [deliver_on_channel(ch, turn, session=session, conversation_id=conversation_id,
                                sleep_fn=sleep_fn) for ch in targets]
    results = list(await asyncio.gather(*jobs))
    hook = results.pop(0) if webhook else None
    return hook, dict(zip(targets, results, strict=True))
