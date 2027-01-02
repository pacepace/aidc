"""claude_terminal/driver.py: a prompt goes in only when Claude is there to take it. The same against a
real tmux is tests/unit/test-tmux-sessions.sh."""

import subprocess
from pathlib import Path

import pytest

from claude_terminal import driver

RULE = "─" * 60
SCREENS = Path(__file__).parent / "fixtures" / "screens"


def box(typed: str = "", status: str = "? for shortcuts") -> str:
    return f"hello\n{RULE}\n❯\xa0{typed}\n{RULE}\n  {status}\n"


class Tmux:
    """A tmux whose window shows each of `screens` in turn, the last one from then on."""

    def __init__(self, *screens: str, command: str = "claude") -> None:
        self.screens = list(screens)
        self.command = command
        self.ran: list[tuple[str, str]] = []

    def __call__(self, args: list[str], text: str) -> tuple[int, str]:
        if args[0] == "display-message":
            return 0, self.command + "\n"
        if args[0] == "capture-pane":
            return 0, self.screens.pop(0) if len(self.screens) > 1 else self.screens[0]
        self.ran.append((args[0], text or args[-1]))
        return 0, ""


@pytest.fixture(autouse=True)
def no_waiting(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(driver, "_POLL_S", 0)


def test_a_prompt_is_pasted_then_submitted_as_one_line():
    tmux = Tmux(box(), box(), box("do it now"), box(status="esc to interrupt"))
    assert driver.Window(tmux).send("do it\nnow\x1b") == driver.FREE
    assert tmux.ran == [("load-buffer", "do it now"), ("paste-buffer", "main:claude"),
                        ("send-keys", "Enter")]


@pytest.mark.parametrize(("screen", "command", "why"), [
    (box(), "zsh", driver.NOT_RUNNING),
    (box(), "-bash", driver.NOT_RUNNING),
    (box(status="esc to interrupt"), "claude", driver.WORKING),
    (box("half a thought"), "claude", driver.TYPED),
    (f"{RULE}\n Do you want to proceed?\n ❯ 1. Yes\n\n Esc to cancel", "claude", driver.ASKING),
    (f"{RULE}\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n esc to cancel", "claude",
     driver.PERMISSION),
    ((SCREENS / "claude-2.1.358-permission.ansi").read_text(), "claude", driver.PERMISSION),
    ((SCREENS / "claude-2.1.358-trust-folder.ansi").read_text(), "claude", driver.TRUST),
    ((SCREENS / "claude-2.1.358-not-logged-in.ansi").read_text(), "claude", driver.LOGGED_OUT),
    ("starting", "claude", driver.UNKNOWN),
])
def test_nothing_is_typed_when_it_cannot_take_one(screen: str, command: str, why: str):
    tmux = Tmux(screen, command=command)
    assert driver.Window(tmux).send("do it") == why
    assert tmux.ran == []


def test_a_paste_that_does_not_show_is_not_submitted():
    tmux = Tmux(box())
    assert driver.Window(tmux).send("do it") == driver.NOT_TAKEN
    assert ("send-keys", "Enter") not in tmux.ran


def test_one_that_stays_in_the_box_was_not_taken():
    tmux = Tmux(box(), box("do it"))
    assert driver.Window(tmux).send("do it") == driver.NOT_TAKEN


@pytest.mark.parametrize("before", ["", " ", "\n", "\x00", "\x1b", "\u200b", "\ufeff", "\u2060",
                                    "\u00ad", "\u2800", "\u3164", "\u0301"])
def test_a_shell_command_is_not_typed_where_nothing_contains_claude(before: str):
    tmux = Tmux(box(), box(), box(f"{before}!ls"), box(status="esc to interrupt"))
    assert driver.Window(tmux, commands=False).send(f"{before}!ls") == driver.COMMAND
    assert tmux.ran == []


@pytest.mark.parametrize("prompt", ["do it!", "a\n!ls", "/help", "", "\u00bf!"])
def test_other_prompts_are_no_shell_command(prompt: str):
    assert not driver.is_command(driver.one_line(prompt))


def test_in_a_container_a_shell_command_is_typed():
    tmux = Tmux(box(), box(), box("!ls"), box(status="esc to interrupt"))
    assert driver.Window(tmux).send("!ls") == driver.FREE


def test_a_login_that_came_since_is_used_though_claude_shows_none():
    out = box(status="x    Not logged in · run /login")
    tmux = Tmux(out, out, out.replace("❯\xa0", "❯\xa0do it"), box(status="esc to interrupt"))
    assert driver.Window(tmux, has_login=lambda: True).send("do it") == driver.FREE


def test_an_ended_login_is_said_and_a_prompt_still_goes_in():
    """It is how Claude finds out that the login was renewed."""
    ended = (SCREENS / "claude-2.1.358-login-ended.ansi").read_text()
    assert driver.Window(Tmux(ended)).state() == driver.LOGIN_ENDED
    tmux = Tmux(ended, ended, box("do it"), box(status="esc to interrupt"))
    assert driver.Window(tmux).send("do it") == driver.FREE


def test_whether_a_login_is_on_disk(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    def run(args: list[str]) -> int:
        return subprocess.run(args, check=False).returncode

    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path))
    assert not driver.keeps_login(run)
    (tmp_path / ".credentials.json").write_text('{"mcpOAuth": {}}')   # logged out, with MCP logins
    assert not driver.keeps_login(run)
    (tmp_path / ".credentials.json").write_text('{"claudeAiOauth": {}}')
    assert driver.keeps_login(run)
