#!/usr/bin/env python3
"""A stand-in for Claude Code in a terminal: its input box, status row and dialogs as
mcp/src/claude_terminal/screen.py reads them, and nothing behind them. A prompt is answered with
"DID: <prompt>". `work ...` takes 4 seconds, `ask ...` asks for a permission until Esc, `/exit` ends
it. With $HOME/new-folder it first asks whether the folder is trusted, until Enter.
It writes its arguments and environment to $HOME/claude.started.
"""

import os
import select
import sys
import termios
import time
import tty

RULE = "─" * 60


def draw(typed: str, status: str) -> None:
    sys.stdout.write(f"\r\x1b[J{RULE}\r\n❯\xa0{typed}\r\n{RULE}\r\n  {status}\x1b[3A\r")
    sys.stdout.flush()


def say(text: str) -> None:
    sys.stdout.write(f"\r\x1b[J{text}\r\n")


with open(os.path.expanduser("~/claude.started"), "w", encoding="utf-8") as out:
    out.write(" ".join(sys.argv[1:]) + "\n" + os.getcwd() + "\n")
    out.writelines(f"{k}={v}\n" for k, v in sorted(os.environ.items()))
was = termios.tcgetattr(0)
tty.setraw(0)
typed, until, asking = "", 0.0, False
trusted = not os.path.exists(os.path.expanduser("~/new-folder"))
if trusted:
    say("Welcome")
    draw("", "? for shortcuts")
else:
    say(
        f" Trust this folder?\r\n {os.getcwd()}\r\n Files here can run code without asking.\r\n"
        " ❯ No, exit\r\n   Yes, I trust this folder\r\n enter to confirm · esc to cancel"
    )
try:
    while True:
        ready, _, _ = select.select([0], [], [], 0.1)
        if until and time.time() > until:
            until = 0.0
            draw(typed, "? for shortcuts")
        if not ready:
            continue
        for key in os.read(0, 65536).decode("utf-8", "replace"):
            if not trusted:
                trusted = key == "\r"
            elif asking:
                if key == "\x1b":
                    asking = False
            elif key == "\r":
                if typed == "/exit":
                    say("Bye")
                    sys.exit(0)
                if typed:
                    say(f"DID: {typed}")
                    asking = typed.startswith("ask")
                    until = time.time() + 4 if typed.startswith("work") else 0.0
                typed = ""
            elif key.isprintable():
                typed += key
        if not trusted:
            continue
        if asking:
            say(" Do you want to proceed?\r\n ❯ 1. Yes\r\n   2. No\r\n tab to amend · esc to cancel")
        else:
            draw(typed, "esc to interrupt" if until else "? for shortcuts")
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, was)
