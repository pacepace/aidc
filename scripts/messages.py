#!/usr/bin/env python3
"""aidc messages: every session an agent of its person's, at a messaging service (docs/guide/messages.md).

What is done with the service is the messaging client's work, a program of its own (.devcontainer/messaging.txt). This
says where it runs and with what: the person's side on this machine, the agent's in the session.

    ~/.config/aidc/synced/messages.yaml     which service; shared by `aidc sync`
    ~/.local/state/aidc/messages/           the person's key, and what is left for later. Not under ~/.config/aidc:
                                            aidc's server is given that to read
    ~/.config/aidc/messages-server-key.json the server's own key, which can only add the agents of sessions

Besides the commands a person types, for aidc's own scripts:

    +created <session>   a session was just made: it joins, now or later. Never fails
    +later               joins what is left, and tries again until nothing is. Its log is beside what is left
    +start-later         starts that, when anything is left to try
    +release             has all that is left tried again, also what waited for its person
    +waiting             what is left, a JSON object a line: name, why, stuck
    +login-row           the login, as `+logins` says one
    +server-key          makes the server's key when there is none
    +address             "<host> <port>" of the service

Standard library only; Python 3.9.
"""

from __future__ import annotations

import fcntl
import getpass
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
import zlib
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Any, NoReturn
from urllib.parse import urlsplit

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS / "lib"))

import yamlfile  # noqa: E402

HOME = Path(os.environ["HOME"])
CONFIG_DIR = HOME / ".config" / "aidc"
#: Where aidc's server finds the config: its own home has none.
SERVER_CONFIG = Path(os.environ.get("AIDC_MCP_CONFIG_MOUNT") or "/aidc-config")
#: The messaging client of an image, which is not installed by this. Set in the server's.
OF_IMAGE = os.environ.get("AIDC_MESSAGING", "")
STATE = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local" / "state") / "aidc" / "messages"
WAITING = Path(os.environ.get("AIDC_MESSAGES_WAITING") or STATE / "waiting")
#: What the process that joins later says, which has no terminal. No key or code is in it.
LATER_LOG = WAITING.with_name(WAITING.name + ".log")
LATER_LOG_BYTES = 200_000
PROGRAMS = Path(os.environ.get("XDG_DATA_HOME") or HOME / ".local" / "share") / "aidc" / "messaging"
PIN = SCRIPTS.parent / ".devcontainer" / "messaging.txt"
SERVER_KEY = "messages-server-key.json"
CONN = os.environ.get("AIDC_CONNECTION", "")
SWITCH = os.environ.get("AIDC_ACT_AS_SWITCH", "")

NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,30}")
HOST = re.compile(r"[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?")
IPV4 = re.compile(r"((25[0-5]|2[0-4]\d|1?\d?\d)(\.(?!$)|$)){4}")
#: How the messaging client ends when the same may work later.
LATER = 75
#: What a connection's `+messaging` ends with when the session is gone, and when it has no messaging client.
GONE, TOO_OLD = 6, 5
#: ... and when trying again does not help: no session there can reach the service at the address that is set, or one with
#: no container has to be made again. What it says is for a person.
NO_WAY = 7
#: What mcp-place.sh ends with when a server is not running, or is from before it knew messages.
NO_SERVER = (7, 2, 127)
#: How long after a failure the next try is, in seconds, and when it is given up.
WAITS = (5, 10, 20, 40, 80, 160, 300)
GIVE_UP = 7 * 24 * 3600
#: How long the service has for an answer, in seconds: a session being made does not wait for it longer.
ANSWER = 10
#: How long getting the messaging client may take, in seconds.
GETTING = 300
AWAY = "the messaging service does not answer now"
#: The messaging client's commands that are a person's own, passed on as they are.
PASSED_ON = ("let-in", "take-out", "cut-off", "code", "agents")
COMMENT = "The messaging service of your sessions, the same on each of your machines (aidc sync). No login is in it."

USAGE = """\
aidc messages [<subcommand>]

Messages between your sessions, and with other people's. Each session aidc makes is an agent of yours,
<you>/<session>, and gets its messages by itself.

  (nothing)            whom you can write to, and what each is doing
  service <address> [--ca FILE] [--allow-http] [--claude-messages]
                       which service, once, for all your machines. --ca: its own certificate authority.
                       --claude-messages: leave Claude Code's own messages between sessions alone.
                       `service` alone says what is set; `service none` takes it away
  join [<session>] [--as NAME]
                       a session that runs already. With no session: Claude Code in this folder
  leave [<session>]    be no agent any more. Its messages wait
  check [<session>]    see whether all of it works, ending with a message that lands
  let-in <who> <agent> [--to work|read|approve|manage]
                       let somebody write to an agent of yours, or do more
  take-out <who> <agent>
                       take that back
  cut-off <agent>      have every key of an agent refused. Its messages wait
  agents               your agents
  code [--for approve] a code that signs another machine of yours in

Sign this machine in with: aidc login messages
"""


class Problem(Exception):
    """What a person is told. `later`: whether the same may work later, with nobody doing anything."""

    def __init__(self, words: str, later: bool = False) -> None:
        super().__init__(words)
        self.later = later


class Gone(Exception):
    """The session is no more."""


def say(text: str) -> None:
    print(f"[aidc] {text}", file=sys.stderr)


def fail(text: str, code: int = 1) -> NoReturn:
    say(f"error: {text}")
    sys.exit(code)


# ---- the setting


@dataclass(frozen=True)
class Setting:
    """Which service, and how it is reached. `ca` is its own certificate authority as PEM, "" for none."""

    url: str
    ca: str = ""
    allow_http: bool = False
    claude_messages: bool = False

    @property
    def address(self) -> tuple[str, int]:
        said = urlsplit(self.url)
        return said.hostname or "", said.port or (443 if said.scheme == "https" else 80)


def setting_file() -> Path:
    own = CONFIG_DIR / "synced" / "messages.yaml"
    there = SERVER_CONFIG / "synced" / "messages.yaml"
    return there if OF_IMAGE and not own.exists() else own


def url_of(said: object, allow_http: bool) -> str:
    """A service's address, checked: it may have come from another machine.

    :raises Problem: saying what it must be
    """
    text = said.strip().rstrip("/") if isinstance(said, str) else ""
    try:
        parts = urlsplit(text)
        port = parts.port
    except ValueError:
        raise Problem(f"{text} is no address of a service") from None
    host = parts.hostname or ""
    good = parts.scheme in ("http", "https") and HOST.fullmatch(host) and port != 0
    if not good or parts.path or parts.query or parts.fragment or parts.username is not None:
        raise Problem(f"a service's address is https://<host> or https://<host>:<port>, and this is {text or 'none'}")
    if host == "localhost" or host.endswith(".localhost") or host.startswith("127.") or host == "0.0.0.0":
        raise Problem(
            f"{host} is each session itself, so none would find the service there. Say this machine's name or its"
            f" address in your network instead: {parts.scheme}://<name or address>{f':{port}' if port else ''}"
        )
    if re.fullmatch(r"[0-9.]+", host):
        # Sessions call an address through their proxy, which has no name to take them to a relay by.
        if not IPV4.fullmatch(host):
            raise Problem(f"{host} is no IPv4 address")
        if parts.scheme == "https" and port not in (None, 443):
            raise Problem(f"https at an address works on port 443 only, and this is {port}. With a name it works on any port")
        if parts.scheme == "http" and port not in (None, 80, 443) and port < 1025:
            raise Problem(f"at an address the port must be 80, 443 or above 1024, and this is {port}. With a name it can be any")
    if parts.scheme == "http" and not allow_http:
        raise Problem(f"{text} has no encryption. On a closed network --allow-http takes it")
    return text


def setting() -> Setting | None:
    """The service, or None when none is set.

    :raises Problem: when what is set cannot be used
    """
    path = setting_file()
    if not path.exists():
        return None
    try:
        said = yamlfile.read_mapping(path, max_bytes=1 << 18)
    except yamlfile.YamlFileError as exc:
        raise Problem(str(exc)) from exc
    allow_http, ca = said.get("allow_http") is True, said.get("ca")
    if ca is not None and not (isinstance(ca, str) and "BEGIN CERTIFICATE" in ca):
        raise Problem(f"the ca in {path} is no certificate")
    return Setting(url_of(said.get("url"), allow_http), ca or "", allow_http, said.get("claude_messages") is True)


def needed() -> Setting:
    found = setting()
    if found is None:
        raise Problem("no messaging service is set. Once, for all your machines: aidc messages service <address>")
    return found


# ---- the messaging client, on this machine


def program(install: bool = True) -> str:
    """The messaging client. Each pinned one has a folder of its own, which stays while anything uses it.

    :param install: whether to get the pinned one when it is not here; else an earlier one does
    """
    if OF_IMAGE:
        return OF_IMAGE
    pin = next(line.strip() for line in PIN.read_text(encoding="utf-8").splitlines() if line.strip() and line[0] != "#")
    folder = PROGRAMS / hashlib.sha256(pin.encode()).hexdigest()[:12]
    there = folder / "bin" / "3tears-agent-messaging"
    if there.exists():
        return str(there)
    earlier = sorted(PROGRAMS.glob("*/bin/3tears-agent-messaging"), key=lambda p: p.stat().st_mtime)
    if not install and earlier:
        return str(earlier[-1])
    uv = next(filter(None, map(shutil.which, ("uv", str(HOME / ".local/bin/uv"), "/opt/homebrew/bin/uv"))), None)
    if uv is None:
        raise Problem(
            "messages need uv on this machine, which gets the program they use: brew install uv, or"
            " curl -LsSf https://astral.sh/uv/install.sh | sh (https://docs.astral.sh/uv)"
        )
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(folder / "lock", "w", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not there.exists():
            say("getting the program messages use, once (about 30 MB; 100 more when this machine has no Python 3.14)")
            env = {**os.environ, "UV_TOOL_DIR": str(folder / "tools"), "UV_TOOL_BIN_DIR": str(folder / "bin")}
            try:
                done = subprocess.run(
                    # as in the images, no package younger than two weeks: most malicious ones are found by then
                    [uv, "tool", "install", "--quiet", "--python", "3.14", "--exclude-newer", two_weeks_ago(), pin],
                    env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False, timeout=GETTING,
                )
            except subprocess.TimeoutExpired:
                raise Problem(f"uv did not get the program messages use within {GETTING // 60} minutes", later=True) from None
            if done.returncode != 0 or not there.exists():
                raise Problem(f"uv could not get it: {last(done.stderr)}", later=True)
            remove_earlier(folder)
    return str(there)


def remove_earlier(kept: Path) -> None:
    """Takes away the messaging clients of earlier pins that nothing uses: no running program, and no plugin written for
    Claude Code, whose files name the messaging client they start. Only what :func:`program` put there is looked at."""
    try:
        said = subprocess.run(["ps", "-A", "-ww", "-o", "command="], capture_output=True, text=True, check=True, timeout=ANSWER).stdout
        for home in (STATE / "sessions", HOME / ".3tears-agent-messaging", Path(os.environ.get("CLAUDE_CONFIG_DIR") or HOME / ".claude") / "plugins"):
            for name in ("hooks.json", ".mcp.json"):
                said += "".join(path.read_text(encoding="utf-8", errors="replace") for path in home.rglob(name))
    except (OSError, subprocess.SubprocessError):
        return  # what uses them is not known
    for folder in PROGRAMS.iterdir():
        ours = re.fullmatch(r"[0-9a-f]{12}", folder.name) and (folder / "lock").is_file() and not folder.is_symlink()
        if ours and folder != kept and str(folder) not in said:
            shutil.rmtree(folder, ignore_errors=True)


def two_weeks_ago() -> str:
    return time.strftime("%Y-%m-%dT00:00:00Z", time.gmtime(time.time() - 14 * 24 * 3600))


def last(text: str) -> str:
    # kubectl adds a line of its own to what the command in the pod said
    lines = [line for line in text.splitlines() if line.strip() and not line.startswith("command terminated with exit code")]
    lines = lines or ["it did not say why"]
    return re.sub(r"^\[aidc\] (error: )?", "", "".join(c for c in lines[-1] if c.isprintable()))[:400].rstrip(".")


def environment(home: Path | None) -> dict[str, str]:
    """The messaging client's: its folder is `home`, or this user's own when None."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("THREETEARS_AGENT_MESSAGING_")}
    return env if home is None else {**env, "THREETEARS_AGENT_MESSAGING_HOME": str(home)}


def client(home: Path | None, *args: str, text: str = "", install: bool = True) -> str:
    """What the messaging client answers.

    :raises Problem: with its own words, when it said no
    """
    if home is not None:
        private_folder(home)
    command = [program(install), *args]
    try:
        done = subprocess.run(
            command, env=environment(home), input=text, capture_output=True, text=True, check=False, timeout=ANSWER
        )
    except subprocess.TimeoutExpired:
        raise Problem(AWAY, later=True) from None
    if done.returncode == LATER:
        raise Problem(AWAY, later=True)
    if done.returncode != 0:
        raise Problem(last(done.stderr))
    return done.stdout


# ---- the person


def unpack_server_key() -> None:
    """In aidc's server: its key, from the config it is given to a folder the messaging client can use."""
    try:
        said = (SERVER_CONFIG / SERVER_KEY).read_text(encoding="utf-8")
        files = json.loads(said)
    except (OSError, ValueError):
        return
    held = STATE / "person" / "from"
    digest = hashlib.sha256(said.encode()).hexdigest()
    if held.exists() and held.read_text(encoding="utf-8") == digest:
        return
    private_folder(STATE / "person")
    for name in ("key.pem", "person.json"):
        private(STATE / "person" / name, files[name])
    private(held, digest)


def private_folder(path: Path) -> None:
    """Made for this user alone, and so is the folder with the person's key it is in: mkdir's mode is its last one's only."""
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.mkdir(mode=0o700, parents=True, exist_ok=True)


def private(path: Path, text: str) -> None:
    yamlfile.write(path, text.encode(), 0o600)


def person() -> dict[str, Any]:
    """Who is signed in on this machine: `name` and `url`. Empty for nobody."""
    if OF_IMAGE:
        unpack_server_key()
    try:
        said = json.loads((STATE / "person" / "person.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return said if isinstance(said, dict) else {}


def prepare(home: Path, chosen: Setting) -> None:
    """Have the messaging client reach the service as it is set."""
    mark = hashlib.sha256(repr(chosen).encode()).hexdigest()
    held = home / "aidc-setting"
    if held.exists() and held.read_text(encoding="utf-8") == mark:
        return
    private_folder(home)
    ca = home / "aidc-ca.pem"
    if chosen.ca:
        private(ca, chosen.ca)
    client(home, "set", "ca_file", *([str(ca)] if chosen.ca else []))
    client(home, "set", "allow_http", *(["on"] if chosen.allow_http else []))
    private(held, mark)


def signed_in(chosen: Setting) -> dict[str, Any]:
    """The person, ready to call the service.

    :raises Problem: when nobody is, or at another service
    """
    who = person()
    if who and who.get("url") == chosen.url:
        prepare(STATE, chosen)
        return who
    if OF_IMAGE:
        raise Problem("aidc's server has no key of its own to messages yet: run aidc login messages, then aidc mcp start")
    at = f", but at {who['url']}" if who.get("url") else ""
    raise Problem(f"this machine is {'signed in' if at else 'not signed in'} to messages{at}: aidc login messages")


def sign_in(code: str = "") -> None:
    """Signs this machine in. With no code it is asked for, at the terminal or on standard input."""
    chosen = needed()
    program()
    if not code:
        if sys.stdin.isatty():
            print(f"A code for {chosen.url}, good once: from whoever runs it, or `aidc messages code` on a machine of yours")
            code = getpass.getpass("Code: ").strip()
        else:
            code = sys.stdin.readline().strip()
    if not code:
        raise Problem("no code was given")
    prepare(STATE, chosen)
    print(client(STATE, "sign-in", chosen.url, "-", text=code + "\n"), end="")
    # the server's was made with the key before this one
    if (CONFIG_DIR / SERVER_KEY).exists():
        make_server_key(chosen)
        for conn, ended, said in ask_servers("+release"):
            if ended != 0:
                say(f"messages: aidc's server on {conn} was not told ({last(said)}): aidc mcp start --on {conn}")
    release()


def make_server_key(chosen: Setting) -> None:
    """A key for aidc's server, which can add the agents of sessions and nothing else."""
    signed_in(chosen)
    code = client(STATE, "code", "--for", "add-agents", "--only").strip()
    with tempfile.TemporaryDirectory(prefix="server-", dir=STATE) as made:
        home = Path(made)
        prepare(home, chosen)
        client(home, "sign-in", chosen.url, "-", text=code + "\n")
        files = {name: (home / "person" / name).read_text(encoding="utf-8") for name in ("key.pem", "person.json")}
    private(CONFIG_DIR / SERVER_KEY, json.dumps(files) + "\n")
    say("messages: aidc's server has a key of its own, which can add the agents of sessions and nothing else")


def server_key() -> None:
    """The server's key, when it has none for this service."""
    chosen = setting()
    if chosen is None:
        return
    try:
        held = json.loads(json.loads((CONFIG_DIR / SERVER_KEY).read_text(encoding="utf-8"))["person.json"])["url"]
    except (OSError, ValueError, KeyError, TypeError):
        held = ""
    if held == chosen.url:
        return
    try:
        make_server_key(chosen)
    except Problem as exc:
        say(f"messages: sessions the server makes get none: {exc}")


def login_row() -> tuple[str, str] | None:
    """How the login is, as login.py's rows have it: state and detail. None when no service is set."""
    try:
        chosen = setting()
    except Problem as exc:
        return "unknown", str(exc)
    if chosen is None:
        if not OF_IMAGE:
            import connections  # noqa: PLC0415 -- the sessions' path does without it

            # from a machine of theirs it may be on its way to this one, which did not take it
            connections.let_through("messages.yaml")
        return None
    who = person()
    if who.get("url") != chosen.url:
        return "missing", chosen.url
    try:
        prepare(STATE, chosen)
        client(STATE, "agents", install=False)
    except Problem as exc:
        return ("unknown", str(exc)) if exc.later else ("refused", str(exc))
    return "ok", f"as {who.get('name')}, at {chosen.url}"


# ---- a session


def ask_place(conn: str, here: str, name: str, *args: str, text: str = "", show: bool = False) -> tuple[int, str, str]:
    """A connection's `+messaging` (docker/messaging.sh, k8s/messaging.sh, tmux/sessions.py), about a session."""
    env = {k: v for k, v in os.environ.items() if k != "AIDC_HERE"}
    env["AIDC_SCRIPTS"] = str(SCRIPTS)
    if here:
        env["AIDC_HERE"] = here
    done = subprocess.run(
        ["bash", str(SCRIPTS / "on.sh"), conn, "+messaging", name, *args],
        env=env, input=text, text=True, check=False, stdout=None if show else subprocess.PIPE, stderr=subprocess.PIPE,
    )
    return done.returncode, done.stdout or "", done.stderr


def ask_servers(*args: str) -> list[tuple[str, int, str]]:
    """`aidc messages <args>` in each server of aidc's that runs: its connection, how it ended, and what it said."""
    if OF_IMAGE or os.environ.get("AIDC_HERE"):
        return []
    import connections  # noqa: PLC0415 -- the sessions' path does without it

    def ask(conn: str) -> tuple[str, int, str]:
        env = {**os.environ, "AIDC_SCRIPTS": str(SCRIPTS)}
        try:
            done = subprocess.run(
                ["bash", str(SCRIPTS / "on.sh"), conn, "+mcp-place", "messages", *args],
                env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False, timeout=3 * ANSWER,
            )
        except subprocess.TimeoutExpired:
            return conn, 1, "it does not answer"
        return conn, done.returncode, done.stderr if done.returncode else done.stdout

    every = connections.everything(connections.main_config())
    with ThreadPoolExecutor(max_workers=8) as pool:
        said = list(pool.map(ask, [c.name for c in every if c.type in ("local", "cluster") and not c.problem]))
    return [one for one in said if one[1] not in NO_SERVER]


def must(code: int, err: str, name: str) -> None:
    """:raises Problem: for what `+messaging` ended with, unless it is well"""
    if code == GONE:
        raise Gone(name)
    if code == TOO_OLD:
        raise Problem(f"{name} was made by an aidc too old for messages as they are now: aidc upgrade {name}, then aidc messages join {name}")
    if code == NO_WAY:
        raise Problem(last(err))
    if code != 0:
        raise Problem(last(err), later=True)


def open_way(chosen: Setting, conn: str, here: str, name: str) -> bool:
    """The session's way to the service: whether it is a relay of its own, past its proxy. What the session calls is
    the service's address as it is set, either way: the service refuses a call signed for another."""
    host, port = chosen.address
    code, out, err = ask_place(conn, here, name, "--way", f"{host}:{port}")
    must(code, err, name)
    return out.strip() == "direct"


def with_plugin(home: Path) -> str:
    """The folder of the messaging client's hooks and tools, written into a session's own, for `claude --plugin-dir`."""
    return client(home, "install", "--write-only").strip()


def ticket(chosen: Setting, called: str, direct: bool) -> dict[str, Any]:
    """What a session joins with. It holds a code, and goes from here over a pipe and nowhere else."""
    signed_in(chosen)
    made = json.loads(client(STATE, "session-code", called, *(["--direct"] if direct else [])))
    made["refuse_own_messages"] = not chosen.claude_messages
    return dict(made)


def join(conn: str, here: str, name: str, called: str = "", new: bool = False) -> str:
    """Makes a running session its person's agent, and says which.

    :param called: the agent's name, when it is not the session's
    :param new: whether the session was just made, so that it cannot be the agent already
    :raises Problem: when it could not
    :raises Gone: when there is no such session
    """
    chosen = needed()
    signed_in(chosen)
    direct = open_way(chosen, conn, here, name)
    made = ticket(chosen, called or name, direct)
    if made["state"] != "away" and (new or not is_agent(made["agent"], ask_place(conn, here, name, "status")[1])):
        raise Problem(
            f"{made['agent']} is another session now. {name} is it once that one ends, or under another name:"
            f" aidc messages join {name} --as <name>",
            later=True,
        )
    must(*_in(conn, here, name, made), name)
    return str(made["agent"])


def is_agent(agent: str, status: str) -> bool:
    """Whether the messaging client's `status` has this agent."""
    return any(line.startswith(f"{agent}, in ") for line in status.splitlines())


def _in(conn: str, here: str, name: str, made: dict[str, Any]) -> tuple[int, str]:
    code, _, err = ask_place(
        conn, here, name, "join", "--stdin", "--everywhere", "--no-plugin", text=json.dumps(made)
    )
    return code, err


@dataclass(frozen=True)
class Left:
    """A session that is not its agent yet. `stuck`: that takes its person, and is not tried again by itself."""

    conn: str
    here: str
    name: str
    called: str = ""
    why: str = ""
    stuck: bool = False
    since: float = 0

    @property
    def path(self) -> Path:
        return WAITING / f"{self.here.replace('=', '-') or self.conn}.{self.name}.json"

    def put(self, **changed: Any) -> None:
        private_folder(WAITING)
        private(self.path, json.dumps({**self.__dict__, "since": self.since or time.time(), **changed}))

    def failed(self, **found: Any) -> None:
        """What a try found. Who signed in while it ran has said that it starts afresh, and that stands."""
        now = kept(self.path) if self.since else None
        if now is None or now.since == self.since:
            self.put(**found)

    def done(self) -> None:
        self.path.unlink(missing_ok=True)

    @contextmanager
    def alone(self) -> Iterator[None]:
        """One join of a session at a time: a command's, and the one of the process that joins later, would both make its
        relay. Each session locks its own byte of one file, so no session waits for another and no file is left of it."""
        private_folder(WAITING)
        with open(WAITING / "joining", "w", encoding="utf-8") as lock:
            fcntl.lockf(lock, fcntl.LOCK_EX, 1, zlib.crc32(self.path.name.encode()))
            yield

    def join(self, new: bool = False) -> str:
        """:raises Problem: kept, with why, for later"""
        try:
            with self.alone():
                agent = join(self.conn, self.here, self.name, self.called, new)
        except Gone:
            self.done()
            raise
        except Problem as exc:
            self.failed(why=str(exc), stuck=not exc.later)
            raise
        except Exception as exc:  # prawduct:allow prawduct/broad-except -- a fault in one is kept with it, never the others' end
            say(f"messages: {self.name}: {fault(exc)}")
            trouble = Problem(f"aidc itself failed on it ({fault(exc)})", later=True)
            self.failed(why=str(trouble))
            raise trouble from None
        self.done()
        return agent


def fault(exc: BaseException) -> str:
    """What failed and where. Of its own words only the system's: others can hold what was being read."""
    frames = traceback.extract_tb(exc.__traceback__)
    at = next((f for f in reversed(frames) if f.filename == __file__), frames[-1])
    words = f": {exc.strerror}" if isinstance(exc, OSError) and exc.strerror else ""
    return f"{type(exc).__name__}{words} at {Path(at.filename).name}:{at.lineno}"


def kept(path: Path) -> Left | None:
    """What is kept of a session that is not its agent yet, or None when nothing is."""
    try:
        said = json.loads(path.read_text(encoding="utf-8"))
        return Left(**{k: v for k, v in said.items() if k in Left.__dataclass_fields__})
    except FileNotFoundError:
        return None
    except (OSError, ValueError, TypeError, AttributeError) as exc:
        say(f"{path} cannot be read ({type(exc).__name__}): aidc messages join for its session")
        return None


def waiting() -> list[Left]:
    return [left for left in map(kept, sorted(WAITING.glob("*.json"))) if left is not None]


def release() -> None:
    """Has all that is left tried again, with its whole time before it."""
    for left in waiting():
        left.put(stuck=False, since=time.time())
    start_later()


def still_waiting() -> list[Left]:
    """What is left, without what nobody tries any more and has ended or is an agent by now."""
    found = []
    for left in waiting():
        if left.stuck:
            code, out, _ = ask_place(left.conn, left.here, left.name, "status")
            if code == GONE or re.search(r"^\S+/\S+, in ", out, re.MULTILINE):
                left.done()
                continue
        found.append(left)
    return found


def created(name: str) -> None:
    """A session was just made. Messages never hold it up, and what can be done later is."""
    here = os.environ.get("AIDC_HERE", "")
    left = Left(CONN or "local", here, name)
    try:
        if setting() is None:
            return
        left.done()  # of an earlier session of this name
        say(f"messages: {name} is {left.join(new=True)}")
    except Problem as exc:
        say(f"messages: none in {name} yet: {exc}{'. It joins by itself later' if exc.later else ''}")
        if exc.later:
            start_later()
    except Gone:
        say(f"messages: none in {name}: it is not running")


def start_later() -> None:
    """Goes on with what is left, in a process of its own that outlives this one."""
    if not any(not left.stuck for left in waiting()):
        return
    try:
        if LATER_LOG.exists() and LATER_LOG.stat().st_size > LATER_LOG_BYTES:
            private(LATER_LOG, LATER_LOG.read_text(encoding="utf-8", errors="replace")[-LATER_LOG_BYTES // 2:])
        log = os.open(LATER_LOG, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    except OSError:
        log = os.open(os.devnull, os.O_WRONLY)
    try:
        subprocess.Popen(
            [sys.executable, "-B", str(Path(__file__)), "+later"],
            stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True, cwd="/",
        )
    finally:
        os.close(log)


def note(text: str) -> None:
    """A line in the log of the process that joins later, with when."""
    say(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {text}")


def later() -> None:
    """Joins what is left until nothing is. One of these runs at a time; an update that took this aidc away ends it,
    and the next command starts another."""
    private_folder(WAITING)
    with open(WAITING / "lock", "w", encoding="utf-8") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        tries = 0
        while Path(__file__).exists():
            left = [one for one in waiting() if not one.stuck]
            if not left:
                return
            for one in left:
                try:
                    if time.time() - one.since > GIVE_UP:
                        days = GIVE_UP // (24 * 3600)
                        note(f"{one.name}: given up after {days} days ({one.why})")
                        one.put(stuck=True, why=f"{one.why}. It was tried for {days} days: aidc messages join {one.name}")
                        continue
                    note(f"{one.name} is {one.join()}")
                except Problem as exc:
                    if str(exc) != one.why:
                        note(f"{one.name}: {exc}")
                except Gone:
                    note(f"{one.name} has ended")
                except OSError as exc:  # what became of it could not be written down
                    note(f"{one.name}: {fault(exc)}")
            # A session that came meanwhile does not wait as long as one that has failed for hours.
            until, known = time.time() + WAITS[min(tries, len(WAITS) - 1)], {(one.path, one.since) for one in left}
            tries += 1
            while time.time() < until:
                time.sleep(WAITS[0])
                if {(one.path, one.since) for one in waiting() if not one.stuck} - known:
                    tries = 0
                    break


# ---- the commands


def set_service(args: list[str]) -> None:
    path = CONFIG_DIR / "synced" / "messages.yaml"
    if not args:
        chosen = needed()
        print(chosen.url)
        print(f"  certificate authority:          {'its own' if chosen.ca else 'a public one'}")
        print(f"  Claude Code's own messages:     {'allowed' if chosen.claude_messages else 'refused in sessions that have joined'}")
        return
    if args == ["none"]:
        path.unlink(missing_ok=True)
        print("No messaging service any more. Sessions that have joined stay so: aidc messages leave <session>")
        return
    url, said, rest = "", {}, list(args)
    while rest:
        arg = rest.pop(0)
        if arg == "--ca":
            if not rest:
                fail("--ca needs a file", 2)
            try:
                said["ca"] = Path(rest.pop(0)).expanduser().read_text(encoding="utf-8")
            except (OSError, ValueError) as exc:
                raise Problem(f"the certificate authority cannot be read: {exc}") from exc
            if "BEGIN CERTIFICATE" not in said["ca"] or "PRIVATE KEY" in said["ca"]:
                raise Problem("--ca takes a file with certificates in it, and no key")
        elif arg == "--allow-http":
            said["allow_http"] = True
        elif arg == "--claude-messages":
            said["claude_messages"] = True
        elif arg.startswith("-") or url:
            fail(f"aidc messages service <address> [--ca FILE] [--allow-http] [--claude-messages], and not {arg}", 2)
        else:
            url = arg
    said = {"url": url_of(url, "allow_http" in said), **said}
    import connections  # noqa: PLC0415 -- the sessions' path does without it

    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    yamlfile.write(path, yamlfile.dump(said, COMMENT))
    print(f"Sessions made from now on get their messages from {said['url']}.")
    connections.say_sharing("messages.yaml", "without your login: aidc login on one of them signs it in")
    if person().get("url") != said["url"]:
        print("Next: aidc login messages")


def show() -> None:
    chosen = needed()
    who = signed_in(chosen)
    print(f"You are {who.get('name')}, at {chosen.url}\n")
    print(client(STATE, "contacts"), end="")
    for left in still_waiting():
        print(none_yet(left.name, left.why, left.stuck))
    for conn, code, said in ask_servers("+waiting"):
        if code != 0:
            print(f"\nWhether sessions that aidc's server on {conn} made are left out is not known: {last(said)}")
            continue
        for line in said.splitlines():
            one = json.loads(line)
            print(none_yet(f"{one['name']} (made by aidc's server on {conn})", one["why"], one["stuck"]))


def none_yet(name: str, why: str, stuck: bool) -> str:
    return f"\n{name} gets none yet: {why}{'' if stuck else ' (it is tried again by itself)'}"


def one_session(command: str, args: list[str]) -> tuple[str, str]:
    """The session a command names, if any, and --as."""
    name = called = ""
    rest = list(args)
    while rest:
        arg = rest.pop(0)
        if arg == "--as" and command == "join":
            called = rest.pop(0) if rest else ""
            if not NAME.fullmatch(called):
                fail("--as needs a name: lowercase letters, digits and dashes, at most 31", 2)
        elif arg.startswith("-") or name:
            fail(f"aidc messages {command} [<session>]{' [--as NAME]' if command == 'join' else ''}, and not {arg}", 2)
        elif not NAME.fullmatch(arg):
            fail(f"'{arg}' cannot be a session's name", 2)
        else:
            name = arg
    return name, called


def about_session(command: str, args: list[str]) -> int:
    name, called = one_session(command, args)
    if not name:
        return about_folder(command, called)
    left = Left(CONN or "local", os.environ.get("AIDC_HERE", ""), name, called)
    try:
        if command == "join":
            left.done()
            try:
                agent = left.join()
            except Problem:
                start_later()
                raise
            if ask_place(left.conn, left.here, name, "--hooks")[1].strip() == "no":
                print(f"{name} is {agent}, and gets its messages once Claude in it has started again: aidc restart {name}{SWITCH}")
                print("Claude was started there before it could have them. It goes on with its conversation.")
            else:
                print(f"{name} is {agent}. It gets its messages within a few seconds.")
            return 0
        if command == "check":  # its way there too: the service may be at another address now
            open_way(needed(), left.conn, left.here, name)
            if not re.search(r"^\S+/\S+, in ", ask_place(left.conn, left.here, name, "status")[1], re.MULTILINE):
                why = next((f" yet: {one.why}" for one in waiting() if one.path == left.path), "")
                raise Problem(f"{name} gets no messages{why or f': aidc messages join {name}'}")
            code, _, err = ask_place(left.conn, left.here, name, "check", show=True)
            if code == GONE:
                raise Gone
            sys.stderr.write(err)
            return code
        left.done()
        code, out, err = ask_place(left.conn, left.here, name, "leave")
        must(code, err, name)
        print(out, end="")
        chosen = setting()
        if chosen is not None:
            ask_place(left.conn, left.here, name, "--no-way", "{}:{}".format(*chosen.address))
        return 0
    except Gone:
        raise Problem(f"no such session: {name}") from None


def about_folder(command: str, called: str) -> int:
    """Claude Code in this folder, that aidc did not make: the messaging client as its own docs have it."""
    if command != "join":
        return subprocess.run([program(), command], env=environment(None), check=False).returncode
    chosen = needed()
    called = called or re.sub(r"[^a-z0-9]+", "-", Path.cwd().name.lower()).strip("-")[:31].strip("-")
    if not called:
        fail("this folder's name makes no agent's name: say one with --as", 2)
    made = ticket(chosen, called, direct=False)
    if made["state"] != "away" and not is_agent(made["agent"], client(None, "status")):
        raise Problem(f"{made['agent']} is another session now. Under another name: aidc messages join --as <name>")
    return subprocess.run(
        [program(), "join", "--stdin"], env=environment(None), input=json.dumps(made), text=True, check=False
    ).returncode


def main(argv: list[str]) -> int:
    command, args = (argv[0], argv[1:]) if argv else ("", [])
    if command in ("-h", "--help", "help") or any(a in ("-h", "--help") for a in args):
        print(USAGE, end="")
    elif command == "+created":
        created(args[0])
    elif command == "+later":
        later()
    elif command == "+start-later":
        start_later()
    elif command == "+release":
        release()
    elif command == "+waiting":
        for left in still_waiting():
            print(json.dumps({"name": left.name, "why": left.why, "stuck": left.stuck}))
    elif command == "+login-row":
        row = login_row()
        if row is not None:
            print("\t".join(("message", *row)))
    elif command == "+server-key":
        server_key()
    elif command == "+address":
        chosen = setting()
        if chosen is not None:
            print(*chosen.address)
    elif command == "service":
        set_service(args)
    elif command in ("join", "leave", "check"):
        return about_session(command, args)
    elif command in PASSED_ON:
        signed_in(needed())
        return subprocess.run([program(), command, *args], env=environment(STATE), check=False).returncode
    elif command == "":
        show()
        start_later()
    else:
        fail(f"unknown messages subcommand: {command} (aidc messages --help)", 2)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
    except (Problem, yamlfile.YamlFileError) as problem:
        fail(str(problem))
