#!/usr/bin/env python3
"""A stand-in for the messaging client and the service behind it: the commands aidc uses, over files in $FAKE_SERVICE.

    away            while it is there the service does not answer (exit 75)
    codes/<code>    a code, and what it is for; used up by whoever brings it
    agents/<name>   what a session that is that agent is doing: away, idle
    garbled         the agent it gives no proper answer about
    asked           each call: the home it was made with, and the command
    made            how many keys and codes there are, which makes each the next of a fixed row
Every code is in `codes-made` too, so that a test can look for one where it must not be.
"""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import sys
from collections.abc import Callable
from pathlib import Path

SERVICE = Path(os.environ["FAKE_SERVICE"])
HOME = Path(os.environ.get("THREETEARS_AGENT_MESSAGING_HOME") or Path.home() / ".3tears-agent-messaging")


def no(words: str, code: int = 1) -> None:
    print(words, file=sys.stderr)
    sys.exit(code)


def next_id() -> str:
    """A key or a code like the real ones, and the same in every run: each call is a process of its own, so the count
    is a file."""
    with open(SERVICE / "made", "a+", encoding="utf-8") as count:
        fcntl.flock(count, fcntl.LOCK_EX)
        count.write(".")
        count.flush()
        return hashlib.sha256(str(count.tell()).encode()).hexdigest()[:32]


def code(purpose: str, new_id: Callable[[], str]) -> str:
    made = new_id()
    (SERVICE / "codes" / made).write_text(purpose)
    with open(SERVICE / "codes-made", "a", encoding="utf-8") as out:
        out.write(made + "\n")
    return made


def use(given: str, *purposes: str) -> str:
    path = SERVICE / "codes" / given
    said = path.read_text().strip() if path.exists() else ""
    if said.split(" ")[0] not in purposes:
        no("This code does not work any more.")
    path.unlink()
    return said


def me() -> dict[str, str]:
    path = HOME / "person" / "person.json"
    if not path.exists():
        no("Nobody is signed in on this machine.")
    if not (SERVICE / "keys" / (HOME / "person" / "key.pem").read_text()).exists():
        no("This key was revoked.")
    return dict(json.loads(path.read_text()))


def main(args: list[str], new_id: Callable[[], str]) -> None:
    with open(SERVICE / "asked", "a", encoding="utf-8") as out:
        out.write(f"{HOME.name}: {' '.join(args)}\n")
    command, rest = args[0], args[1:]
    HOME.mkdir(parents=True, exist_ok=True)
    if command == "set":
        return
    if command == "install":
        (HOME / "plugin" / "3tears").mkdir(parents=True, exist_ok=True)
        print(HOME / "plugin" / "3tears")
        return
    if command == "status":
        agent = HOME / "agent"
        print(f"{agent.read_text()}, in every other folder" if agent.exists() else "This machine has no agent.")
        return
    if command == "leave":
        agent = (HOME / "agent").read_text()
        (SERVICE / "agents" / agent.replace("/", "+")).write_text("away")
        print(f"{agent} is not on this machine any more.")
        (HOME / "agent").unlink()
        return
    if (SERVICE / "away").exists():
        no("The service could not be reached.", 75)
    if command == "sign-in":
        purpose = use(sys.stdin.readline().strip() if rest[1] == "-" else rest[1], "manage", "add-agents")
        key = new_id()
        (SERVICE / "keys" / key).write_text(purpose)
        (HOME / "person").mkdir(exist_ok=True)
        (HOME / "person" / "key.pem").write_text(key)
        (HOME / "person" / "person.json").write_text(json.dumps({"name": "ann", "url": rest[0], "purpose": purpose}))
        print("Signed in as ann.")
    elif command == "join":
        ticket = json.loads(sys.stdin.read())
        _, agent = use(ticket["code"], "agent").split(" ")
        (HOME / "agent").write_text(agent)
        (HOME / "ticket").write_text(json.dumps({k: v for k, v in ticket.items() if k != "code"}))
        (SERVICE / "agents" / agent.replace("/", "+")).write_text("idle")
    elif command == "session-code":
        who = f"{me()['name']}/{rest[0]}"
        if (SERVICE / "garbled").exists() and (SERVICE / "garbled").read_text().strip() == rest[0]:
            print("{c0de-in-a-broken-answer")
            return
        held = SERVICE / "agents" / who.replace("/", "+")
        if held.exists() and held.read_text().strip() == "by hand":
            no(f"{who} was added by hand, and is no session.")
        if not held.exists():
            held.write_text("away")
        print(json.dumps({
            "url": me()["url"], "code": code(f"agent {who}", new_id), "agent": who, "state": held.read_text().strip(),
            "ca": None, "allow_http": False, "refuse_own_messages": True, "direct": "--direct" in rest,
        }))
    elif command == "check":
        print("All of it works." if (HOME / "agent").exists() else "NO  this folder's agent: none")
    elif me()["purpose"] == "add-agents":
        no("This key adds agents and nothing else.")
    elif command == "code":
        print(code(rest[1] if rest[:1] == ["--for"] else "manage", new_id))
    elif command in ("agents", "contacts"):
        for path in sorted((SERVICE / "agents").iterdir()):
            print(f"{path.name.replace('+', '/')}: {path.read_text().strip()}")
    elif command in ("let-in", "take-out", "cut-off"):
        print(f"done: {' '.join(args)}")
    else:
        no(f"fake-messaging: {command}?", 64)


if __name__ == "__main__":
    for name in ("codes", "keys", "agents"):
        (SERVICE / name).mkdir(parents=True, exist_ok=True)
    main(sys.argv[1:], next_id)
