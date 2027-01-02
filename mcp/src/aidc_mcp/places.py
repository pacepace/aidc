"""Sessions on the user's other machines, and sessions with no container: what this server knows of
them, and how it reaches them (`aidc mcp connect`).

A session elsewhere is called `demo@mac` here: the session, then the connection. The user turns
its place on, per connection: that makes an ssh key for that one connection, a file in `places/` of
the state volume, and a row of the state store with where the machine is. Both are read again on
each use, so a connection turned on or off counts at once. The key runs one program on that machine
(scripts/served.py), which does what its list has and nothing else.

One question, `+follow`, brings everything there is to know of a session: what its screen shows,
and what its Claude reported and wrote since the last time. That goes into a mirror folder laid out
like the one a session's own container writes, so turns, replies and transcripts are read by the
code that reads those. The folder is there as long as the session is (`clear_away`).

What `aidc mcp connect` runs in this server's container:

    python -m aidc_mcp.places key|put|drop|try <connection>, or list

The state store is one process's, the server's, so that command does nothing itself: it asks the
server, over a socket only this container has (`answering`).
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import functools
import hashlib
import importlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from collections.abc import AsyncIterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from aidc_mcp import audit
from aidc_mcp import hook_events as he
from aidc_mcp import store as state_store
from aidc_mcp import transcript as ts
from aidc_mcp.service import state as ss
from claude_terminal import driver

NAME = re.compile(r"[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?")
SESSION = re.compile(r"[a-z0-9][a-z0-9-]{0,30}")
_USER = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._-]{0,63}")
_HOST = re.compile(r"[A-Za-z0-9]([A-Za-z0-9.:_-]{0,251}[A-Za-z0-9])?")
_HOST_KEY = re.compile(r"[a-z0-9@.-]{1,64} [A-Za-z0-9+/]{32,2000}={0,2}")
_TRANSCRIPT = re.compile(r"[A-Za-z0-9-]{1,80}\.jsonl")
_EVENT = re.compile(r"\d{19}-\d+\.json")

#: How long what a session said is good for, and how long one that was not reached is left alone.
FRESH_S, AWAY_S = 1.5, 15.0
#: How long the whole of an answer may take, and typing a prompt in.
ASK_S, SEND_S = 30.0, 60.0
#: How many questions one place is asked at once.
AT_ONCE = 4
#: How many of a session's events are kept here, and how many answers one look reads on for.
EVENTS_KEPT, LOOK_ON = 400, 200
#: A clock further off than this is said: times from there are compared with times from here.
CLOCK_OFF_S = 5.0

#: The state store's table of the connections turned on (store.py).
TABLE = "places"

EXISTS, GONE, UNKNOWN = "exists", "gone", "unknown"


class PlaceError(Exception):
    """A place did not do what it was asked, with why."""


class NotReached(PlaceError):
    """Whether it did is not known, or it is known that it was not asked."""


def split(name: str) -> tuple[str, str]:
    """A session's name there, and the connection: ("demo", "mac") for demo@mac."""
    session, _, place = name.partition("@")
    return session, place


def elsewhere(name: str) -> bool:
    return "@" in name


@functools.cache
def _lib(module: str) -> Any:
    """A module of the CLI's own library, which this server has beside it."""
    cli = Path(os.environ.get("AIDC_CLI", "/aidc/scripts/aidc")).parent / "lib"
    for folder in (cli, Path(__file__).resolve().parents[3] / "scripts" / "lib"):
        if (folder / f"{module}.py").is_file():
            if str(folder) not in sys.path:
                sys.path.append(str(folder))
            # Its folder is the CLI's: nothing compiled is left in it.
            kept, sys.dont_write_bytecode = sys.dont_write_bytecode, True
            try:
                return importlib.import_module(module)
            finally:
                sys.dont_write_bytecode = kept
    raise PlaceError("this server's aidc is too old to reach other machines: aidc upgrade mcp")


@dataclass(frozen=True)
class Place:
    """One connection that was turned on."""

    name: str
    kind: str          # what there is asked for: local (Docker) or tmux
    user: str
    host: str          # its name, "" when this server cannot resolve one
    address: str       # its IPv4 address when it was turned on
    port: int
    known: tuple[str, ...]

    @property
    def type(self) -> str:
        return "tmux" if self.kind == "tmux" else "remote"

    @property
    def container(self) -> bool:
        return self.kind != "tmux"

    def argv(self, command: list[str]) -> list[str]:
        """The ssh command that asks it for `aidc <command>`."""
        where: str = self.address
        if self.host:
            try:
                found = socket.getaddrinfo(self.host, self.port, type=socket.SOCK_STREAM)
                where = str(found[0][4][0])
            except OSError:
                pass
        # A folder each: two connections can be one user on one machine, with a key each.
        share = _private("aidc-ssh") / self.name
        share.mkdir(mode=0o700, exist_ok=True)
        ssh: list[str] = _lib("runthere").Ssh(
            f"{self.user}@{where}", share=share, forced=True, options={
                "IdentityFile": str(key_file(self.name)), "IdentitiesOnly": "yes",
                "Port": str(self.port), "HostKeyAlias": self.name,
                "UserKnownHostsFile": str(_file(self.name, "known")),
                "GlobalKnownHostsFile": "/dev/null", "StrictHostKeyChecking": "yes",
                "PasswordAuthentication": "no",
            }).argv(command)
        return ssh


def _private(name: str) -> Path:
    """A folder of this server's alone for its sockets, gone with its container."""
    folder = Path(os.environ.get("TMPDIR") or "/tmp") / name
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    return folder


def _file(name: str, what: str) -> Path:
    return Path(ss.PLACES_DIR) / f"{name}.{what}"


def key_file(name: str) -> Path:
    return _file(name, "key")


def parse(name: str, said: Any) -> Place:
    """A place as `aidc mcp connect` gave it.

    :raises PlaceError: for anything else"""
    try:
        place = Place(name, said["kind"], said["user"], said["host"], said["address"],
                      int(said["port"]), tuple(said["known"]))
        good = (NAME.fullmatch(name) and place.kind in ("local", "tmux")
                and _USER.fullmatch(place.user) and _HOST.fullmatch(place.address)
                and (not place.host or _HOST.fullmatch(place.host)) and 0 < place.port < 65536
                and place.known and all(_HOST_KEY.fullmatch(k) for k in place.known))
    except (KeyError, TypeError, ValueError) as exc:
        raise PlaceError(f"what is known of {name} cannot be read") from exc
    if not good:
        raise PlaceError(f"what is known of {name} cannot be read")
    return place


def place_of(name: str) -> Place | None:
    """The connection `name`, None when it is not turned on."""
    if not NAME.fullmatch(name):
        return None
    try:
        said = state_store.for_dir(ss.WATCHER_STATE_DIR).get(TABLE, name)
        return None if said is None else parse(name, said)
    except (state_store.StoreError, PlaceError) as exc:
        audit.log_event("place_unreadable", connection=name, error=str(exc)[:200])
        return None


def places() -> list[Place]:
    try:
        rows = state_store.for_dir(ss.WATCHER_STATE_DIR).rows(TABLE)
    except state_store.StoreError as exc:
        audit.log_event("places_unreadable", error=str(exc)[:200])
        return []
    return [p for p in (place_of(row.key) for row in rows) if p is not None]


def refusal(name: str) -> str | None:
    """Why there can be no session of this name elsewhere, or None."""
    session, place = split(name)
    if SESSION.fullmatch(session) and place_of(place) is not None:
        return None
    on = ", ".join(p.name for p in places()) or "none is"
    return (f"'{name}' is not a session this server reaches: {place or 'that'} is not a connection "
            f"turned on for it (turned on: {on}). The user turns one on with: "
            f"aidc mcp connect <connection>")


#: What works for a session elsewhere. Everything else needs the session's container from here.
TOOLS_ELSEWHERE = frozenset({
    "session_send", "session_send_status", "session_status", "session_transcript", "session_watch",
    "session_unwatch", "session_resend", "session_queue_cancel", "session_end",
})


def tool_refusal(tool: str, name: str) -> str | None:
    """Why `tool` is not for the session `name` on its place, or None when it is."""
    session, where = split(name)
    place = place_of(where)
    if tool in TOOLS_ELSEWHERE or place is None:
        return None
    can = "create it, list it, send it prompts, read its replies and end it"
    if not place.container:
        return (f"{tool} works inside a session's container, and '{session}' on {where} has none: "
                f"its Claude runs as the user, in tmux. This server can {can}")
    return (f"{tool} works inside a session's container, and '{session}' is on another machine "
            f"({where}), where this server can {can}, and nothing else")


def prompt_refusal(name: str, prompt: str) -> str | None:
    """Why the session `name` can never be given this prompt, or None: a shell command, where Claude
    has no container. The machine itself refuses it too (scripts/tmux/sessions.py)."""
    place = place_of(split(name)[1]) if elsewhere(name) else None
    if place is None or place.container or not driver.is_command(driver.one_line(prompt)):
        return None
    return ("Not sent: a prompt that starts with ! is a shell command Claude Code runs without "
            f"asking, and '{name}' has no container to hold it. Ask Claude in words to run it: it "
            "then asks the user first")


# --- asking --------------------------------------------------------------------------

_asking: dict[str, asyncio.Semaphore] = {}


async def ask(place: Place, command: list[str], text: str = "", limit: float = ASK_S) -> str:
    """What `aidc <command>` answers on that place.

    :raises NotReached: when ssh did not get there and back in time
    :raises PlaceError: when it refused or failed, with what it said"""
    # Files, not pipes: the connection ssh leaves open for the next question would hold a pipe.
    async with _asking.setdefault(place.name, asyncio.Semaphore(AT_ONCE)):
        with (tempfile.TemporaryFile() as given, tempfile.TemporaryFile() as out_file,
              tempfile.TemporaryFile() as err_file):
            given.write(text.encode())
            given.seek(0)
            argv = await asyncio.to_thread(place.argv, command)
            try:
                proc = await asyncio.create_subprocess_exec(
                    *argv, stdin=given, stdout=out_file, stderr=err_file)
            except OSError as exc:
                raise NotReached(f"ssh cannot run here ({exc.strerror}): aidc upgrade mcp") from exc
            try:
                await asyncio.wait_for(proc.wait(), limit)
            except TimeoutError as exc:
                raise NotReached(f"{place.name} did not answer in time") from exc
            finally:
                if proc.returncode is None:
                    proc.kill()
                    await proc.wait()
            out_file.seek(0)
            err_file.seek(0)
            out = out_file.read().decode("utf-8", "replace")
            said = err_file.read().decode("utf-8", "replace")
    there = _lib("runthere")
    if proc.returncode == there.SSH_FAILED:
        kind, words = there.ssh_problem(said)
        if kind == there.AWAY:
            raise NotReached(f"{place.name} cannot be reached: {words}")
        raise NotReached(f"{place.name} does not let this server in ({words}): the user runs "
                         f"aidc mcp connect {place.name}")
    if proc.returncode != 0:
        lines = [line for line in said.splitlines() if line.strip()] or ["it said nothing"]
        words = "".join(c for c in lines[-1] if c.isprintable()).replace("[aidc] error: ", "")
        raise PlaceError(f"{place.name}: {words[:400]}")
    return out


@dataclass
class Look:
    """What a session elsewhere last said. `why` is why nothing is known, for UNKNOWN."""

    state: str
    why: str = ""
    at: float = 0.0
    instance: str = ""
    command: str = ""
    screen: str = ""
    repo: str = ""
    tainted: dict[str, str] | None = None
    clock_off: float = 0.0
    container: bool = True
    #: whether a login of Claude's is on disk there, and whether its machine keeps one from it
    login: bool = False
    keychain: bool = False

    @property
    def running(self) -> bool:
        return self.state == EXISTS and \
            self.command.lstrip("-").lower() not in driver.SHELLS


_looks: dict[str, Look] = {}
_looking: dict[str, asyncio.Lock] = {}


def forget(name: str) -> None:
    """What was seen of it is not good any more: the next look asks."""
    _looks.pop(name, None)


def last_seen(name: str) -> Look | None:
    """What the last look at it said, without asking again."""
    return _looks.get(name)


async def look(name: str) -> Look:
    """What the session `name` (demo@mac) shows now; its mirror folder is then up to date."""
    async with _looking.setdefault(name, asyncio.Lock()):
        seen = _looks.get(name)
        if seen is not None and time.monotonic() - seen.at < (
                AWAY_S if seen.state == UNKNOWN else FRESH_S):
            return seen
        seen = await _look(name)
        seen.at = time.monotonic()
        _looks[name] = seen
        return seen


async def _look(name: str) -> Look:
    session, where = split(name)
    place = place_of(where)
    if place is None:
        return Look(GONE)
    folder = ss.mirror_of(name)
    seen = Look(UNKNOWN, f"{where} did not say what the session is")
    for _ in range(LOOK_ON):
        try:
            have = await asyncio.to_thread(_have, folder)
            said = json.loads(await ask(place, ["+follow", session], json.dumps(have)))
            if not isinstance(said, dict):
                raise ValueError("no answer")
            if said.get("gone"):
                if name not in ss.session_watchers:   # its last replies may still have to go out
                    await asyncio.to_thread(clear_away, name)
                return Look(GONE)
            instance = str(said["instance"])
            if have["instance"] and have["instance"] != instance:
                # Ended and made again: what is here was the other one's.
                await asyncio.to_thread(shutil.rmtree, folder, True)
                continue
            more = await asyncio.to_thread(_keep, folder, instance, said)
            off = float(said["now"]) - time.time()
            seen = Look(EXISTS, instance=instance, command=str(said["command"]),
                        screen=str(said["screen"]), repo=str(said["repo"]),
                        tainted=_taint(said["tainted"]), container=place.container,
                        login=said.get("login") is True, keychain=said.get("keychain") is True,
                        clock_off=off if abs(off) > CLOCK_OFF_S else 0.0)
        except PlaceError as exc:
            return Look(UNKNOWN, str(exc))
        except (KeyError, TypeError, ValueError, OSError) as exc:
            audit.log_event("place_answer_unusable", session=name, error=repr(exc)[:300])
            return Look(UNKNOWN, f"{where} gave an answer this server cannot use: its aidc and "
                                 "this server's are of different versions (aidc update there)")
        if not more:
            return seen
    return seen


def _taint(said: Any) -> dict[str, str] | None:
    return {str(k): str(v) for k, v in said.items()} if isinstance(said, dict) else None


def _have(folder: Path) -> dict[str, Any]:
    """What the mirror holds, as the other side is told it."""
    follow = _lib("follow")
    files = {}
    for path in folder.glob("*.jsonl"):
        size = path.stat().st_size
        with path.open("rb") as handle:
            handle.seek(max(0, size - 4096))
            files[path.name] = [size, follow.end_of(handle.read())]
    try:
        instance = (folder / "instance").read_text(encoding="utf-8")
    except OSError:
        instance = ""
    return {"instance": instance, "events": he.newest_event_name(folder), "files": files}


def _keep(folder: Path, instance: str, said: dict[str, Any]) -> bool:
    """Puts an answer's news in the mirror. Whether there is more to ask for at once."""
    events = he.events_dir(folder)
    events.mkdir(mode=0o700, parents=True, exist_ok=True)
    (folder / "instance").write_text(instance, encoding="utf-8")
    for name, part in said["files"].items():
        if not _TRANSCRIPT.fullmatch(name):
            continue
        path, data = folder / name, base64.b64decode(part["data"], validate=True)
        if part["from"] and (not path.exists() or path.stat().st_size != part["from"]):
            continue   # not what this was added to: asked for again from what is here
        if data or not part["from"]:
            with path.open("ab" if part["from"] else "wb") as handle:
                handle.write(data)
        os.utime(path, (float(part["time"]), float(part["time"])))
    # The events last: one says a turn is over, and its words have to be here by then.
    for name, text in said["events"]:
        if _EVENT.fullmatch(name):
            new = events / f".{name}.tmp"
            new.write_text(text, encoding="utf-8")
            new.rename(events / name)
    for old in sorted(events.glob("*.json"))[:-EVENTS_KEPT]:
        old.unlink(missing_ok=True)
    return bool(said["more"])


def clear_away(name: str) -> None:
    """Removes this server's copy of a session elsewhere: what it said is kept only as long as the
    session is there. Its webhook closing does this too, once the last reply is out."""
    forget(name)
    folder = ss.mirror_of(name)
    ts.forget_transcripts(folder)
    if folder.exists():
        shutil.rmtree(folder, ignore_errors=True)
        audit.log_event("place_copy_removed", session=name)


async def type_in(name: str, text: str) -> str:
    """Types a prompt in there: claude_terminal.driver's word for what became of it.

    :raises NotReached: when it is not known whether it went in
    :raises PlaceError: when it did not"""
    session, where = split(name)
    place = place_of(where)
    if place is None:
        raise PlaceError(f"{where} is not turned on for this server")
    try:
        return (await ask(place, ["+send", session], text, SEND_S)).strip()
    finally:
        forget(name)


@dataclass
class Listed:
    """A place and its sessions, or why it gave none."""

    place: Place
    rows: list[dict[str, str]] = field(default_factory=list)
    problem: str = ""


async def sessions(place: Place) -> Listed:
    """Every session on a place, each named as this server names it."""
    try:
        out = await ask(place, ["+sessions"])
    except PlaceError as exc:
        return Listed(place, problem=str(exc))
    rows = []
    for line in out.splitlines():
        name, *rest = line.split("|")
        if SESSION.fullmatch(name) and len(rest) >= 3 and (name != "git" or not place.container):
            rows.append({"name": f"{name}@{place.name}", "status": rest[0], "profile": rest[1],
                         "started": rest[2]})
    # Of a session that ended with nobody asking after it, this server still has its copy.
    there = {row["name"] for row in rows}
    for folder in (Path(ss.PLACES_DIR) / "mirror").glob(f"*@{place.name}"):
        if folder.name not in there and folder.name not in ss.session_watchers:
            await asyncio.to_thread(clear_away, folder.name)
    return Listed(place, rows)


async def sweep() -> None:
    """At start: the copies of sessions that ended while this server did not run."""
    for listed in await asyncio.gather(*(sessions(p) for p in places())):
        if listed.problem:
            audit.log_event("place_not_asked", connection=listed.place.name,
                            why=listed.problem[:200])


# --- what `aidc mcp connect` runs in this server's container ---------------------------


def _public(name: str) -> str:
    return " ".join(key_file(name).with_suffix(".key.pub").read_text(encoding="ascii").split()[:2])


def ident(public: str) -> str:
    """What the key's line on the other machine is found by."""
    return hashlib.sha256(public.encode()).hexdigest()[:16]


def _make_key(name: str) -> str:
    Path(ss.PLACES_DIR).mkdir(mode=0o700, parents=True, exist_ok=True)
    if not key_file(name).exists():
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "", "-f",
                        str(key_file(name))], check=True, stdin=subprocess.DEVNULL)
    return f"{ident(_public(name))} {_public(name)}"


def _put(name: str, said: Any) -> None:
    place = parse(name, said)
    _file(name, "known").write_text("".join(f"{name} {k}\n" for k in place.known),
                                    encoding="ascii")
    state_store.for_dir(ss.WATCHER_STATE_DIR).put(TABLE, name, said, connection=name)


def _drop(name: str) -> str:
    """Forgets a place, its key first. Gives what the key's line there is found by, or ""."""
    which = ident(_public(name)) if key_file(name).exists() else ""
    for what in ("key", "key.pub", "known"):
        _file(name, what).unlink(missing_ok=True)
    state_store.for_dir(ss.WATCHER_STATE_DIR).delete(TABLE, name)
    for folder in (Path(ss.PLACES_DIR) / "mirror").glob(f"*@{name}"):
        shutil.rmtree(folder, ignore_errors=True)
    return which


async def _do(what: str, name: str, text: str) -> str:
    """What `aidc mcp connect` asked for.

    :raises PlaceError: with why it was not done"""
    if what == "list":
        return "\n".join(f"{p.name}\t{p.type}\t{ident(_public(p.name))}" for p in places())
    if not NAME.fullmatch(name):
        raise PlaceError(f"'{name}' is not a connection's name")
    if what == "key":
        return await asyncio.to_thread(_make_key, name)
    if what == "put":
        _put(name, json.loads(text))
        return ""
    if what == "drop":
        return _drop(name)
    place = place_of(name) if what == "try" else None
    if place is None:
        raise PlaceError(f"{name} is not turned on for this server")
    await ask(place, ["+probe"], limit=20.0)
    return ""


async def _answer(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    """One question of `main`'s."""
    try:
        said = json.loads(await reader.read())
        answer = {"out": await _do(said["what"], said["name"], said["text"])}
        audit.log_event("places_asked", what=said["what"], connection=said["name"])
    except (PlaceError, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        answer = {"error": str(exc)}
    with contextlib.suppress(ConnectionError):
        writer.write(json.dumps(answer).encode())
        await writer.drain()
        writer.close()
        await writer.wait_closed()


def _socket() -> Path:
    return _private("aidc-places") / "ask"


@contextlib.asynccontextmanager
async def answering() -> AsyncIterator[None]:
    """Does what `aidc mcp connect` asks, while the server serves."""
    try:
        server = await asyncio.start_unix_server(_answer, _socket())
    except OSError as exc:
        # The sessions this server has go on without it.
        audit.log_event("places_not_answering", error=repr(exc)[:300])
        yield
        return
    async with server:
        yield


def main(args: list[str]) -> int:
    """`aidc mcp connect`'s side, in a process of its own: asks the server."""
    what, name = args[0], args[1] if len(args) > 1 else ""
    text = sys.stdin.read() if what == "put" else ""
    try:
        with socket.socket(socket.AF_UNIX) as server:
            server.settimeout(60.0)
            server.connect(str(_socket()))
            server.sendall(json.dumps({"what": what, "name": name, "text": text}).encode())
            server.shutdown(socket.SHUT_WR)
            with server.makefile("rb") as said:
                answer = json.loads(said.read())
    except (OSError, ValueError) as exc:
        print("[aidc] error: aidc's server is not ready yet: try again in a moment "
              f"(aidc mcp logs, if it stays so): {exc}", file=sys.stderr)
        return 1
    if "error" in answer:
        print(f"[aidc] error: {answer['error']}", file=sys.stderr)
        return 1
    if answer["out"]:
        print(answer["out"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
