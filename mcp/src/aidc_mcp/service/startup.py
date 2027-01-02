"""What aidc-mcp picks up when it starts.

No MCP types here (test_service_boundary): the tools in tearstools/ adapt it.
"""

from __future__ import annotations

import asyncio
import os
from collections.abc import Awaitable, Callable
from pathlib import Path

from aidc_mcp import audit, places
from aidc_mcp.service import common as com
from aidc_mcp.service import sending as snd


async def join_later() -> None:
    """Sessions this server made that could not join their messaging service yet: tried
    again, also those it had given up, since a start is what brings it its key. In a process
    of the CLI's own (docs/guide/messages.md)."""
    if any(Path(os.environ.get("AIDC_MESSAGES_WAITING") or "/nonexistent").glob("*.json")):
        await asyncio.to_thread(com.run_cli, ["messages", "+release"])


async def resume(resume_watchers: Callable[[], Awaitable[None]]) -> None:
    """Everything aidc-mcp must pick up after a restart: saved send queues first, then
    the webhooks that deliver their replies (`resume_watchers`, which the MCP adapter
    binds to its app); then it clears away what it kept of sessions that are gone."""
    steps = (("queues", snd.resume_send_queues), ("watchers", resume_watchers),
             ("copies", places.sweep), ("messages", join_later))
    for step, run in steps:
        try:
            await run()
        except Exception as exc:  # prawduct:allow prawduct/broad-except -- keep resuming
            # One failing step must not keep the other from running.
            audit.log_event("startup_resume_failed", step=step,
                      error_type=type(exc).__name__, error=repr(exc))
