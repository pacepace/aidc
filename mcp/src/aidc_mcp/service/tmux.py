"""The session's tmux: pane captures, the foreground command, keys and pastes.

No MCP types here (test_service_boundary): the tools in tearstools/ adapt it.
"""

from __future__ import annotations

import asyncio
import json
from collections.abc import Awaitable

from aidc_mcp import backend
from claude_terminal import driver

SESSION_WINDOW = "claude"


# Foreground pane commands that mean Claude is NOT running (a bare shell / idle).
_SHELL_COMMANDS = frozenset({"bash", "sh", "zsh", "fish", "dash", ""})


async def _killed_on_cancel[T](proc: asyncio.subprocess.Process, wait: Awaitable[T]) -> T:
    """Await `wait` (the process's wait or communicate); when the caller gives up on it (a
    timeout around the call cancels it), kill the process and reap it, as gitapprove's
    _holder does, rather than leave the exec running."""
    try:
        return await wait
    except asyncio.CancelledError:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
        raise


async def tmux_exec(container: str, args: list[str]) -> int:
    """Run a tmux command inside the container as vscode user. Returns exit code. A
    timeout around the call kills the exec."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, ["tmux", *args], user="vscode"),
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.DEVNULL,
    )
    return await _killed_on_cancel(proc, proc.wait())


#: the file and the command whose presence says a session's Claude runs aidc's hooks (MCP-46)
MANAGED_SETTINGS = "/etc/claude-code/managed-settings.json"
HOOK_COMMAND = "aidc-hook-event"


async def hooks_installed(container: str) -> bool | None:
    """Whether the session's Claude Code runs aidc's hooks: its managed settings name the
    hook command. None when the session could not be asked: the exec itself failing (the
    container not running, docker or kubectl not answering) exits 1 just as grep's "no
    match" does, so the command prints grep's own status and no output is "could not say"."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, [
            "sh", "-c", 'grep -qF "$1" "$2"; echo "grep:$?"', "sh", HOOK_COMMAND,
            MANAGED_SETTINGS]),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    out, _ = await proc.communicate()
    return hooks_answer(out.decode("utf-8", errors="replace"))


def hooks_answer(output: str) -> bool | None:
    """hooks_installed's reading of what the probe printed."""
    status = output.strip().rpartition("grep:")[2] if "grep:" in output else ""
    if status == "0":
        return True
    if status in ("1", "2"):   # no match, or no settings file at all
        return False
    return None


#: The account files in the session's Claude config dir: the broker writes the account it gave
#: the session (first line of .aidc-account), and the StopFailure rate_limit hook
#: (.devcontainer/claude-usage.sh) the account a limit was hit on ({account, at_s, kind}).
ACCOUNT_FILE = ".aidc-account"
LIMIT_FILE = ".aidc-limit.json"
_PROBE_DONE = "aidc-probe:ok"
_ACCOUNTS_PROBE = (
    'd="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; '
    'a=$(head -n1 -- "$d/$1") && l=$(cat -- "$d/$2") && '
    'printf "%s\\n%s\\n%s\\n" "$a" "$l" "$3"')


async def limit_accounts(container: str) -> tuple[str, dict] | None:
    """The account the broker gave the session now and the session's last limit record, read
    in one exec as user vscode from its Claude config dir (CLAUDE_CONFIG_DIR on both backends).
    None when either cannot be read or the exec fails: the probe prints its closing line only
    when both reads succeeded, so a failed exec (no output) is never taken for an answer. A
    timeout around the call kills the exec."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, ["sh", "-c", _ACCOUNTS_PROBE, "sh", ACCOUNT_FILE,
                                       LIMIT_FILE, _PROBE_DONE], user="vscode"),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    out, _ = await _killed_on_cancel(proc, proc.communicate())
    return limit_accounts_answer(out.decode("utf-8", errors="replace"))


def limit_accounts_answer(output: str) -> tuple[str, dict] | None:
    """limit_accounts' reading of what the probe printed: (account now, limit record)."""
    lines = output.rstrip("\n").split("\n")
    if len(lines) < 3 or lines[-1] != _PROBE_DONE:
        return None
    try:
        record = json.loads("\n".join(lines[1:-1]))
    except ValueError:
        return None
    if not isinstance(record, dict):
        return None
    return lines[0].strip(), record


async def capture_screen(container: str, window: str) -> str:
    """The visible pane with its escape sequences (-e), wrapped lines joined (-J). A
    timeout around the call kills the exec."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, ["tmux", "capture-pane", "-t", f"main:{window}", "-p",
                                       "-e", "-J"], user="vscode"),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    stdout, _ = await _killed_on_cancel(proc, proc.communicate())
    return stdout.decode("utf-8", errors="replace")


async def has_login(container: str) -> bool:
    """Whether a login of Claude's is on the session's disk (driver.keeps_login)."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, ["sh", "-c", driver.HAS_LOGIN], user="vscode"),
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.DEVNULL,
    )
    return await _killed_on_cancel(proc, proc.wait()) == 0


async def _pane_current_command(container: str, window: str) -> str:
    """Return the current foreground command name running in a tmux pane."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, ["tmux", "display-message", "-t", f"main:{window}", "-p",
                                       "#{pane_current_command}"], user="vscode"),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    stdout, _ = await proc.communicate()
    return stdout.decode().strip().lower()


async def _window_exists(container: str, window: str) -> bool:
    """Return True if a tmux window with the given name exists in the main session."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, ["tmux", "list-windows", "-t", "main", "-F",
                                       "#{window_name}"], user="vscode"),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    stdout, _ = await proc.communicate()
    return window in stdout.decode().splitlines()


async def is_claude_running(container: str) -> bool:
    """Return True if Claude is the foreground process in the claude tmux window."""
    if not await _window_exists(container, SESSION_WINDOW):
        return False
    cmd = await _pane_current_command(container, SESSION_WINDOW)
    return cmd not in _SHELL_COMMANDS


async def load_and_paste(container: str, text: str, window: str) -> bool:
    """Load text into a tmux paste buffer and paste it into the window. Returns True on success."""
    proc = await asyncio.create_subprocess_exec(
        *backend.exec_argv(container, ["tmux", "load-buffer", "-b", "aidc-send", "-"],
                           user="vscode", stdin=True),
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.DEVNULL,
    )
    await proc.communicate(text.encode("utf-8"))
    if proc.returncode != 0:
        return False
    rc = await tmux_exec(container, ["paste-buffer", "-b", "aidc-send", "-t", f"main:{window}"])
    return rc == 0
