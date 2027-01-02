"""Run a command here or on another machine over ssh, and ask many places at once.

Knows nothing of who uses it or of what is run: commands, addresses and folders are passed in.
Standard library only; Python 3.9.

    Here().argv(["df", "-h"])                     the command itself
    Ssh("me@mac.example").argv(["df", "-h"])      the ssh command that runs it there
    there(["df", "-h"])                           what that gives the shell there
    packed(["df", "-h"]), unpacked(text)          a command as one word, and back

What is run there has the PATH of a login shell, so a program installed for a person (Homebrew,
~/.local/bin) is found with nothing to edit there. Every argument arrives as it was given: the whole
command crosses as base64, so no shell on the way reads a space, a quote, a `$` or a newline in it,
whatever that person's shell is.
"""

from __future__ import annotations

import base64
import binascii
import os
import shlex
import signal
import subprocess
import tempfile
import time
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, Protocol

#: What ssh itself exits with when it could not run the command.
SSH_FAILED = 255

#: Where programs are put that a login shell's PATH can lack.
MORE_PATH = "/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin:$HOME/.local/bin"

# Read by the other person's own shell, which may be bash, zsh, fish or csh: so one line in single
# quotes, with no single quote, backslash or exclamation mark in it.
_THERE = (
    'p=$("${SHELL:-/bin/sh}" -lc env </dev/null 2>/dev/null | sed -n "s/^PATH=//p" | tail -n 1); '
    f'PATH="${{p:-$PATH}}:{MORE_PATH}"; export PATH; '
    'eval "exec $(printf %s "$1" | base64 --decode)"'
)

# The longest path a socket can have on every system (macOS: 104 with the closing zero), less what
# ssh adds to the folder: a name of 40 characters, and 17 more while it makes it.
_SOCKET_FOLDER_MAX = 103 - 1 - 40 - 17


class Place(Protocol):
    """Somewhere a command can be run."""

    def argv(self, command: Sequence[str], *, tty: bool = False) -> list[str]:
        """What to run on this machine so that `command` runs there."""


@dataclass(frozen=True)
class Here:
    """This machine."""

    def argv(self, command: Sequence[str], *, tty: bool = False) -> list[str]:
        """The command as it is: it has the terminal this process has."""
        del tty
        return list(command)


@dataclass(frozen=True)
class Ssh:
    """Another machine, over ssh.

    `address` is a host, `user@host`, or a name from the person's ssh config: the caller has checked
    it (:func:`valid_address`). `ask` lets ssh ask for a password or about a new machine, which it
    otherwise never does. `log` is a file for what ssh itself says, apart from what the command says.
    `share` is a private folder for the socket of one connection that commands soon after each other
    share; without it each makes its own. `options` are more of ssh's own (`-o`), and come first, so they
    win. With `forced` the key it logs in with runs one program there whatever is asked (a forced
    command): that gets the command as one word, packed, in SSH_ORIGINAL_COMMAND.
    """

    address: str
    ask: bool = False
    log: Path | None = None
    share: Path | None = None
    options: Mapping[str, str] = field(default_factory=dict)
    forced: bool = False

    def argv(self, command: Sequence[str], *, tty: bool = False) -> list[str]:
        """The ssh command; with `tty`, the command there has a terminal of its own."""
        options = {
            "BatchMode": "no" if self.ask else "yes",
            "ConnectTimeout": "5",
            "ServerAliveInterval": "15" if tty else "5",
            "ServerAliveCountMax": "3",
            "ClearAllForwardings": "yes",
            "RemoteCommand": "none",
            "LogLevel": "ERROR",
        }
        if self.share is not None and len(os.fsencode(self.share)) <= _SOCKET_FOLDER_MAX:
            options.update(
                ControlMaster="auto", ControlPath=f"{self.share}/%C", ControlPersist="15"
            )
        options = {**self.options, **{k: v for k, v in options.items() if k not in self.options}}
        out = ["ssh", "-t" if tty else "-T"]
        if self.log is not None:
            out += ["-E", str(self.log)]
        for key, value in options.items():
            out += ["-o", f"{key}={value}"]
        return [*out, "--", self.address, packed(command) if self.forced else there(command)]


def packed(command: Sequence[str]) -> str:
    """A command as one word that no shell changes."""
    return base64.b64encode(" ".join(shlex.quote(a) for a in command).encode()).decode()


def unpacked(text: str) -> list[str]:
    """What :func:`packed` packed.

    :raises ValueError: for anything else
    """
    try:
        return shlex.split(base64.b64decode(text, validate=True).decode())
    except (binascii.Error, UnicodeDecodeError) as exc:
        raise ValueError("not a packed command") from exc


def there(command: Sequence[str]) -> str:
    """One line for another person's own shell, which runs the command with a login shell's PATH."""
    return f"exec /bin/sh -c '{_THERE}' sh {packed(command)}"


def valid_address(text: object) -> bool:
    """Whether a value can only be an ssh destination: never an option, a command or a path."""
    if not isinstance(text, str) or len(text) > 253:
        return False
    user, at, host = text.rpartition("@")
    plain = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    return (
        bool(host)
        and host[0] in plain
        and host[-1] in plain
        and not set(host) - set(plain + ".-_:")
        and (
            not at or (bool(user) and user[0] in plain + "_" and not set(user) - set(plain + "._-"))
        )
    )


#: Why ssh could not run a command, by what it says.
REFUSED = "refused"  # it lets this machine in with no key it has
UNKNOWN = "unknown"  # this machine has not met it, and nobody was there to say it is the right one
CHANGED = "changed"  # its key is not the one this machine knows it by
AWAY = "away"  # it could not be reached


def ssh_problem(said: str) -> tuple[str, str]:
    """What ssh's own words (its log) say went wrong: the kind, and its last line."""
    lines = ["".join(c for c in line if c.isprintable()).strip() for line in said.splitlines()]
    lines = [line for line in lines if line.strip("@ ")]
    last = lines[-1][:200] if lines else "no answer"
    if "REMOTE HOST IDENTIFICATION HAS CHANGED" in said:
        return CHANGED, last
    if "Permission denied" in said or "Too many authentication failures" in said:
        return REFUSED, last
    if "Host key verification failed" in said:
        return UNKNOWN, last
    return AWAY, last


@dataclass(frozen=True)
class Answer:
    """What one place answered. `code` is None when it was stopped at the limit or never ran, and
    `err` then says so; `out` is what had come by then."""

    code: int | None
    out: str
    err: str
    late: bool = False


def ask_all(
    commands: Mapping[str, Sequence[str]], limit: float, hurry: float | None = None
) -> dict[str, Answer]:
    """Runs every command at once and gives what each answered, in the order they were named.

    None waits for another, and none is waited for longer than `limit` seconds: one that is not done
    by then is stopped, with what it started. With `hurry`, once one has succeeded the rest have at
    most that many seconds more. They have no input and no terminal.
    """
    started: dict[str, tuple[subprocess.Popen[bytes] | None, IO[bytes], IO[bytes], str]] = {}
    answers: dict[str, Answer] = {}
    deadline = time.monotonic() + limit
    try:
        for name, command in commands.items():
            # Files, not pipes: one that leaves something running behind it would hold a pipe open.
            out, err = tempfile.TemporaryFile(), tempfile.TemporaryFile()
            try:
                process = subprocess.Popen(
                    list(command),
                    stdin=subprocess.DEVNULL,
                    stdout=out,
                    stderr=err,
                    start_new_session=True,
                )
                started[name] = (process, out, err, "")
            except OSError as exc:
                started[name] = (None, out, err, f"{command[0]}: {exc.strerror}")
        waiting = {n for n, s in started.items() if s[0] is not None}
        while waiting and time.monotonic() < deadline:
            done = {n for n in waiting if not _running(started[n][0])}
            waiting -= done
            if hurry is not None and any(_succeeded(started[n][0]) for n in done):
                deadline, hurry = min(deadline, time.monotonic() + hurry), None
            if waiting:
                time.sleep(0.02)
        _stop([started[n][0] for n in waiting])
        for name, (process, out, err, why) in started.items():
            late = name in waiting
            answers[name] = Answer(
                None if late or process is None else process.returncode,
                _text(out),
                _text(err) + ("no answer in time\n" if late else why),
                late,
            )
    finally:
        _stop([s[0] for s in started.values() if _running(s[0])])
        for _, out, err, _why in started.values():
            out.close()
            err.close()
    return answers


def _running(process: subprocess.Popen[bytes] | None) -> bool:
    return process is not None and process.poll() is None


def _succeeded(process: subprocess.Popen[bytes] | None) -> bool:
    return process is not None and process.returncode == 0


def _text(handle: IO[bytes]) -> str:
    handle.seek(0)
    return handle.read().decode(errors="replace")


def _stop(processes: Sequence[subprocess.Popen[bytes] | None]) -> None:
    """Ends each with what it started: asked first, so that what tidies up after itself can."""
    alive = [p for p in processes if p is not None]
    for how, wait in ((signal.SIGTERM, 0.5), (signal.SIGKILL, 2.0)):
        for process in alive:
            try:
                os.killpg(process.pid, how)
            except (ProcessLookupError, PermissionError):
                pass
        until = time.monotonic() + wait
        while time.monotonic() < until and any(_running(p) for p in alive):
            time.sleep(0.02)
        alive = [p for p in alive if _running(p)]
