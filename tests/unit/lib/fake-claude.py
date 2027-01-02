#!/usr/bin/env python3
"""A stand-in for Claude Code in a terminal: its input box, status row and dialogs as
mcp/src/claude_terminal/screen.py reads them, and nothing behind them. A prompt is answered with
"DID: <prompt>". `work ...` takes 4 seconds, and as long as $HOME/keep-working is there, `ask ...` asks for a permission until Esc, `/exit` ends
it. It runs the hooks `--settings` gives it, and writes a transcript in $HOME/claude-transcripts as Claude
Code does. With $HOME/new-folder it first asks whether the folder is trusted, until Enter.
With $HOME/login-ended it answers as Claude Code does then. With $HOME/not-logged-in its status row says so, as Claude Code's does.
It writes its arguments and environment to $HOME/claude.started.
"""

import json
import os
import select
import subprocess
import sys
import termios
import time
import tty
import uuid
from collections.abc import Callable
from datetime import datetime, timezone

RULE = "─" * 60


def draw(typed: str, status: str) -> None:
    if os.path.exists(os.path.expanduser("~/not-logged-in")):
        status += "      ⚠ Not logged in · run /login"
    sys.stdout.write(f"\r\x1b[J{RULE}\r\n❯\xa0{typed}\r\n{RULE}\r\n  {status}\x1b[3A\r")
    sys.stdout.flush()


def say(text: str) -> None:
    sys.stdout.write(f"\r\x1b[J{text}\r\n")


given = sys.argv[sys.argv.index("--settings") + 1] if "--settings" in sys.argv else "{}"
HOOKS = json.loads(given).get("hooks", {})


class Conversation:
    """What it reports by its hooks and writes down. The clock and the ids are the caller's."""

    def __init__(self, clock: Callable[[], float], new_id: Callable[[], object]) -> None:
        self.clock, self.new_id = clock, new_id
        self.session = str(new_id())
        self.transcript = os.path.expanduser(f"~/claude-transcripts/{self.session}.jsonl")

    def hook(self, event: str, **more: object) -> bool:
        """Runs the event's hooks. Whether one refused it: with exit code 2, as Claude Code takes it."""
        said = {"hook_event_name": event, "session_id": self.session, "transcript_path": self.transcript, **more}
        codes = [
            subprocess.run(one["command"], shell=True, input=json.dumps(said), text=True, check=False).returncode
            for entry in HOOKS.get(event, [])
            for one in entry["hooks"]
        ]
        return 2 in codes

    def write(self, kind: str, content: object, **more: object) -> None:
        now = datetime.fromtimestamp(self.clock(), timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
        line = {"type": kind, "uuid": str(self.new_id()), "sessionId": self.session, "timestamp": now, "message": {"role": kind, "content": content, **more}}
        os.makedirs(os.path.dirname(self.transcript), exist_ok=True)
        with open(self.transcript, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(line) + "\n")

    def answer(self, prompt: str) -> None:
        self.write("assistant", [{"type": "text", "text": f"DID: {prompt}"}], stop_reason="end_turn")
        self.hook("Stop", last_assistant_message=f"DID: {prompt}", stop_hook_active=False)


def main(clock: Callable[[], float], new_id: Callable[[], object]) -> None:
    talk = Conversation(clock, new_id)
    with open(os.path.expanduser("~/claude.started"), "w", encoding="utf-8") as out:
        out.write(" ".join(sys.argv[1:]) + "\n" + os.getcwd() + "\n")
        out.writelines(f"{k}={v}\n" for k, v in sorted(os.environ.items()))
    was = termios.tcgetattr(0)
    tty.setraw(0)
    typed, until, asking, doing = "", 0.0, False, ""
    trusted = not os.path.exists(os.path.expanduser("~/new-folder"))
    if trusted:
        talk.hook("SessionStart", source="startup")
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
            if until and clock() > until and not os.path.exists(os.path.expanduser("~/keep-working")):
                until = 0.0
                talk.answer(doing)
                draw(typed, "? for shortcuts")
            if not ready:
                continue
            for key in os.read(0, 65536).decode("utf-8", "replace"):
                if not trusted:
                    trusted = key == "\r"
                    if trusted:
                        talk.hook("SessionStart", source="startup")
                elif asking:
                    if key == "\x1b":
                        asking = False
                elif key == "\r":
                    if typed == "/exit":
                        say("Bye")
                        sys.exit(0)
                    if typed and talk.hook("UserPromptSubmit", prompt=typed):
                        say("a hook refused the prompt")
                    elif typed:
                        talk.write("user", typed)
                        doing = typed
                        say(f"DID: {typed}")
                        if os.path.exists(os.path.expanduser("~/login-ended")):
                            say("∷ Login expired · Please run /login")
                        asking = "ask me" in typed or typed.startswith("ask")
                        until = clock() + 4 if typed.startswith("work") or "work hard" in typed else 0.0
                        if asking:
                            talk.hook("Notification", notification_type="permission_prompt", message="may I")
                        elif not until:
                            talk.answer(typed)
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


if __name__ == "__main__":
    main(time.time, uuid.uuid4)
