"""session_end (MCP-48): remove a session this server's session_create made.

The checks come first and change nothing; each refusal has a code of its own. Then `aidc kill`
removes the session, as a person would: its containers, its home and its inner Docker data go;
its audit trail stays, and so does its repository, where the session's branches are read
afterwards through the git container (repos.in_repo).

No MCP types here (test_service_boundary): the tools in tearstools/ adapt it.
"""

from __future__ import annotations

import asyncio
import json
import posixpath
import re
from collections.abc import Awaitable, Callable
from datetime import datetime
from pathlib import Path
from typing import Any

from aidc_mcp import audit, backend, headless, places, repo
from aidc_mcp import session_facts as sf
from aidc_mcp import transcript as ts
from aidc_mcp.service import common as com
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import made
from aidc_mcp.service import sending as snd
from aidc_mcp.service import state as ss
from aidc_mcp.service import turns as tn

#: how long `aidc kill` may take: the audit's last sweep, then every container's stop
KILL_TIMEOUT_S = 300.0
#: how long the webhook of an ended session stays open for a reply that finished just before
#: the end: past the longest a reply is held back (turns.STOP_HOOK_WAIT_S)
LAST_REPLY_S = tn.STOP_HOOK_WAIT_S + 60
#: how many of a tree's changed paths an answer names
PATHS_NAMED = 20


async def end(name: str, stop_work: bool = False, discard_changes: bool = False, *,
              announce: Callable[[], Awaitable[None]]) -> dict[str, Any]:
    """The session_end tool's work. tearstools/ holds the tool (its schema and description),
    authz.py the scope guard around it; the taint is read here, since a session whose taint
    cannot be read is refused too."""
    # Under the send lock from the first check to the last step, so no prompt goes in or is
    # queued meanwhile, and a second call waits and then finds the session ended. A task of its
    # own: a caller that goes away does not leave a removal half recorded, nor out of the audit log.
    async def run() -> dict[str, Any]:
        answer: dict[str, Any] = {"ok": False, "error_code": "internal"}
        try:
            async with ss.session_send_locks.setdefault(name, asyncio.Lock()):
                answer = await _end(name, stop_work, discard_changes, announce)
            return answer
        finally:
            audit.log_event("tool_call", tool="session_end", session=name, ok=answer["ok"],
                            error_code=answer.get("error_code", ""), stop_work=stop_work,
                            discard_changes=discard_changes)

    task = com.background_task(run(), session=name, task="session_end")
    ss.background_tasks.add(task)
    task.add_done_callback(ss.background_tasks.discard)
    ended: dict[str, Any] = await asyncio.shield(task)
    return ended


async def _end(name: str, stop_work: bool, discard_changes: bool,
               announce: Callable[[], Awaitable[None]]) -> dict[str, Any]:
    container = backend.target(name)
    session, _, place = name.partition("@")
    by_hand = f"aidc kill {session}" + (f" --on {place}" if place else "")
    row = made.row_of(name)
    state, instance = await tn.session_instance(name)
    if row is not None and row.get("ending") and (
            state == tn.SESSION_GONE
            or (row.get("ended_at") and state == tn.SESSION_EXISTS
                and instance == row["instance"])):
        if not row.get("ended_at"):
            # The server stopped between the removal and writing it down.
            row = await _finish(name, row, announce)
        return com.envelope_ok({"status": "already_ended", **_left(name, row)})
    if state == tn.SESSION_GONE:
        return com.envelope_err(f"There is no session named '{name}'. Check session_list.",
                                code="no_such_session")
    if state == tn.SESSION_UNKNOWN:
        return com.envelope_err(f"whether the session '{name}' exists could not be told; nothing "
                                "was removed. Try again.", code="session_unknown")
    if row is None or row["instance"] != instance:
        return com.envelope_err(
            f"The session '{name}' was not made by this server's session_create, so it is not "
            f"this tool's to end. A person ends it, with: {by_hand}",
            code="not_created_here")

    # A removal that failed half way left a session nothing can be read from any more: it had
    # passed every check, and only its taint is asked again.
    there = places.elsewhere(name)
    half_removed = not there and bool(row.get("ending")) and (await sf.run_backend(
        *backend.exec_args(container, ["true"], user=backend.SESSION_USER))).returncode != 0
    try:
        taint = await sf.read_taint(name)
    except sf.TaintUnknown as exc:
        if not half_removed:
            return com.envelope_err(
                f"whether the session '{name}' is tainted could not be read "
                f"({str(exc)[:200]}); nothing was removed. If it stays so, a person ends it, "
                f"with: {by_hand}", code="taint_unknown")
        taint = None
    if taint is not None:
        return com.envelope_err(
            f"The session '{name}' is tainted ({taint['trigger']}). Only a person ends it, once "
            f"they have looked at why, with: {by_hand}", {"tainted": taint},
            code="tainted")

    working = ""
    await snd.load_persisted_queue(container, name)
    waiting = list(ss.pending_sends.get(name, []))
    if not half_removed:
        working = await _working(container, name)
        if working and not stop_work:
            return com.envelope_err(
                f"The session '{name}' {working}; nothing was removed. stop_work=true ends it "
                "anyway.", {"why": working, "prompts_waiting": len(waiting)},
                code="turn_running")
        if waiting and not stop_work:
            return com.envelope_err(
                f"{len(waiting)} prompt(s) still wait to go into the session '{name}'; nothing "
                "was removed. stop_work=true drops them and ends it.",
                {"prompts": [_prompt(q) for q in waiting]}, code="prompts_waiting")
        try:
            # On another machine, or with no container, the folder is the user's own and stays.
            uncommitted, left = ([], _folder_of(await places.look(name))) if there \
                else await _work_of(name, row["made_at"])
        except (repo.RepoRefusal, OSError) as exc:
            return com.envelope_err(
                f"whether the session '{name}' left work behind could not be read ({exc}); "
                "nothing was removed. Try again.", code="session_unknown")
        if uncommitted and not discard_changes:
            return com.envelope_err(
                f"The session '{name}' has changes it has not committed; nothing was removed. "
                "Have it commit them, or discard_changes=true ends it anyway.",
                {"uncommitted": uncommitted}, code="uncommitted_changes")
        # Written before the removal, so a repeat after a lost answer, or a server that
        # stopped, still knows what was there.
        row = {**row, "ending": {**left, "uncommitted": uncommitted, "was_working": working}}
        made.update(name, row)

    result = await _kill_there(name) if there else await asyncio.to_thread(
        com.run_cli, ["kill", name], KILL_TIMEOUT_S)
    if result["exit"] != 0 and (await tn.session_instance(name))[0] != tn.SESSION_GONE:
        return com.envelope_err(
            f"aidc kill {name} failed: "
            f"{(result['stderr'] or result['stdout']).strip()[-500:] or result['exit']}",
            result, code="cli_failed")
    dropped = [_prompt(q) for q in ss.pending_sends.get(name, [])]
    row = await _finish(name, row, announce)
    return com.envelope_ok({"status": "ended", **_left(name, row), "dropped": dropped,
                            "log": (result["stdout"] + result["stderr"]).strip()})


async def _kill_there(name: str) -> dict[str, Any]:
    """`aidc kill` by the aidc of the machine the session is on."""
    session, where = places.split(name)
    place = places.place_of(where)
    try:
        if place is None:
            raise places.PlaceError(f"{where} is not turned on for this server")
        said = await places.ask(place, ["kill", session], limit=KILL_TIMEOUT_S)
    except places.PlaceError as exc:
        return {"exit": 1, "stdout": "", "stderr": str(exc)}
    finally:
        places.forget(name)
    return {"exit": 0, "stdout": said, "stderr": ""}


def _folder_of(seen: places.Look) -> dict[str, Any]:
    return {"repo": seen.repo or None, "git_dir": None, "branch": None, "commit": "",
            "branches": [], "readable": False,
            "unreadable": "the folder is on another machine, or the user's own, and was not "
                          "looked into: it is as the session left it"}


def _prompt(q: ts.QueuedPrompt) -> dict[str, Any]:
    return {"prompt_id": q.prompt_id, **({"request_key": q.request_key} if q.request_key else {})}


def _left(name: str, row: dict[str, Any]) -> dict[str, Any]:
    """What an answer says of a session that has ended."""
    left = row["ending"]
    return {"session": name, "ended_at": row["ended_at"], "repo": left["repo"],
            "branch": left["branch"], "branches": left["branches"],
            "branches_readable": left["readable"],
            **({"branches_note": left["unreadable"]} if left["unreadable"] else {}),
            "uncommitted": left["uncommitted"], "was_working": left["was_working"]}


async def _finish(name: str, row: dict[str, Any],
                  announce: Callable[[], Awaitable[None]]) -> dict[str, Any]:
    """The session is gone: write it down, tell the conversations whose prompts it never
    took, and close its webhook once its last reply has had time to go out."""
    row = {**row, "ended_at": ts.now_iso()}
    made.update(name, row)
    dropped = ss.pending_sends.pop(name, [])
    if dropped:
        snd.abandon_queue(name, dropped)
    else:
        ss.forget_session_send_state(name)
    snd.persist_queue(name)
    com.session_changed(name)
    watcher, there = ss.session_watchers.get(name), places.elsewhere(name)
    if watcher is not None:
        async def close() -> None:
            await asyncio.sleep(LAST_REPLY_S)
            state, instance = await tn.session_instance(name)
            again = state == tn.SESSION_EXISTS and not made.just_ended(name, instance)
            if ss.session_watchers.get(name) is watcher and not again:
                await dlv.unwatch(name, announce=announce)
                if there:
                    await asyncio.to_thread(places.clear_away, name)
        com.fire(close(), session=name, task="ended_session_watcher")
    elif there:
        await asyncio.to_thread(places.clear_away, name)
    return row


async def _working(container: str, name: str) -> str:
    """What the session is in the middle of, or "". Not being able to tell counts."""
    state = await tn.session_state(container, name)
    if state.claude_running and state.turn == tn.TURN_RUNNING:
        return "is working on a turn"
    if state.claude_running and state.turn != tn.TURN_IDLE:
        return f"may be working on a turn: whether it is could not be told ({state.why})"
    if places.elsewhere(name):
        return ""   # no headless run is ever started there
    found = await headless.container_runs(container)
    if headless.merge(name, found):
        return "is running a headless prompt"
    if found is None:
        return "may be running a headless prompt: its processes could not be read"
    return ""


async def _work_of(name: str, made_at: str) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """What the session has not committed, one entry per working tree, and what is kept of its
    repository: where it is, the branch it was on, and its branches not on GitHub.

    The working trees are the session's repository folder, the repository's other working trees
    its transcripts name, and every other one Claude worked in. The repository's remaining
    trees are other people's or other sessions' (on the cluster they share the user's disk).

    :raises repo.RepoRefusal: when any of it cannot be read"""
    start = await sf.repo_path(name)
    if start is None:
        raise repo.RepoRefusal("command_failed", "its dev container did not answer")
    folders, said = await asyncio.to_thread(
        _transcripts_say, ss.mirror_of(name), made_at)
    left: dict[str, Any] = {"repo": None, "git_dir": None, "branch": None, "commit": "",
                            "branches": [], "readable": False, "unreadable": ""}
    at = await repo.top_of(name, start)
    trees = await repo.worktrees(name, at) if at else []
    mine = [at] if at else []
    latest = ""
    for folder in folders:
        tree = max((t for t in trees if f"{folder}/".startswith(f"{t}/")), key=len, default="") \
            or await repo.top_of(name, folder)
        if not tree:
            continue
        latest = tree
        if tree not in trees:
            trees += await repo.worktrees(name, tree)
        if tree not in mine:
            mine.append(tree)
    # Started in no repository (a cluster session may be): the last one it worked in is its own.
    at = at or latest
    if not at:
        return [], left
    mine += [tree for tree in trees if tree not in mine and said(tree, start)]
    uncommitted = []
    for tree in mine:
        paths = await repo.uncommitted(name, tree, trees)
        if paths:
            uncommitted.append({"tree": tree, "changes": len(paths), "paths": paths[:PATHS_NAMED]})

    found = await repo.unpushed(name, at)
    if found is None:
        raise repo.RepoRefusal("command_failed", f"{at} is no longer a repository")
    git_dir, branches = found
    try:
        commit = await repo.commit_of(name, at, "HEAD")
    except repo.RepoRefusal as exc:
        if exc.code != "not_found":
            raise
        commit = ""   # no commit yet
    left.update(repo=at, git_dir=git_dir, branch=await repo.current_branch(name, at),
                commit=commit, branches=branches)
    if commit:
        try:
            await repo.commit_of(name, repo.EndedRepo(at, git_dir, left["branch"], commit), "HEAD")
            left["readable"] = True
        except repo.RepoRefusal as exc:
            left["unreadable"] = str(exc)
    return uncommitted, left


_CWD = re.compile(r'"cwd":\s*("(?:[^"\\]|\\.)*")')


def _transcripts_say(folder: Path, since: str) -> tuple[list[str], Callable[[str, str], bool]]:
    """From the session's own transcripts: the folders Claude worked in, the latest last, and
    whether they name a working tree, in full or from the repository. One last written before
    `since` is an earlier session's of the same name (some minutes are allowed for clocks)."""
    oldest = datetime.fromisoformat(since).timestamp() - 300
    texts = [p.read_text(encoding="utf-8", errors="replace")
             for p in sorted((p for p in folder.glob("*.jsonl")
                              if p.is_file() and not p.is_symlink()
                              and p.stat().st_mtime >= oldest),
                             key=lambda p: p.stat().st_mtime)]
    folders: dict[str, None] = {}
    for text in texts:
        for quoted in _CWD.findall(text):
            try:
                cwd = json.loads(quoted)
            except ValueError:
                continue
            folders.pop(cwd, None)
            folders[cwd] = None

    def said(tree: str, repo_dir: str) -> bool:
        names = (json.dumps(n, ensure_ascii=False)[1:-1]
                 for n in (tree, posixpath.relpath(tree, repo_dir)))
        return any(n in text for n in names for text in texts)
    return list(folders), said
