"""What Claude Code's screen says of its login, for lib/claude-seen.sh: "not logged in", "login ended" or nothing.

On stdin: 0 when a login is on the session's disk, and then what tmux shows. Standard library only; Python 3.9.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "mcp" / "src"))

from claude_terminal import screen  # noqa: E402

on_disk, _, shown = sys.stdin.buffer.read().decode("utf-8", "replace").partition("\n")
login = screen.classify(shown).login
# One that came after Claude was told it has none is used by its next prompt (claude_terminal.driver.keeps_login).
if login == screen.NOT_LOGGED_IN and on_disk != "0":
    print("not logged in")
elif login == screen.LOGIN_ENDED:
    print("login ended")
