#!/usr/bin/env python3
"""aidc mcp connect|disconnect: lets aidc's server use another of the user's machines, or sessions with no
container (docs/guide/orchestrators.md).

    connect <name> [--ssh HOST]    the server makes a key of its own, and the machine lets it in for what
                                   scripts/served.py lists, and nothing else
    disconnect <name>              takes both away
    status                         a line for `aidc mcp status`

The server is the one of the connection the command is on. What is its backend's to do, k8s/mcp-place.sh or
docker/mcp-place.sh does. Standard library only; Python 3.9.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import NoReturn

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS / "lib"))

import connections  # noqa: E402
import remote  # noqa: E402
import runthere  # noqa: E402

SERVER = os.environ.get("AIDC_CONNECTION") or "local"
IN_CLUSTER = os.environ.get("AIDC_BACKEND_FLAG") == "kubernetes"
ON = f" --on {SERVER}"
NOT_RUNNING = 7
IDENT = re.compile(r"[0-9a-f]{16}")

MAY = """\
  it may     create sessions in folders of your home there, list them, send them prompts, read their
             replies, and end them
  it may not log in, change settings or connections, open ports or approve pushes, or run anything else
  it keeps   a copy of a session's conversation while the session is there, to send the replies on. It
             deletes the copy when the session ends
  how        with an ssh key of its own, which that machine takes for this and nothing else. What it does
             there is written down: aidc connection log, on that machine"""
NO_CONTAINER = """\
  careful    these sessions have no container. Claude runs there as you and can change whatever you can,
             with no network filter, no git approvals and no record. It still asks before it acts"""


def say(text: str) -> None:
    print(f"[aidc] {text}", file=sys.stderr)
    sys.stderr.flush()


def fail(text: str, code: int = 1) -> NoReturn:
    say(f"error: {text}")
    sys.exit(code)


def last(text: str) -> str:
    return remote.last_line(text)


def backend(*args: str, text: str = "") -> subprocess.CompletedProcess[str]:
    script = SCRIPTS / ("k8s" if IN_CLUSTER else "docker") / "mcp-place.sh"
    return subprocess.run(
        ["bash", str(script), *args], input=text, capture_output=True, text=True, check=False
    )


def asked(*args: str, text: str = "") -> str:
    """What the server's backend, or the server itself, answers; its own words when it does not."""
    done = backend(*args, text=text)
    if done.returncode == NOT_RUNNING:
        fail(f"{last(done.stderr)}: aidc mcp start{ON}, then this again")
    if "No module named" in done.stderr or "ssh-keygen" in done.stderr:
        fail(
            f"the running server is from before it could do this: aidc upgrade mcp{ON}, then this again"
        )
    if done.returncode != 0:
        fail(last(done.stderr))
    return done.stdout.strip()


def record_of(name: str) -> Path:
    """Which servers this machine turned it on for, a line each: the server's connection, its key."""
    return connections.STATE / name / "mcp-servers"


def recorded(name: str) -> dict[str, str]:
    try:
        lines = record_of(name).read_text(encoding="utf-8").splitlines()
    except OSError:
        return {}
    return dict(line.split(" ", 1) for line in lines if " " in line)


def record(name: str, ident: str) -> None:
    """Writes down, or with "" takes out, that this server uses it."""
    known = {**recorded(name), SERVER: ident}
    path = record_of(name)
    left = [f"{server} {key}\n" for server, key in known.items() if key]
    if left:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        path.write_text("".join(left), encoding="utf-8")
    else:
        path.unlink(missing_ok=True)


def there(conn: connections.Connection, *args: str, text: str = "") -> tuple[int, str, str]:
    """`aidc --served <place> ...` on the machine the connection is on: exit code, answer, and why not."""
    kind = "tmux" if conn.type == "tmux" else "local"
    command = ["--served", f"{kind}={conn.name}", *args]
    if conn.is_here:
        done = subprocess.run(
            ["bash", str(SCRIPTS / "aidc"), *command],
            input=text,
            capture_output=True,
            text=True,
            check=False,
        )
        return done.returncode, done.stdout, last(done.stderr)
    machine = conn.over_ssh()
    with tempfile.NamedTemporaryFile(prefix="aidc-ssh.") as log, tempfile.TemporaryFile() as out:
        with tempfile.TemporaryFile() as err, tempfile.TemporaryFile() as given:
            given.write(text.encode())
            given.seek(0)
            # Files, not pipes: the connection ssh leaves open for the next command would hold a pipe.
            code = subprocess.run(
                machine.plain(command, log=Path(log.name)),
                stdin=given,
                stdout=out,
                stderr=err,
                check=False,
            ).returncode
            out.seek(0)
            err.seek(0)
            answer, said = out.read().decode(errors="replace"), err.read().decode(errors="replace")
        ssh_said = Path(log.name).read_text(encoding="utf-8", errors="replace")
    if code == runthere.SSH_FAILED:
        return code, "", machine.problem(ssh_said or said)
    if "Unknown subcommand" in said:
        return (
            code,
            "",
            f"the aidc on {conn.name} is too old for this. On that machine, run: aidc update",
        )
    return code, answer, last(said)


def route(address: str) -> tuple[str, int]:
    """The host and port ssh goes to for an address, as this machine's ssh config says."""
    done = subprocess.run(["ssh", "-G", "--", address], capture_output=True, text=True, check=False)
    said = dict(line.split(" ", 1) for line in done.stdout.splitlines() if " " in line)
    if done.returncode != 0 or "hostname" not in said:
        fail(f"ssh cannot tell where {address} is: {last(done.stderr)}")
    for through in ("proxyjump", "proxycommand"):
        if said.get(through, "none") != "none":
            fail(
                f"your ssh goes to {address} through something else ({through} in ~/.ssh/config), which the "
                "server cannot: give an address it reaches by itself, with --ssh"
            )
    return said["hostname"], int(said.get("port", "22"))


def the_connection(name: str) -> connections.Connection:
    conn = connections.find(name, connections.main_config())
    if conn.problem:
        fail(f"{name} cannot be used: {conn.problem}")
    if conn.type == "cluster":
        fail(
            f"{name} is a cluster, and has a server of its own: aidc mcp start --on {name}"
            if name != SERVER
            else f"{name} is where this server is: it has its sessions already",
            2,
        )
    if conn.type == "local" or (conn.type == "remote" and conn.is_here and not IN_CLUSTER):
        fail(
            "this machine's Docker has a server of its own: aidc mcp start --on local"
            if IN_CLUSTER
            else f"{name} is Docker on this machine, where this server is: it has its sessions already",
            2,
        )
    return conn


def connect(args: list[str]) -> None:
    name = address = ""
    while args:
        key, eq, value = args.pop(0).partition("=")
        if key == "--ssh":
            address = value if eq else (args.pop(0) if args else "")
            if not runthere.valid_address(address):
                fail(
                    "--ssh needs an address as you give it to ssh: a name, an IP address or user@host",
                    2,
                )
        elif key.startswith("-") or name:
            fail("aidc mcp connect <connection> [--ssh HOST]", 2)
        else:
            name = key
    if not name:
        fail("say which connection: aidc mcp connect <connection> (aidc connection list)", 2)
    conn = the_connection(name)
    kind = "tmux" if conn.type == "tmux" else "local"
    target = address or ("" if conn.is_here else conn.shared["ssh"])
    host, port = route(target) if target else ("", 22)
    where, ip = asked("address", host).split(" ", 1)
    ident, _, key = asked("ask", "key", name).partition(" ")
    if not IDENT.fullmatch(ident):
        fail("the server did not make a key: aidc mcp logs")
    say(f"aidc's server ({SERVER}) may from now on use {name}:")
    print(MAY + (f"\n{NO_CONTAINER}" if kind == "tmux" else ""), file=sys.stderr)
    code, answer, why = there(conn, "let-in", ident, text=key)
    if code != 0:
        backend("ask", "drop", name)
        fail(f"{why}. Nothing was turned on")
    record(name, ident)
    person = json.loads(answer)
    user = address.partition("@")[0] if "@" in address else person["user"]
    asked("open", name, ip, str(port))
    place = {
        "kind": kind,
        "user": user,
        "host": "" if where == "-" else where,
        "address": ip,
        "port": port,
        "known": person["keys"],
    }
    asked("ask", "put", name, text=json.dumps(place))
    tried = backend("ask", "try", name)
    if tried.returncode == 0:
        say(
            f"{name} is on, and the server reaches it. Its sessions are called <session>@{name} there"
        )
    else:
        say(f"{name} is on, but the server does not reach it now: {last(tried.stderr)}")
        say(
            f"it is used as soon as it answers. If the server needs another address: aidc mcp connect {name} --ssh HOST{ON}"
        )
    say(f"to take it away again: aidc mcp disconnect {name}{ON}")


def still_there(name: str, ident: str) -> tuple[connections.Connection | None, str]:
    """The connection to take the server's key away from, or None and why: its entry, which another machine
    of the user's may have removed, can be gone while the server still has its key."""
    every = connections.everything(connections.main_config())
    conn = next((c for c in every if c.name == name), None)
    if conn is not None and conn.type in ("remote", "tmux") and not conn.problem:
        return conn, ""
    try:
        here = (Path.home() / ".ssh" / "authorized_keys").read_text(errors="replace")
    except OSError:
        here = ""
    if ident and f" aidc-mcp:{ident}" in here:
        return connections.Connection(name, "tmux", built_in=True), ""
    why = conn.problem if conn else ""
    return None, why or f"this machine has no connection named {name} to a machine any more"


def disconnect(args: list[str]) -> None:
    if len(args) != 1 or args[0].startswith("-"):
        fail("say which connection: aidc mcp disconnect <connection>", 2)
    name = args[0]
    if not connections.NAME.fullmatch(name):
        fail(f"'{name}' is not a connection's name", 2)
    dropped = backend("ask", "drop", name)
    gone = dropped.returncode == 0
    ident = dropped.stdout.strip() or recorded(name).get(SERVER, "")
    if not ident:
        if not gone:
            fail(last(dropped.stderr))
        the_connection(name)  # says so when it is none
        say(f"{name} was not on for aidc's server ({SERVER})")
        return
    closed = backend("close", name)
    if closed.returncode != 0:
        say(f"note: {last(closed.stderr)}")
    conn, why = still_there(name, ident)
    code = 1
    if conn is not None:
        code, _, why = there(conn, "keep-out", ident)
    if code != 0 and not gone:
        fail(
            f"neither the server nor {name} answers, so nothing was taken away: {last(dropped.stderr)}; {why}"
        )
    if code != 0:
        say(f"aidc's server ({SERVER}) no longer has a key to {name}, so it cannot get in")
        say(
            f"{name} could not be told ({why}). One line is left in ~/.ssh/authorized_keys there, and opens "
            f"nothing now: take it out when you are there. It ends in aidc-mcp:{ident}"
        )
    else:
        say(f"{name} no longer lets aidc's server ({SERVER}) in")
        if not gone:
            say(
                f"the server was not asked ({last(dropped.stderr)}): its key is left there, and opens nothing now"
            )
    record(name, "")
    say("the sessions there are left alone")


def status() -> None:
    done = backend("ask", "list")
    rows = [line.split("\t") for line in done.stdout.splitlines() if "\t" in line]
    if done.returncode == 0 and rows:
        names = (f"{r[0]} ({r[1]}{', no container' if r[1] == 'tmux' else ''})" for r in rows)
        print(f"  connected:   {', '.join(names)}")


if __name__ == "__main__":
    try:
        {"connect": connect, "disconnect": disconnect, "status": lambda _: status()}[sys.argv[1]](
            sys.argv[2:]
        )
    except connections.ConnectionProblem as exc:
        fail(str(exc))
