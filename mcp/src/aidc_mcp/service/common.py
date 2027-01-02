"""What every part of the service uses: background tasks, the aidc CLI runner, and the
result envelope with its closed set of error codes (design 10 D6).

No MCP types here (test_service_boundary): the tools in tearstools/ adapt it.
"""

from __future__ import annotations

import asyncio
import os
import re
import signal
import subprocess
from collections.abc import Awaitable, Callable
from typing import Any

from aidc_mcp import audit, backend, observability
from aidc_mcp.service import state as ss

AIDC = os.environ.get("AIDC_CLI", "/aidc/scripts/aidc")



def background_task(coro: Any, **log_context: str) -> asyncio.Task[Any]:
    """Start a coroutine as a task of its own, in a fresh log context holding only
    `log_context`, never the context of the tool call that starts it (its correlation id,
    tool name and span end with the call). Every task the service starts goes through here."""
    return asyncio.create_task(coro, context=observability.background_context(**log_context))


def fire(coro: Any, **log_context: str) -> None:
    """Run a coroutine in the background (background_task), keeping a reference so it is
    not collected. server.py starts the resume task with it."""
    task = background_task(coro, **log_context)
    ss.background_tasks.add(task)
    task.add_done_callback(ss.background_tasks.discard)


def session_changed(name: str) -> None:
    """Tell the listeners that what session `name`'s status shows may have changed: a
    prompt went in, a turn was delivered, the session was created or interrupted. A
    listener that fails is logged; the service's work goes on."""
    for listener in list(ss.session_change_listeners):
        try:
            listener(name)
        except Exception as exc:  # prawduct:allow prawduct/broad-except -- a notice only
            audit.log_event("session_change_notify_failed", session=name,
                            error_type=type(exc).__name__, error=repr(exc))


def run_cli(args: list[str], timeout: float = 60.0) -> dict[str, Any]:
    """Run `aidc <args>` synchronously, capture stdout/stderr/exit."""
    cmd = [AIDC, *backend.cli_args(args)]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return {
            "exit": proc.returncode,
            "stdout": proc.stdout,
            "stderr": proc.stderr,
        }
    except subprocess.TimeoutExpired as exc:
        return {"exit": -1, "stdout": exc.stdout or "", "stderr": f"timeout after {timeout}s"}
    except FileNotFoundError:
        return {"exit": -1, "stdout": "", "stderr": f"aidc CLI not found at {AIDC}"}


# A GitHub repo as session_create (on a cluster) and repo_add take it: owner/name, the group, or
# its https URL.
GITHUB_REPO = re.compile(
    r"(?:https://github\.com/)?([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+?)(?:\.git)?/?")
# How long a CLI told to stop has to clean up before it is killed.
STOP_WAIT_SECONDS = 20.0


async def run_cli_streaming(
    args: list[str], progress: Callable[[str], Awaitable[Any]], phase_keywords: dict[str, str],
    *, timeout: float | None = None,
) -> dict[str, Any]:
    """Run aidc CLI with live progress notifications.

    `phase_keywords` maps substrings-in-output to progress phase names.
    Whenever a stdout/stderr line contains a key, `progress` is called with
    the corresponding name and the line (the MCP tool passes its Context's info).
    After `timeout` seconds the CLI and all it started are told to stop (its scripts clean
    up on TERM), then killed; exit is -1 then.
    """
    cmd = [AIDC, *backend.cli_args(args)]
    audit.log_event("cli_exec_streaming", argv=cmd)
    proc = await asyncio.create_subprocess_exec(
        *cmd,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,  # merge streams to keep order
        start_new_session=timeout is not None,  # a group of its own, to stop as one
    )
    out_chunks: list[str] = []
    assert proc.stdout is not None
    try:
        async with asyncio.timeout(timeout):
            async for raw in proc.stdout:
                line = raw.decode("utf-8", errors="replace").rstrip("\n")
                out_chunks.append(line)
                for needle, phase in phase_keywords.items():
                    if needle in line:
                        try:
                            await progress(f"{phase}: {line}")
                        except Exception:  # prawduct:allow prawduct/broad-except -- cosmetic
                            pass
                        break
            rc = await proc.wait()
    except TimeoutError:
        await _stop_group(proc)
        out_chunks.append(f"stopped: not finished after {timeout:.0f}s")
        rc = -1
    return {"exit": rc, "stdout": "\n".join(out_chunks), "stderr": ""}


async def _stop_group(proc: asyncio.subprocess.Process) -> None:
    """Stop a process started in a session of its own, with all it started: TERM, then KILL."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            break
        try:
            await asyncio.wait_for(proc.wait(), STOP_WAIT_SECONDS)
        except TimeoutError:
            continue
        break


def envelope_ok(data: Any = None) -> dict[str, Any]:
    out: dict[str, Any] = {"ok": True}
    if data is not None:
        out["data"] = data
    return out


# Machine-readable failure kinds, so a caller can decide "tell the person, no retry"
# from "try once more" without matching the prose in `error`. Every failure envelope
# carries one; adding a code is a contract change agreed with the orchestrator side.
# Each code's description is what the MCP face registers it with (TRS-05), so a
# client's documentation of the codes says the same as this table.
ERROR_CODE_DESCRIPTIONS: dict[str, str] = {
    "no_such_session": "the session's container does not exist",
    "request_key_reused": ("session_send: this request_key was already sent to the session "
                           "with another prompt; nothing was sent"),
    "not_created_here": ("session_end: this server's session_create did not make the session; "
                         "only a person ends it"),
    "taint_unknown": "session_end: whether the session is tainted could not be read",
    "turn_running": ("session_end: the session is working on a turn or a headless run, or "
                     "whether it is could not be told; stop_work ends it anyway"),
    "prompts_waiting": ("session_end: prompts sent to the session still wait to go in; "
                        "stop_work drops them"),
    "uncommitted_changes": ("session_end: the session has changes it has not committed; "
                            "discard_changes ends it anyway"),
    "session_unknown": ("session_end: whether the session exists could not be told, or whether "
                        "it left work behind; nothing was removed"),
    "branches_unreadable": ("a repository tool, once the session has ended: the user's git "
                            "container could not read the session's repository"),
    "queue_full": "too many prompts already waiting; the session is wedged",
    "out_of_scope": "a scoped server refusing another session",
    "create_not_allowed": "session_create or repo_add on a scoped server",
    "not_there": ("the session has no container, or is on another machine, and the call needs "
                  "the container from here: no retry helps"),
    "claude_not_logged_in": ("session_send: Claude Code in the session has no login and would "
                             "answer nothing; nothing was sent"),
    "invalid_argument": "a required argument is missing or invalid",
    "invoke_busy": "session_invoke(_async): a headless run is already going there",
    "session_paused": ("session_invoke(_async): the session's Claude account is at its hard "
                       "limit and no other has room"),
    "repo_not_allowed": "repo_add: the user's mcp.repo_add does not list the repo",
    "path_in_use": "repo_add: another repo or other files are where the repo would go",
    "encryption_required": ("repo_add: the repo needs encrypted storage and the user's is not "
                            "shown to be, or whether it needs it could not be told"),
    "repo_unreadable": ("repo_add: the git container could not fetch the repo (its GitHub login "
                        "cannot read it, or there is no such repo)"),
    "git_container_down": "repo_add: the user's git container is not running",
    "not_configured": "the aidc config lacks what the call needs (callback_url)",
    "cli_failed": "an aidc CLI call exited non-zero",
    "command_failed": "a command inside the session failed (file_get, claude, ...)",
    "timeout": "a command inside the session ran out of time",
    "session_not_ready": "session_mcp_set: the session's first start has not finished",
    "no_reply": "session_resend: nothing completed to resend",
    "callback_failed": "session_resend: the POST to the orchestrator failed",
    "not_found": "a file or directory the call reads is missing",
    "path_not_allowed": "session_create: a path outside what the operator exposed",
    "tainted": "the session is tainted: nothing more is put into it",
    "outside_repo": "a path that leaves the session's repository",
    "session_outdated": ("the session predates aidc 2.0's hook events; kill it and create "
                         "it again (the git agent: rebuild its image and set it up again)"),
    "git_answer_unclear": ("session_send to the git agent asking about a git request: the "
                           "answer is not plainly Approve or Deny; nothing was sent"),
    "git_request_ambiguous": ("session_send to the git agent: its question names several git "
                              "requests; nothing was approved or sent"),
    "git_request_not_waiting": ("session_send to the git agent: the text is a git answer "
                                "(Approve or Deny) and no question of the agent's is open, so "
                                "no request waits for it; nothing was sent"),
    "git_request_not_named": ("session_send to the git agent: the text is a git answer "
                              "(Approve or Deny) and the agent's open question names no git "
                              "request id that could be read; nothing was approved or sent"),
    "git_approvals_off": ("session_send to the git agent: the user lets no orchestrator decide "
                          "git requests (git.orchestrator_approve is false); a person decides "
                          "it, and nothing was approved, denied or sent"),
    "git_requests_unreadable": ("session_send to the git agent: its waiting git requests "
                                "could not be read; nothing was approved or sent"),
    "git_transcript_unreadable": ("session_send to the git agent: the text is a git answer, "
                                  "and neither its transcript nor its screen could be read, "
                                  "so whether a question is open cannot be told; nothing was "
                                  "approved or sent"),
}
ERROR_CODES = frozenset(ERROR_CODE_DESCRIPTIONS)

# The codes whose call, made again unchanged, can succeed later (design-10 D6's Retryable
# column): an aidc CLI call that failed is transient, a headless run that is busy ends, a
# paused session goes on, a
# session's state or taint that could not be read is read again, and
# the git container's request list, or the git agent's transcript, read again can answer.
# Every other code meets the same refusal until something changes.
RETRYABLE_ERROR_CODES = frozenset({"cli_failed", "invoke_busy", "session_paused",
                                   "session_unknown",
                                   "taint_unknown", "git_requests_unreadable",
                                   "git_transcript_unreadable"})


def envelope_err(error: str, data: Any = None, *, code: str) -> dict[str, Any]:
    out: dict[str, Any] = {"ok": False, "error": error, "error_code": code}
    if data is not None:
        out["data"] = data
    return out
