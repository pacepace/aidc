"""The sessions this server's session_create made, and what session_end left of them.

A row of the state store per name (`made_sessions`), so both outlive a restart. A session is
named by its instance too (turns.session_instance): one a person made under the same name is
not this server's. A name made again starts a new row.

No MCP types here (test_service_boundary): the tools in tearstools/ adapt it.
"""

from __future__ import annotations

from typing import Any

from aidc_mcp import store as state_store
from aidc_mcp import transcript as ts
from aidc_mcp.service import state as ss

_TABLE = "made_sessions"


def _store() -> state_store.StateStore:
    return state_store.for_dir(ss.WATCHER_STATE_DIR)


def record(name: str, instance: str) -> None:
    """session_create made `name`, as `instance`."""
    _store().put(_TABLE, name, {"instance": instance, "made_at": ts.now_iso()}, session=name)


def update(name: str, row: dict[str, Any]) -> None:
    _store().put(_TABLE, name, row, session=name)


def row_of(name: str) -> dict[str, Any] | None:
    """What is kept of the newest `name` this server made:

    instance, made_at; from the moment session_end removes it, `ending` (what it found: repo,
    git_dir, branch, commit, branches); once that is done, ended_at."""
    return _store().get(_TABLE, name)


def just_ended(name: str, instance: str) -> bool:
    """Whether `instance` is one session_end has removed: a cluster can still name it for a
    moment, while its volume is being deleted."""
    row = row_of(name)
    return bool(row and row.get("ended_at") and instance and row["instance"] == instance)
