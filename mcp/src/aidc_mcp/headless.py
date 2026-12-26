"""Headless `claude --print` runs in a session: session_invoke and session_invoke_async.

2026-10-22, the orchestrator: two such runs were still going 23 and 9 minutes after their
callers gave up, both editing the same spec file, and nothing the orchestrator could
call showed them. So every run the MCP starts is tagged, inside the container, with an
environment variable naming it (RUN_ENV). Every process the run starts inherits it,
which is what lets the MCP find and stop the whole process tree in the container,
not only its own `docker exec`. The MCP also lists the runs it started, and reads the
container for `claude --print` processes, so a run left over from before an MCP
restart (or started by anything else) is shown as well.

A headless run never resumes the session's conversation: the MCP passes
AIDC_CLAUDE_RESUME=false, which every image's aidc-claude wrapper honours, and the
wrapper itself no longer adds --continue to a --print run.
"""

from __future__ import annotations

import asyncio
import json
import secrets
import time
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import Any

from aidc_mcp import backend
from aidc_mcp import turns_view as tv

RUN_ENV = "AIDC_HEADLESS_RUN"
PROMPT_PREVIEW = 120
# How long a stopped run's processes get to exit on SIGTERM before SIGKILL.
_TERM_GRACE_S = 3


@dataclass
class Run:
    """A headless run this MCP process started."""

    run_id: str
    session: str
    tool: str
    prompt: str
    started_at: float = field(default_factory=time.time)
    # Set when it is stopped (stop), so one stopped before its docker exec started is
    # never started.
    stopped: bool = False


# In memory only: a run's own task is what reports it, and that task does not survive
# a restart either. The container is the durable record (container_runs).
_runs: dict[str, Run] = {}


def new_run(session: str, tool: str, prompt: str) -> Run:
    run = Run(run_id=f"{tool}-{secrets.token_hex(6)}", session=session, tool=tool,
              prompt=prompt)
    _runs[run.run_id] = run
    return run


def forget(run: Run) -> None:
    _runs.pop(run.run_id, None)


def runs_of(session: str) -> list[Run]:
    return [r for r in _runs.values() if r.session == session]


def exec_argv(container: str, run: Run) -> list[str]:
    """The exec that starts `run`: fresh (no --continue), and tagged."""
    return backend.exec_argv(container, ["aidc-claude", "--print", run.prompt], user="vscode",
                             env={"AIDC_CLAUDE_RESUME": "false", RUN_ENV: run.run_id})


def _iso(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, UTC).isoformat(timespec="seconds").replace(
        "+00:00", "Z")


def _preview(prompt: str) -> str:
    return tv.redact(" ".join(prompt.split()))[:PROMPT_PREVIEW]


def tracked(session: str) -> list[dict[str, Any]]:
    """The runs this MCP started in `session` and has not seen end, for a caller."""
    return [_record(r) for r in sorted(runs_of(session), key=lambda r: r.started_at)]


def _record(run: Run, pid: int | None = None) -> dict[str, Any]:
    return {"run_id": run.run_id, "started_at": _iso(run.started_at), "tool": run.tool,
            "prompt": _preview(run.prompt), "pid": pid, "orphan": False}


# Lists every `claude --print` (or `-p`) process in the container as NUL-separated
# records: pid, seconds running, the RUN_ENV value ("" when untagged), the prompt.
# Read from /proc so the prompt is the exact argument, not ps's lossy rendering.
_LIST_SCRIPT = r'''
for d in /proc/[0-9]*; do
  mapfile -d '' -t a < "$d/cmdline" 2>/dev/null || continue
  [ "${#a[@]}" -gt 1 ] && [ "${a[0]##*/}" = claude ] || continue
  p="" found=0
  for ((i = 1; i < ${#a[@]}; i++)); do
    if [ "${a[i]}" = --print ] || [ "${a[i]}" = -p ]; then found=1; p="${a[i+1]:-}"; break; fi
  done
  [ "$found" = 1 ] || continue
  run=""
  if mapfile -d '' -t e < "$d/environ" 2>/dev/null; then
    for v in "${e[@]}"; do
      case "$v" in "$RUN_ENV="*) run="${v#"$RUN_ENV="}" ;; esac
    done
  fi
  pid="${d#/proc/}"
  et="$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')"
  printf '%s\0%s\0%s\0%s\0' "$pid" "${et:-0}" "$run" "$p"
done
'''

# Signals the pids in the array `pids`: SIGTERM, then SIGKILL for any left after the
# grace ($2 s). Prints the pids it signalled, one per line. Shared by both stop scripts.
_TERM_THEN_KILL = r'''
kill -TERM "${pids[@]}" 2>/dev/null
alive=("${pids[@]}")
for _ in $(seq "$2"); do
  sleep 1
  left=()
  for p in "${alive[@]}"; do kill -0 "$p" 2>/dev/null && left+=("$p"); done
  alive=("${left[@]}")
  [ "${#alive[@]}" -eq 0 ] && break
done
[ "${#alive[@]}" -gt 0 ] && kill -KILL "${alive[@]}" 2>/dev/null
printf '%s\n' "${pids[@]}"
'''

# Stops every process carrying RUN_ENV=$1.
_KILL_SCRIPT = r'''
want="$RUN_ENV=$1"
pids=()
for d in /proc/[0-9]*; do
  mapfile -d '' -t e < "$d/environ" 2>/dev/null || continue
  for v in "${e[@]}"; do
    if [ "$v" = "$want" ]; then pids+=("${d#/proc/}"); break; fi
  done
done
[ "${#pids[@]}" -eq 0 ] && exit 0
''' + _TERM_THEN_KILL

# Stops the process $1 and every process below it: for a headless claude that carries
# no RUN_ENV (one started before this server tagged its runs).
_KILL_TREE_SCRIPT = r'''
pids=("$1")
while :; do
  more=()
  while read -r pid ppid; do
    for p in "${pids[@]}"; do
      if [ "$ppid" = "$p" ]; then
        case " ${pids[*]} ${more[*]} " in *" $pid "*) ;; *) more+=("$pid") ;; esac
      fi
    done
  done < <(ps -eo pid=,ppid=)
  [ "${#more[@]}" -eq 0 ] && break
  pids+=("${more[@]}")
done
kill -0 "$1" 2>/dev/null || exit 0
''' + _TERM_THEN_KILL


class BackendFailed(RuntimeError):
    """The backend's program (docker or kubectl) could not run the command in the container:
    it could not be started, did not answer in time, or exited non-zero. The message says
    which."""


async def _backend(*args: str, timeout: float = 20.0) -> bytes:
    """The command's stdout. :raises BackendFailed: on any failure, with its stderr."""
    try:
        proc = await asyncio.create_subprocess_exec(
            backend.program(), *args, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE)
    except OSError as exc:
        raise BackendFailed(f"{backend.program()} could not be started: {exc}") from exc
    try:
        out, err = await asyncio.wait_for(proc.communicate(), timeout=timeout)
    except TimeoutError as exc:
        proc.kill()
        await proc.wait()
        raise BackendFailed(f"{backend.program()} did not answer within {timeout:.0f} s") from exc
    if proc.returncode:
        said = err.decode("utf-8", errors="replace").strip()[:300]
        raise BackendFailed(f"{backend.program()} exited {proc.returncode}: {said or 'no message'}")
    return out


def parse_listing(raw: bytes, now: float) -> list[dict[str, Any]]:
    """_LIST_SCRIPT's output as {pid, started_at, run_id, prompt} records."""
    fields = raw.decode("utf-8", errors="replace").split("\0")
    out: list[dict[str, Any]] = []
    for i in range(0, len(fields) - 3, 4):
        pid, secs, run_id, prompt = fields[i:i + 4]
        if not pid.isdigit():
            continue
        try:
            started = now - float(secs or 0)
        except ValueError:
            started = now
        out.append({"pid": int(pid), "started_at": started, "run_id": run_id,
                    "prompt": prompt})
    return out


async def container_runs(container: str) -> list[dict[str, Any]] | None:
    """Every headless claude process in the container, or None when docker could not
    say (the container is down, paused, or docker did not answer)."""
    try:
        out = await _backend(*backend.exec_args(container, ["bash", "-c", _LIST_SCRIPT],
                                               user="vscode", env={"RUN_ENV": RUN_ENV}))
    except BackendFailed:
        return None
    return parse_listing(out, time.time())


#: What the account broker leaves in the session's Claude config dir while its account is at its
#: hard limit ({why, until_s}; broker/claude-broker.sh). The session's own hook waits on it
#: (.devcontainer/claude-usage.sh hold), a headless run's too.
_PAUSED_SCRIPT = 'cat -- "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.aidc-paused" 2>/dev/null || true'


async def paused_why(container: str) -> str:
    """Why the session's Claude is paused, or "" when it is not, or that could not be read (a
    run that starts all the same is held by the session itself)."""
    try:
        out = await _backend(*backend.exec_args(container, ["bash", "-c", _PAUSED_SCRIPT],
                                                user="vscode"))
        doc = json.loads(out)
    except (BackendFailed, ValueError):
        return ""
    if not isinstance(doc, dict) or not isinstance(doc.get("until_s"), int | float):
        return ""
    why = doc.get("why")
    return why if isinstance(why, str) and doc["until_s"] > time.time() else ""


def merge(session: str, found: list[dict[str, Any]] | None) -> list[dict[str, Any]]:
    """What session_status shows as headless_runs: each process found in the container,
    marked orphan when no request of this MCP is waiting on it, plus each run this MCP
    started that the container does not show (yet, or docker could not say)."""
    mine = {r.run_id: r for r in runs_of(session)}
    out: list[dict[str, Any]] = []
    for proc in found or []:
        run = mine.pop(proc["run_id"], None) if proc["run_id"] else None
        if run is not None:
            out.append(_record(run, proc["pid"]))
            continue
        tool = proc["run_id"].rsplit("-", 1)[0] if proc["run_id"] else None
        out.append({"run_id": proc["run_id"] or None, "started_at": _iso(proc["started_at"]),
                    "tool": tool, "prompt": _preview(proc["prompt"]), "pid": proc["pid"],
                    "orphan": True})
    out += [_record(r) for r in mine.values()]
    return sorted(out, key=lambda r: r["started_at"])


async def stop(container: str, run: Run) -> list[int]:
    """Stop every process of `run` in the container, and mark it stopped so a run not
    started yet never starts. The pids signalled; [] when none was found (it had ended,
    or had not started). :raises BackendFailed: when the stop could not be carried out."""
    run.stopped = True
    return await stop_tagged(container, run.run_id)


async def stop_tagged(container: str, run_id: str) -> list[int]:
    """Stop every process in the container carrying RUN_ENV=run_id.
    :raises BackendFailed:"""
    out = await _backend(*backend.exec_args(
        container, ["bash", "-c", _KILL_SCRIPT, "kill-run", run_id, str(_TERM_GRACE_S)],
        user="vscode", env={"RUN_ENV": RUN_ENV}), timeout=_TERM_GRACE_S + 20.0)
    return _pids(out)


async def stop_tree(container: str, pid: int) -> list[int]:
    """Stop the process `pid` in the container and everything below it.
    :raises BackendFailed:"""
    out = await _backend(*backend.exec_args(
        container, ["bash", "-c", _KILL_TREE_SCRIPT, "kill-tree", str(pid), str(_TERM_GRACE_S)],
        user="vscode"), timeout=_TERM_GRACE_S + 20.0)
    return _pids(out)


def _pids(out: bytes) -> list[int]:
    return [int(p) for p in out.decode().split() if p.isdigit()]
