"""What aidc's server on another machine, or in a cluster, may do on this one (`aidc mcp connect`).

The server has an ssh key of its own for each connection. Here that key is good for one program, this
one, which ssh starts whatever the server asks for (`command=` in ~/.ssh/authorized_keys):

    aidc --served tmux=desk                  what the key runs: one command of the list below
    aidc --served tmux=desk let-in <id>      takes the public key on stdin, and lets it in
    aidc --served tmux=desk keep-out <id>    takes it away again

Nothing that logs in, changes connections or settings, opens ports or approves pushes is on the list.
What was asked is written down in a small file of this machine's own (`note`), which `aidc connection log`
shows. Standard library only; Python 3.9.
"""

from __future__ import annotations

import fcntl
import getpass
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, NoReturn

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS / "lib"))

import runthere  # noqa: E402

HOME = Path(os.environ["HOME"])
KEYS = HOME / ".ssh" / "authorized_keys"
HOST_KEYS = Path(os.environ.get("AIDC_HOST_KEYS", "/etc/ssh"))
NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,30}")
ID = re.compile(r"[0-9a-f]{16}")
KEY = re.compile(r"(ssh-ed25519) ([A-Za-z0-9+/]{60,100}={0,2})")
#: A name and an email address as git takes them, and nothing a switch could be.
WHO = re.compile(r"[^-\x00-\x1f<>][^\x00-\x1f<>]{0,199}")
PROFILE = re.compile(r"[a-z]{1,16}")


#: What the server asked, a line each: when, the connection, the command, the session, what became of it.
LOG = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local" / "state") / "aidc" / "served.log"
#: How large that file may get. The older half then goes.
LOG_MAX = 256 * 1024
#: Commands that only look. The server asks these every few seconds: each is written down once an hour.
LOOKS = ("+probe", "+sessions", "+session-where", "+follow", "status")


def fail(text: str, code: int = 2) -> NoReturn:
    print(f"[aidc] error: {text}", file=sys.stderr)
    sys.exit(code)


def nothing(args: list[str], kind: str) -> list[str]:
    del kind
    if args:
        raise ValueError("takes nothing")
    return []


def one_session(args: list[str], kind: str) -> list[str]:
    if len(args) != 1 or not NAME.fullmatch(args[0]):
        raise ValueError("takes one session")
    if kind == "local" and args[0] == "git":
        raise ValueError("git is not a session: it decides what may be pushed from here")
    return args


def folder(text: str) -> str:
    """A folder in this person's home, the only place a server may start a session in."""
    path = Path(os.path.realpath(HOME / os.path.expanduser(text)))
    home = Path(os.path.realpath(HOME))
    if home not in path.parents:
        raise ValueError(f"the repo has to be a folder inside {home} here, and {path} is not")
    # A container's repo is its to write: in ~/.ssh it could let itself in, in ~/Library start a program.
    top = path.relative_to(home).parts[0]
    if top.startswith(".") or top == "Library":
        raise ValueError(
            f"{home / top} holds settings and logins, not repos: it is not given to a session"
        )
    return str(path)


def new_session(args: list[str], kind: str) -> list[str]:
    """`create <name>` with the switches a server may give, each written --key=value."""
    given: dict[str, str] = {}
    for arg in args[1:]:
        key, eq, value = arg.partition("=")
        if not eq or not value or key in given:
            raise ValueError(f"{key} is not a switch it takes here")
        given[key] = value
    takes: dict[str, Callable[[str], bool]] = {"--repo": lambda _: True}
    if kind == "local":
        takes["--profile"] = lambda v: bool(PROFILE.fullmatch(v))
        takes["--git-name"] = takes["--git-email"] = lambda v: bool(WHO.fullmatch(v))
    for key, value in given.items():
        if key not in takes or not takes[key](value):
            raise ValueError(f"{key} is not a switch it takes here")
    if "--repo" not in given:
        raise ValueError("needs --repo")
    given["--repo"] = folder(given["--repo"])
    return [*one_session(args[:1], kind), *(f"{k}={v}" for k, v in given.items())]


#: All a server's key may run here, and how each command's arguments are checked.
MAY = {
    "create": new_session,
    "+probe": nothing,
    "+sessions": nothing,
    "+session-where": one_session,
    "status": one_session,
    "+follow": one_session,
    "+send": one_session,
    "kill": one_session,
}


def note(place: str, command: str, session: str, became: str) -> None:
    """Writes down what was asked. Never a prompt: that comes on stdin, which is not read here."""
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    what = "\t".join((place.partition("=")[2], command.lstrip("+"), session or "-", became))
    try:
        LOG.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with open(os.open(LOG, os.O_RDWR | os.O_CREAT, 0o600), "r+", encoding="utf-8") as log:
            fcntl.flock(log, fcntl.LOCK_EX)
            kept = log.read()
            if command in LOOKS and any(
                line.startswith(now[:13]) and line.endswith(f"\t{what}")
                for line in kept.splitlines()
            ):
                return
            log.write(f"{now}\t{what}\n")
            if len(kept) > LOG_MAX:
                log.seek(0)
                log.truncate()
                log.write(kept[len(kept) // 2 :].partition("\n")[2] + f"{now}\t{what}\n")
    except OSError as exc:
        print(f"[aidc] note: {LOG} could not be written: {exc.strerror}", file=sys.stderr)


def serve(place: str) -> None:
    """The command the server asked for, if it is one it may run."""
    kind = place.partition("=")[0]
    asked = os.environ.pop("SSH_ORIGINAL_COMMAND", "")
    try:
        command, *args = runthere.unpacked(asked)
        check = MAY[command]
    except (ValueError, KeyError):
        note(place, "something else", "", "refused")
        fail(
            "this key is aidc's server's: it can create, list, prompt and end sessions here, and nothing else"
        )
    named = args[0] if args and NAME.fullmatch(args[0]) else ""
    try:
        args = check(args, kind)
    except ValueError as exc:
        note(place, command, named, "refused")
        fail(f"{command.lstrip('+')}: {exc}")
    note(place, command, named, "allowed")
    os.execvp("bash", ["bash", str(SCRIPTS / "aidc"), "--here", place, command, *args])


def lines() -> list[str]:
    try:
        return KEYS.read_text(encoding="utf-8", errors="surrogateescape").splitlines()
    except FileNotFoundError:
        return []
    except OSError as exc:
        fail(f"cannot read {KEYS}: {exc.strerror}", 1)


def write(new: list[str]) -> None:
    """~/.ssh/authorized_keys, whole or not at all: half of it would lock its owner out."""
    KEYS.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    target = Path(os.path.realpath(KEYS))
    mode = (target.stat().st_mode & 0o777) if target.exists() else 0o600
    try:
        fd, name = tempfile.mkstemp(prefix=".authorized_keys.", dir=target.parent)
        with open(fd, "w", encoding="utf-8", errors="surrogateescape") as out:
            out.write("".join(f"{line}\n" for line in new))
            os.fchmod(fd, mode)
        os.replace(name, target)
    except OSError as exc:
        fail(f"cannot write {KEYS}: {exc.strerror}", 1)


def without(ident: str) -> list[str]:
    return [line for line in lines() if not line.endswith(f" aidc-mcp:{ident}")]


def let_in(place: str, ident: str) -> None:
    """Lets the key on stdin in, for :func:`serve` and nothing else, and says who and what this machine is."""
    found = KEY.match(sys.stdin.read().strip())
    if found is None:
        fail("that is not a key aidc's server makes")
    known = []
    for path in sorted(HOST_KEYS.glob("ssh_host_*_key.pub")):
        try:
            known.append(" ".join(path.read_text(encoding="ascii").split()[:2]))
        except (OSError, ValueError):
            continue
    if not known:
        fail(
            f"there is no ssh server set up on this machine ({HOST_KEYS} has no key): on a Mac, turn on Remote Login; on Linux, install openssh-server",
            1,
        )
    runs = runthere.there(["aidc", "--served", place]).replace('"', '\\"')
    key = f"{found.group(1)} {found.group(2)}"
    write([*without(ident), f'restrict,command="{runs}" {key} aidc-mcp:{ident}'])
    print(json.dumps({"user": getpass.getuser(), "keys": known}))


def keep_out(ident: str) -> None:
    left = without(ident)
    if len(left) != len(lines()):
        write(left)


if __name__ == "__main__":
    which, rest = sys.argv[1], sys.argv[2:]
    if not rest:
        serve(which)
    elif len(rest) == 2 and ID.fullmatch(rest[1]) and rest[0] == "let-in":
        let_in(which, rest[1])
    elif len(rest) == 2 and ID.fullmatch(rest[1]) and rest[0] == "keep-out":
        keep_out(rest[1])
    else:
        fail("aidc --served is for aidc's server and aidc mcp connect to run")
