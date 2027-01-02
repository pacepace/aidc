"""A session on this machine's Docker, for aidc's server on another machine or in a cluster.

    talk.py follow <name>   what Claude shows, and what it reported and wrote since the server last asked
                            (stdin: what it has), as scripts/tmux/sessions.py answers for a session with
                            no container
    talk.py send <name>     types the prompt on stdin in, and says what became of it (claude_terminal.driver)

Standard library only; Python 3.9.
"""

from __future__ import annotations

import fcntl
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, NoReturn

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "mcp" / "src"), str(ROOT / "scripts" / "lib")]

import follow  # noqa: E402
from claude_terminal import driver  # noqa: E402

STATE = Path(os.environ.get("XDG_STATE_HOME") or Path(os.environ["HOME"]) / ".local" / "state")
NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,30}")
#: The session's identity, as mcp/src/aidc_mcp/backend.py reads it: of its network, which an upgrade keeps.
INSTANCE = '{{with index .Labels "aidc.instance"}}{{.}}{{else}}{{.Id}}{{end}}'
REPO = "{{range .Config.Env}}{{println .}}{{end}}"


def docker(*args: str, text: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["docker", *args],
        input=text,
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )


def fail(text: str) -> NoReturn:
    print(f"[aidc] error: {text}", file=sys.stderr)
    sys.exit(1)


def in_tmux(name: str, args: list[str], text: str = "") -> tuple[int, str]:
    done = docker("exec", "-i", "-u", "vscode", f"aidc-{name}-dev", "tmux", *args, text=text)
    return done.returncode, done.stdout


def has_login(name: str) -> bool:
    return driver.keeps_login(
        lambda args: docker("exec", "-u", "vscode", f"aidc-{name}-dev", *args).returncode
    )


def taint(name: str) -> dict[str, str] | None:
    """What its policy sidecar marked it with; `unknown` when that could not be asked."""
    done = docker("exec", f"aidc-{name}-policy", "cat", "/var/state/tainted")
    if done.returncode != 0:
        return None if "No such file" in done.stderr else {"unknown": done.stderr.strip()[:300]}
    try:
        said = json.loads(done.stdout)
    except ValueError:
        said = {}
    said = said if isinstance(said, dict) else {}
    return {
        "at": str(said.get("tainted_at") or ""),
        "trigger": str(said.get("trigger") or "unknown"),
        "domain": str(said.get("domain") or ""),
    }


def follow_it(name: str) -> None:
    have: Any = json.load(sys.stdin)
    found = docker("network", "inspect", "-f", INSTANCE, f"aidc-{name}-net")
    if found.returncode != 0:
        if "not found" in found.stderr or "No such network" in found.stderr:
            print('{"gone": true}')
            return
        fail(f"Docker does not answer: {found.stderr.strip()[:200]}")
    _, command = in_tmux(
        name, ["display-message", "-t", "main:claude", "-p", "#{pane_current_command}"]
    )
    _, screen = in_tmux(name, ["capture-pane", "-t", "main:claude", "-p", "-e", "-J"])
    env = docker("inspect", "-f", REPO, f"aidc-{name}-dev").stdout.splitlines()
    repo = next((e.partition("=")[2] for e in env if e.startswith("AIDC_REPO_PATH=")), "")
    kept = STATE / "aidc-mcp" / "transcripts" / name
    answer = follow.answer(kept / "hook-events", sorted(kept.glob("*.jsonl")), have)
    answer.update(
        instance=found.stdout.strip(),
        command=command.strip(),
        screen=screen,
        repo=repo,
        tainted=taint(name),
        login=has_login(name),
        now=time.time(),
    )
    print(json.dumps(answer))


def send(name: str) -> None:
    prompt = sys.stdin.read()
    locks = STATE / "aidc" / "locks"
    locks.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Two at once would each read an empty input box and then type into the same one.
    with open(locks / f"send-{name}", "w", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if taint(name) is not None:
            fail(f"{name} is tainted, or whether it is cannot be told: not sent")
        window = driver.Window(
            lambda args, text: in_tmux(name, args, text), has_login=lambda: has_login(name)
        )
        print(window.send(prompt))


if __name__ == "__main__":
    what, session = sys.argv[1], sys.argv[2] if len(sys.argv) == 3 else ""
    if not NAME.fullmatch(session):
        fail("one session")
    {"follow": follow_it, "send": send}[what](session)
