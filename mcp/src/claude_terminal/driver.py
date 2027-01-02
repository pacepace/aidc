"""Typing a prompt into a Claude Code that runs in a tmux window, only when it is there to take it.

`Window(run)` is told how to run a tmux command where that tmux is: `run(["capture-pane", ...], "")`
gives its exit code and output, over whatever lies between (nothing, a container, ssh).
"""

from __future__ import annotations

import time
import unicodedata
from collections.abc import Callable

from claude_terminal import screen
from claude_terminal.screen import ScreenState

#: Runs `tmux <args>` with that text on its stdin ("" for none): (exit code, stdout).
Run = Callable[[list[str], str], tuple[int, str]]

#: What a pane runs when Claude has ended and left a shell, where a prompt would be a command.
SHELLS = frozenset({"bash", "sh", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "login", ""})

#: Why a prompt does not go in, or FREE.
FREE = "free"
NOT_RUNNING = "not_running"
WORKING = "working"
ASKING = "asking"
TRUST = "trust"  # its first question in a folder new to it: whether the folder is trusted
PERMISSION = "permission"  # whether it may do the next thing
TYPED = "typed"
UNKNOWN = "unknown"
NOT_TAKEN = "not_taken"
LOGGED_OUT = "logged_out"  # Claude Code has no login, and answers no prompt
LOGIN_ENDED = "login_ended"  # its last prompt was refused for that; the next one finds a new login
COMMAND = "command"  # it would run as a shell command, and this window takes none

#: How often, and how far apart, the screen is read after a key, for Claude to have drawn it.
_POLLS, _POLL_S = 20, 0.25

#: Characters that are drawn as nothing and count as letters or symbols.
_BLANK = frozenset("\u115f\u1160\u2800\u3164\uffa0")


def keeps_login(run: Callable[[list[str]], int]) -> bool:
    """Whether a login is on disk where Claude Code runs. `run` runs a command there and gives its
    exit code. Claude Code goes on showing that it has none until its next prompt uses this one."""
    return run(["sh", "-c", HAS_LOGIN]) == 0


#: Ends with 0 when Claude Code's folder holds a login. Of it, nothing is printed.
HAS_LOGIN = (
    "grep -q claudeAiOauth \"${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json\" 2>/dev/null"
)


def one_line(prompt: str) -> str:
    """The prompt exactly as it is typed: one line, since a newline is Enter there and would
    submit what came before it, and no control character, which would be a key."""
    return "".join(c if c.isprintable() else " " for c in prompt).strip()


def is_command(line: str) -> bool:
    """Whether Claude Code runs a typed line (`one_line`) as a shell command, asking nothing:
    its first character is `!`. One behind characters nobody can see counts too."""
    for c in line:
        if c not in _BLANK and unicodedata.category(c)[0] not in "MCZ":
            return c == "!"
    return False


class Window:
    """One tmux window that Claude Code runs in. `commands=False`: a prompt that would run as a
    shell command is not typed there, for a Claude that nothing contains. `has_login` is asked when
    Claude shows that it has none: whether one has come since (`keeps_login`)."""

    def __init__(
        self,
        run: Run,
        target: str = "main:claude",
        *,
        commands: bool = True,
        has_login: Callable[[], bool] = lambda: False,
    ) -> None:
        self._has_login = has_login
        self._commands = commands
        self._run = run
        self._target = target

    def screen(self) -> screen.ScreenState:
        _, out = self._run(["capture-pane", "-t", self._target, "-p", "-e", "-J"], "")
        return screen.classify(out)

    def state(self) -> str:
        """FREE, or what Claude is doing that a prompt must not go into. LOGIN_ENDED: one may, since
        it is how Claude finds out that its login was renewed."""
        code, out = self._run(
            ["display-message", "-t", self._target, "-p", "#{pane_current_command}"], ""
        )
        if code != 0 or out.strip().lstrip("-").lower() in SHELLS:
            return NOT_RUNNING
        seen = self.screen()
        if seen.input_box == screen.NOT_AT_PROMPT:
            return {
                screen.TRUST_PROMPT: TRUST,
                screen.PERMISSION_MENU: PERMISSION,
            }.get(seen.dialog, ASKING)
        if seen.working:
            return WORKING
        if seen.login == screen.NOT_LOGGED_IN and not self._has_login():
            return LOGGED_OUT
        if seen.input_box == screen.HAS_TEXT:
            return TYPED
        if seen.input_box == screen.EMPTY and not seen.list_focused:
            return LOGIN_ENDED if seen.login == screen.LOGIN_ENDED else FREE
        return UNKNOWN

    def started(self) -> str:
        """Its state once Claude has drawn its first screen, or after a few seconds without one."""
        for _ in range(_POLLS):
            state = self.state()
            if state not in (NOT_RUNNING, UNKNOWN):
                break
            time.sleep(_POLL_S)
        return state

    def send(self, prompt: str) -> str:
        """Types the prompt and submits it. FREE when Claude took it, else why it did not go in
        (NOT_TAKEN: it is in the input box, and Claude did not take it)."""
        text = one_line(prompt)
        if not self._commands and is_command(text):
            return COMMAND
        state = self.state()
        if state == TYPED and text and screen.same_text(self.screen().typed, text):
            return self._enter()  # from a time it was typed and not taken
        if state not in (FREE, LOGIN_ENDED) or not text:
            return state
        code, _ = self._run(["load-buffer", "-b", "prompt", "-"], text)
        if code == 0:
            code, _ = self._run(["paste-buffer", "-d", "-b", "prompt", "-t", self._target], "")
        if code != 0:
            return UNKNOWN
        if not self._until(lambda now: now.input_box == screen.HAS_TEXT):
            return NOT_TAKEN
        return self._enter()

    def _enter(self) -> str:
        self._run(["send-keys", "-t", self._target, "Enter"], "")
        taken = self._until(lambda now: now.working or now.input_box != screen.HAS_TEXT)
        return FREE if taken else NOT_TAKEN

    def _until(self, seen: Callable[[ScreenState], bool]) -> bool:
        for _ in range(_POLLS):
            if seen(self.screen()):
                return True
            time.sleep(_POLL_S)
        return False
