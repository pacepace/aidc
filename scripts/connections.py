#!/usr/bin/env python3
"""aidc's connections: the named places sessions run (docs/guide/connections.md).

`aidc connection add|list|use|remove|log` (cmd-connection.sh), and what scripts/lib/connections.sh asks:

    names          each connection that was added, "<name> <how it is reached> <type>" a line
    config <name>  writes the config an added cluster's scripts read, and prints its path
    over <name> <command> [args]   runs an aidc command on another machine (remote.py)

An added connection is two files. The first is all that other machines ever see:

    ~/.config/aidc/synced/connection-<name>.yaml      its type and address, shared by `aidc sync`
    ~/.config/aidc/connections/<name>/settings.yaml   this machine's own: where its login is

What is shared is data from another machine: each value is checked before use, and one this aidc does
not know is left out. Standard library only; Python 3.9.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, NoReturn

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS / "lib"))

import kubeconfig  # noqa: E402
import remote  # noqa: E402
import runthere  # noqa: E402
import yamlfile  # noqa: E402

HOME = Path(os.environ["HOME"])
CONFIG_DIR = HOME / ".config" / "aidc"
CONFIG = CONFIG_DIR / "config.yaml"
SYNCED = CONFIG_DIR / "synced"
STATE = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local" / "state") / "aidc" / "connections"

NAME = re.compile(r"[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?")
LABEL = re.compile(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?")
OBJECT = re.compile(r"[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?")
#: What a shared cluster may say besides its type, each a key of the `kubernetes:` block but the
#: address, and the form it must have. Without the storage class another machine could not make a session.
SHARED = {
    "user": LABEL,
    "namespace_prefix": LABEL,
    "storage_class": OBJECT,
    "session_storage_class": OBJECT,
    "runtime_class": OBJECT,
}
MACHINE = re.compile(r"[0-9a-f]{32}")
#: How long a place is given to say whether it answers.
PROBE_LIMIT = 15.0
SHARED_COMMENT = (
    "An aidc connection, the same on each of your machines (aidc sync). No login is in it."
)
OWN_COMMENT = "What this machine has of its own for this connection. The keys are those of the kubernetes: block."
OWN_SSH_COMMENT = "How this machine reaches it, when not at the address the others use."

USAGE = """\
aidc connection <subcommand>

A connection is somewhere your sessions run. It is made once, with a name. After that you use the name:
aidc create demo --on <name>.

  list                 yours: name, type, which is the default, and whether it answers
  add <name> cluster --kubeconfig FILE [--context NAME] [--user NAME] [--storage-class NAME]
                       a Kubernetes cluster. FILE is your login to it, and stays where it is.
                       The user and the storage class are found with it; the switches say them
                       when they cannot be. --admin-kubeconfig FILE: the cluster admin's
                       login, if you have it too, for admin work only
  add <name> remote --ssh HOST
                       Docker on another of your machines, by the aidc installed there. HOST is what
                       you give ssh: a name, an address, or user@host
  add <name> tmux [--ssh HOST]
                       sessions with no container: Claude as you, in tmux, on this machine or on
                       that one. NO network filter, git approvals or record. Never the default:
                       say --on <name> each time
  use <name>           new sessions, and commands that name none, go there from now on
  remove <name>        forget it. Its sessions are left alone
  log [<name>]         what aidc's server did in sessions on this machine, where you let it in
                       (aidc mcp connect). Another machine has its own: aidc connection log --on mac

local is Docker on this machine. cluster is the one in the kubernetes: block of your config, if it
has one. Neither has to be added. With aidc sync paired, the others are on all your machines; each
machine has its own login (aidc login). A machine you added is itself under the same name there.
"""


class ConnectionProblem(Exception):
    """What a person is told, and the command then ends."""


@dataclass
class Connection:
    """One connection. `problem` says why it cannot be used, "" when it can."""

    name: str
    type: str
    shared: dict[str, Any] = field(default_factory=dict)
    built_in: bool = False
    problem: str = ""

    @property
    def folder(self) -> Path:
        """What this machine keeps for it."""
        return CONFIG_DIR / "connections" / self.name

    @property
    def own(self) -> Path:
        return self.folder / "settings.yaml"

    @property
    def is_here(self) -> bool:
        """Whether it is this machine itself, whatever its type."""
        return (
            self.type == "local"
            or (self.type == "tmux" and self.built_in)
            or (bool(self.shared.get("machine")) and self.shared["machine"] == machine_id())
        )

    @property
    def reached(self) -> str:
        """How a command gets there, as lib/connections.sh knows it: local, tmux, cluster or ssh. For one that
        cannot be used, its type, which that refuses with the reason."""
        if self.problem or self.type == "cluster":
            return self.type
        if not self.is_here:
            return "ssh"
        return "tmux" if self.type == "tmux" else "local"

    def over_ssh(self) -> remote.Machine:
        """The other machine it is on, at the address this one reaches it by."""
        kind = "tmux" if self.type == "tmux" else "local"
        return remote.Machine(self.name, self.shared["ssh"], kind)


def machine_id() -> str:
    """This machine's own id (lib/machine.sh makes it), "" when it has none yet."""
    try:
        text = (CONFIG_DIR / "machine-id").read_text(encoding="utf-8").strip()
    except (OSError, ValueError):
        return ""
    return text if MACHINE.fullmatch(text) else ""


def shared_file(name: str) -> Path:
    return SYNCED / f"connection-{name}.yaml"


def read_added(name: str) -> Connection:
    """One added connection, checked."""
    conn = Connection(name, "unusable")
    path = shared_file(name)
    try:
        if path.is_symlink():
            raise yamlfile.YamlFileError(f"{path} is a link")
        said = yamlfile.read_mapping(path, max_bytes=65536)
    except yamlfile.YamlFileError as exc:
        conn.problem = str(exc)
        return conn
    kind = said.get("type")
    if said.get("name") != name or not isinstance(kind, str) or not NAME.fullmatch(kind):
        conn.problem = f"{path} is not a connection named {name}"
        return conn
    conn.type = kind
    if kind in ("remote", "tmux"):
        return read_machine(conn, said)
    if kind != "cluster":
        conn.problem = f"this aidc does not know connections of type {kind}: aidc update"
        return conn
    server = said.get("server")
    if not kubeconfig.valid_server(server):
        conn.type, conn.problem = "unusable", f"{path}: server is not the address of a cluster"
        return conn
    conn.shared["server"] = server
    for key, form in SHARED.items():
        value = said.get(key)
        if value is None:
            continue
        if not isinstance(value, str) or not form.fullmatch(value):
            conn.type, conn.problem = "unusable", f"{path}: {key} is not a name"
            return conn
        conn.shared[key] = value
    return conn


def read_machine(conn: Connection, said: dict[str, Any]) -> Connection:
    """The rest of a connection to another machine: which one it is, and its address."""
    path, own = shared_file(conn.name), {}
    if conn.own.exists():
        try:
            own = yamlfile.read_mapping(conn.own)
        except yamlfile.YamlFileError as exc:
            conn.problem = str(exc)
            return conn
    address, machine = own.get("ssh", said.get("ssh")), said.get("machine")
    if not isinstance(machine, str) or not MACHINE.fullmatch(machine):
        conn.problem = f"{path} does not say which machine it is"
    elif conn.type == "tmux" and address is None:
        conn.shared = {"machine": machine}
        if machine != machine_id():
            conn.problem = (
                "it is on another machine, and this one has no address for it: "
                f"aidc connection add {conn.name} tmux --ssh HOST"
            )
        return conn
    elif not runthere.valid_address(address):
        conn.problem = f"{conn.own if 'ssh' in own else path}: ssh is not an address"
    else:
        conn.shared = {"machine": machine, "ssh": address}
    if conn.problem:
        conn.type = "unusable"
    return conn


def added() -> list[Connection]:
    """Every connection that was added, by name. A copy Syncthing set aside has a dot in its name."""
    names = (p.name[len("connection-") : -len(".yaml")] for p in SYNCED.glob("connection-*.yaml"))
    return [read_added(n) for n in sorted(names) if NAME.fullmatch(n) and n != "local"]


def main_config() -> dict[str, Any]:
    return yamlfile.read_mapping(CONFIG) if CONFIG.exists() else {}


def everything(config: dict[str, Any]) -> list[Connection]:
    """Every connection, the built-in ones first. The config's own block is `cluster` before an added one."""
    here = os.environ.get("AIDC_HERE", "")
    if here:  # asked by another machine: about this one place of this one
        return [Connection(here.partition("=")[2], here.partition("=")[0], built_in=True)]
    block = (
        [Connection("cluster", "cluster", built_in=True)]
        if isinstance(config.get("kubernetes"), dict)
        else []
    )
    return [
        Connection("local", "local", built_in=True),
        *block,
        *(c for c in added() if not block or c.name != "cluster"),
    ]


def each_place(everyone: list[Connection]) -> list[Connection]:
    """The same, each place once: this machine's Docker is `local` only when it has no name of its own."""
    named = any(c.type == "remote" and c.is_here for c in everyone)
    return [c for c in everyone if not (named and c.type == "local")]


def find(name: str, config: dict[str, Any]) -> Connection:
    for conn in everything(config):
        if conn.name == name:
            return conn
    raise ConnectionProblem(f"there is no connection named {name} (aidc connection list)")


def cluster_settings(conn: Connection, config: dict[str, Any]) -> dict[str, Any]:
    """An added cluster's `kubernetes:` block: what is shared, then what this machine says itself."""
    if conn.built_in:
        return dict(config["kubernetes"])
    block = {k: v for k, v in conn.shared.items() if k != "server"}
    if conn.own.exists():
        block.update(yamlfile.read_mapping(conn.own))
    block.setdefault("kubeconfig", str(conn.folder / "kubeconfig"))
    return block


def write_config(name: str, block: dict[str, Any], config: dict[str, Any]) -> Path:
    """The user's config with this cluster as its `kubernetes:` block."""
    path = STATE / f"{name}.yaml"
    whole = {k: v for k, v in config.items() if k not in ("kubernetes", "connection", "backend")}
    whole["kubernetes"] = block
    yamlfile.write(path, yamlfile.dump(whole, "Made by aidc on each use. Change nothing here."))
    return path


def login_of(block: dict[str, Any]) -> kubeconfig.Login:
    """The login a cluster's settings name, read from its file."""
    path = Path(
        str(
            block.get("kubeconfig")
            or os.environ.get("KUBECONFIG", "").split(":")[0]
            or HOME / ".kube/config"
        )
    )
    return kubeconfig.login(
        yamlfile.read_mapping(path.expanduser()), str(block.get("context") or "")
    )


def whose_area(login: kubeconfig.Login) -> tuple[str, str]:
    """The namespace prefix and the user of a login aidc made, ("", "") for any other."""
    sub = kubeconfig.token_claims(login.token).get("sub")
    m = (
        re.fullmatch(r"system:serviceaccount:(.+)-u-(.+):aidc-user(-.+)?", sub)
        if isinstance(sub, str)
        else None
    )
    if m is None:
        m = re.fullmatch(r"(.+)-u-(.+)", login.namespace)
    if m is None or not LABEL.fullmatch(m.group(1)) or not LABEL.fullmatch(m.group(2)):
        return "", ""
    return m.group(1), m.group(2)


def found_storage_class(name: str, block: dict[str, Any], config: dict[str, Any]) -> str:
    """The storage class of the user's disk, asked of the cluster."""
    path = write_config(f"{name}.new", {**block, "storage_class": "unknown"}, config)
    try:
        done = subprocess.run(
            ["bash", str(SCRIPTS / "k8s" / "disk-class.sh")],
            env={**os.environ, "AIDC_CONNECTION_CONFIG": str(path), "AIDC_CONNECTION": name},
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
    finally:
        path.unlink(missing_ok=True)
    got = done.stdout.strip()
    if done.returncode != 0 or not OBJECT.fullmatch(got):
        why = (done.stderr.strip() or "the cluster has no disk for this user yet").splitlines()[-1]
        raise ConnectionProblem(
            f"cannot tell the storage class of your disk there ({why.replace('[aidc] error: ', '')}): "
            "add --storage-class NAME (the cluster's admin knows it); nothing was added"
        )
    return got


CLUSTER_SWITCHES = ("kubeconfig", "context", "user", "storage-class", "admin-kubeconfig")
SWITCHES = {**{key: ("cluster",) for key in CLUSTER_SWITCHES}, "ssh": ("remote", "tmux")}


def add(args: list[str]) -> None:
    given: dict[str, str] = {}
    words: list[str] = []
    while args:
        arg = args.pop(0)
        if arg.startswith("--"):
            key, eq, value = arg[2:].partition("=")
            if key not in SWITCHES:
                raise ConnectionProblem(f"unknown switch: --{key} (aidc connection --help)")
            if not eq:
                value = args.pop(0) if args else ""
            if not value:
                raise ConnectionProblem(f"--{key} needs a value")
            given[key] = value
        else:
            words.append(arg)
    if len(words) != 2:
        raise ConnectionProblem(
            "say its name and its type: aidc connection add <name> cluster --kubeconfig FILE, <name> remote --ssh HOST, or <name> tmux"
        )
    name, kind = words
    if not NAME.fullmatch(name):
        raise ConnectionProblem(
            f"'{name}' cannot be a name: lowercase letters, digits and dashes, at most 32"
        )
    if name == "local" or kind == "local":
        raise ConnectionProblem(
            "Docker on this machine is always there, as local: there is nothing to add"
        )
    if kind not in ("cluster", "remote", "tmux"):
        raise ConnectionProblem(
            f"'{kind}' is not a type of connection: cluster, remote and tmux are"
        )
    for key in given:
        if kind not in SWITCHES[key]:
            raise ConnectionProblem(f"--{key} is not about a connection of type {kind}")
    config = main_config()
    known = {c.name: c for c in everything(config)}
    conn = known.get(name)
    known_elsewhere = (
        conn is not None and conn.type == kind == "tmux"
    )  # with no address from here yet
    if conn is not None and not known_elsewhere and (conn.problem or conn.type != kind):
        raise ConnectionProblem(
            f"{name} is there and cannot be used: {conn.problem} (aidc connection remove {name} forgets it)"
            if conn.problem
            else f"{name} is a connection of type {conn.type} already: choose another name"
        )
    if kind in ("remote", "tmux"):
        add_machine(name, kind, given.get("ssh", ""), known)
        return
    if name == "cluster" and name in known and known[name].built_in:
        share_block(config, given)
        return
    add_cluster(name, given, config, known)


def share_block(config: dict[str, Any], given: dict[str, str]) -> None:
    """`add cluster cluster` with a `kubernetes:` block: the user's other machines get it too."""
    if given:
        raise ConnectionProblem(
            f"cluster is the kubernetes: block of {CONFIG}: change it there, or give this one another name"
        )
    block = config["kubernetes"]
    shared: dict[str, Any] = {"server": login_of(block).server}
    shared.update(
        {
            k: block[k]
            for k in SHARED
            if isinstance(block.get(k), str) and SHARED[k].fullmatch(block[k])
        }
    )
    write_shared("cluster", shared)
    say(
        f"cluster, from the kubernetes: block of {CONFIG}, is now one of the connections your machines share"
    )
    say_sharing()


def add_cluster(
    name: str, given: dict[str, str], config: dict[str, Any], known: dict[str, Connection]
) -> None:
    """A cluster under a name of its own, or this machine's login to one another machine shared."""
    if "kubeconfig" not in given:
        raise ConnectionProblem(
            "say where your login to it is: --kubeconfig FILE (an admin of the cluster gives you one)"
        )
    path = Path(os.path.abspath(os.path.expanduser(given["kubeconfig"])))
    if SYNCED.resolve() in path.resolve().parents:
        raise ConnectionProblem(
            f"{path} is in the folder your machines share, and a login must never be: move it first"
        )
    try:
        login = kubeconfig.login(yamlfile.read_mapping(path), given.get("context", ""))
    except kubeconfig.KubeconfigError as exc:
        raise ConnectionProblem(f"{path} cannot be used: {exc}") from exc
    conn = known.get(name)
    prefix, user = whose_area(login)
    user = given.get("user") or user
    if user and not LABEL.fullmatch(user):
        raise ConnectionProblem(
            f"'{user}' is not the name of an aidc user (lowercase letters, digits and dashes)"
        )
    if conn is None:
        for other in known.values():
            if other.type == "cluster" and same_cluster(other, login, config, prefix, user):
                raise ConnectionProblem(
                    f"that cluster is a connection already: {other.name}. Use that name, or aidc connection remove {other.name} first"
                    if not other.built_in
                    else f"that cluster is a connection already: {other.name}, the kubernetes: block of {CONFIG}. "
                    "Use that name (aidc connection add cluster cluster shares it with your other machines), or take the block out first"
                )
    elif conn.shared["server"] != login.server:
        say(
            f"note: {path} reaches it at {login.server}, and the connection says {conn.shared['server']}: check that they are one cluster"
        )
    own: dict[str, Any] = {"kubeconfig": str(path), "context": login.context}
    if "admin-kubeconfig" in given:
        admin = Path(os.path.abspath(os.path.expanduser(given["admin-kubeconfig"])))
        try:
            kubeconfig.login(yamlfile.read_mapping(admin))
        except kubeconfig.KubeconfigError as exc:
            raise ConnectionProblem(f"{admin} cannot be used: {exc}") from exc
        own["admin_kubeconfig"] = str(admin)
    shared = dict(conn.shared) if conn is not None else {"server": login.server}
    if conn is None:
        if prefix and prefix != "aidc":
            shared["namespace_prefix"] = prefix
        if user:
            shared["user"] = user
    elif user and user != shared.get("user"):
        own["user"] = user
    if "storage-class" in given:
        if not OBJECT.fullmatch(given["storage-class"]):
            raise ConnectionProblem(
                f"'{given['storage-class']}' is not the name of a storage class"
            )
        shared["storage_class"] = given["storage-class"]
    elif "storage_class" not in shared:
        block = {k: v for k, v in shared.items() if k != "server"}
        shared["storage_class"] = found_storage_class(name, {**block, **own}, config)
    target = Connection(name, "cluster")
    if target.own.exists():  # what was set there by hand stays
        own = {**yamlfile.read_mapping(target.own), **own}
    yamlfile.write(target.own, yamlfile.dump(own, OWN_COMMENT))
    write_shared(name, shared)
    who = f" as {user}" if user else ""
    say(f"{name}: the cluster at {login.server}{who}, with your login in {path}")
    say(f"use it with --on {name}, or for everything with aidc connection use {name}")
    say_sharing()


def add_machine(name: str, kind: str, address: str, known: dict[str, Connection]) -> None:
    """Docker on another machine, which says itself which one it is, or tmux on that or on this one."""
    if not address and kind == "remote":
        raise ConnectionProblem(
            f"say how ssh reaches it: aidc connection add {name} remote --ssh HOST (or user@host)"
        )
    if address and not runthere.valid_address(address):
        raise ConnectionProblem(
            f"'{address}' is not an address: a name, an IP address or user@host (a port goes in ~/.ssh/config)"
        )
    there = remote.Machine(name, address, "tmux" if kind == "tmux" else "local")
    machine = meet(there) if address else this_machine()
    conn = known.get(name)
    if conn is not None and conn.shared["machine"] != machine:
        raise ConnectionProblem(
            f"{name} is another machine than {f'the one at {address}' if address else 'this one'}: give this one another name"
        )
    if kind == "tmux":
        has_tmux(there if address else None)
    if conn is not None:
        if address and conn.shared.get("ssh") != address:
            yamlfile.write(conn.own, yamlfile.dump({"ssh": address}, OWN_SSH_COMMENT))
        say(
            f"{name}: {f'from this machine it is reached at {address}' if address else 'there already'}"
        )
        return
    for other in known.values():
        if other.type == kind and other.shared.get("machine") == machine:
            raise ConnectionProblem(
                f"that machine is a connection already: {other.name}. Use that name, or aidc connection remove {other.name} first"
            )
    shutil.rmtree(Connection(name, kind).folder, ignore_errors=True)  # of one forgotten elsewhere
    write_shared(name, {"machine": machine, **({"ssh": address} if address else {})}, kind)
    where = f"the machine at {address}" if address else "this machine"
    which = ", which is this one" if address and machine == machine_id() else ""
    if kind == "tmux":
        say(
            f"{name}: tmux on {where}{which}, with no container. Claude runs there as you, and asks before it acts"
        )
        say("aidc has no network filter, git approvals or record there (docs/guide/connections.md)")
        say(f"use it with --on {name}, each time: it is never the default")
    else:
        say(f"{name}: Docker on {where}{which}")
        say(f"use it with --on {name}, or for everything with aidc connection use {name}")
    say_sharing()


def this_machine() -> str:
    """This machine's own id, made when it has none yet (lib/machine.sh)."""
    script = '. "$1/lib/machine.sh" && aidc_machine_id'
    done = subprocess.run(
        ["bash", "-c", script, "_", str(SCRIPTS)], stdout=subprocess.PIPE, text=True, check=False
    )
    if done.returncode != 0:
        raise ConnectionProblem("nothing was added")
    return done.stdout.strip()


def has_tmux(there: remote.Machine | None) -> None:
    """Refuses a machine with no tmux, this one or another."""
    if there is None:
        if shutil.which("tmux") is None:
            raise ConnectionProblem(
                "tmux is not installed here, or not on your PATH; nothing was added"
            )
        return
    said = remote.ask(there, ["+probe"])
    if said.problem or said.code != 0:
        why = said.problem or remote.last_line(said.err)
        raise ConnectionProblem(f"{why}; nothing was added")


def meet(machine: remote.Machine) -> str:
    """The id of another machine, asked of the aidc there. When it does not let this machine in and
    somebody is at the terminal, ssh is set up first."""
    said = remote.ask(machine, [], where=False)
    if said.problem and remote.can_be_let_in(said):
        if remote.let_in(machine):
            said = remote.ask(machine, [], where=False)
    if said.problem or said.code != 0:
        why = said.problem or remote.last_line(said.err)
        raise ConnectionProblem(
            f"{why.replace(f'aidc login {machine.name}', 'run this in a terminal')}; nothing was added"
        )
    m = re.fullmatch(r"aidc (\S+) machine ([0-9a-f]{32})", said.out.strip())
    if m is None:
        raise ConnectionProblem(
            f"{machine.address} did not say which machine it is; nothing was added"
        )
    return m.group(2)


def same_cluster(
    other: Connection, login: kubeconfig.Login, config: dict[str, Any], prefix: str, user: str
) -> bool:
    """Whether a connection is this cluster, in the same user's area: two would show each session twice."""
    block = cluster_settings(other, config)
    try:
        theirs = login_of(block)
        same = theirs.server == login.server or bool(
            login.ca_data and login.ca_data == theirs.ca_data
        )
    except (kubeconfig.KubeconfigError, yamlfile.YamlFileError):
        same = other.shared.get("server") == login.server
    me = os.environ.get("USER", "")
    return same and (block.get("namespace_prefix") or "aidc", block.get("user") or me) == (
        prefix or "aidc",
        user or me,
    )


def write_shared(name: str, shared: dict[str, Any], kind: str = "cluster") -> None:
    yamlfile.write(
        shared_file(name), yamlfile.dump({"name": name, "type": kind, **shared}, SHARED_COMMENT)
    )


def paired() -> bool:
    return (SYNCED / ".stignore").exists()


def let_through(what: str = "connection-") -> bool:
    """Whether this machine was paired with an ignore list from before files of this kind, which it then
    replaces: with it, none left this machine and none came in."""
    try:
        if not paired() or f"!/{what}" in (SYNCED / ".stignore").read_text(encoding="utf-8"):
            return False
    except (OSError, ValueError):
        return False
    script = '. "$1/lib/claude-sync.sh" && aidc_sync_write_ignore "$2" settings'
    return (
        subprocess.run(
            ["bash", "-c", script, "_", str(SCRIPTS), str(SYNCED)], check=False
        ).returncode
        == 0
    )


def say_sharing(
    what: str = "connection-", login: str = "without its login: each logs in itself"
) -> None:
    let_through(what)
    if paired():
        say(f"your other machines get it too, {login}")
    else:
        say("it is on this machine only until your machines are paired (aidc sync pair)")


def default_line(text: str) -> str:
    m = re.search(r"^connection:[ \t]*[\"']?([A-Za-z0-9_.-]+)", text, re.MULTILINE)
    return m.group(1) if m else ""


def not_read_any_more(text: str) -> str:
    """What to run about a config with only the `backend:` of before, which every command that needs the
    default refuses (scripts/lib/connections.sh, aidc_default_connection). "" when that is not so."""
    old = re.search(r"^backend:[ \t]*[\"']?([a-z0-9]+)", text, re.MULTILINE)
    if default_line(text) or not old:
        return ""
    name = {"docker": "local", "kubernetes": "cluster", "k8s": "cluster"}.get(
        old.group(1), "<name>"
    )
    return f"`backend: {old.group(1)}` in {CONFIG} is not read any more. Run: aidc connection use {name}"


def config_text() -> str:
    try:
        return CONFIG.read_text(encoding="utf-8") if CONFIG.exists() else ""
    except (OSError, ValueError) as exc:
        raise ConnectionProblem(f"cannot read {CONFIG}: {exc}") from exc


def set_default(name: str) -> None:
    """The config's `connection:` line, in the place of the one there or of an old `backend:`. Every other line stays."""
    text = config_text()
    line = f"connection: {name}"
    pattern = (
        r"^connection:.*$" if re.search(r"^connection:", text, re.MULTILINE) else r"^backend:.*$"
    )
    new, n = re.subn(pattern, line, text, count=1, flags=re.MULTILINE)
    if n == 0:
        new = f"{line}   # where new sessions go (aidc connection use)\n{text}"
    new = re.sub(r"^backend:.*\n?", "", new, flags=re.MULTILINE)
    target = CONFIG.resolve()
    yamlfile.write(
        target, new.encode(), (target.stat().st_mode & 0o777) if target.exists() else 0o600
    )


def use(args: list[str]) -> None:
    if not args:
        if why := not_read_any_more(config_text()):
            raise ConnectionProblem(why)
        print(default_line(config_text()) or "local")
        return
    if len(args) != 1:
        raise ConnectionProblem("one name: aidc connection use <name>")
    conn = find(args[0], main_config())
    if conn.problem:
        raise ConnectionProblem(f"{conn.name} cannot be used: {conn.problem}")
    if conn.type == "tmux":
        raise ConnectionProblem(
            f"{conn.name} has no container, so it is never the default: say --on {conn.name} each time"
        )
    set_default(conn.name)
    say(f"new sessions, and commands that name no connection, go to {conn.name} from now on")


def remove(args: list[str]) -> None:
    if len(args) != 1:
        raise ConnectionProblem("one name: aidc connection remove <name>")
    name = args[0]
    if name == "local":
        raise ConnectionProblem("local is Docker on this machine, and is always there")
    config = main_config()
    conn = find(name, config)
    if conn.built_in:
        if not shared_file(name).exists():
            raise ConnectionProblem(
                f"cluster is the kubernetes: block of {CONFIG}: take the block out to forget it"
            )
        shared_file(name).unlink()
        say(
            f"your other machines no longer get cluster from this one. Here it is still the kubernetes: block of {CONFIG}"
        )
        return
    state = STATE / name
    encrypted = (
        (config.get("storage") or {}).get("encrypted_dir")
        if isinstance(config.get("storage"), dict)
        else None
    )
    keys = [state] + (
        [Path(encrypted).expanduser() / "connections" / name]
        if isinstance(encrypted, str) and encrypted
        else []
    )
    if name != "cluster" and any(any((k / "storage-keys").glob("*")) for k in keys):
        raise ConnectionProblem(
            f"this machine keeps the key of your storage there: aidc storage keys forget --on {name}, then this again"
        )
    servers = state / "mcp-servers"
    if servers.exists():
        server = (servers.read_text(encoding="utf-8").split() or ["local"])[0]
        raise ConnectionProblem(
            f"aidc's server ({server}) uses it: aidc mcp disconnect {name} --on {server}, then this again"
        )
    if any((state / "tunnels").glob("*/*.pid")):
        raise ConnectionProblem(
            f"ports of sessions there are open on this machine: aidc proxy <session> clear --on {name}, then this again"
        )
    shared_file(name).unlink()
    if name != "cluster":  # cluster's other files are where the kubernetes: block's are, and stay
        shutil.rmtree(state, ignore_errors=True)
    shutil.rmtree(conn.folder, ignore_errors=True)
    (STATE / f"{name}.yaml").unlink(missing_ok=True)
    say(
        f"{name} is forgotten{', on your other machines too' if paired() else ''}. Its sessions are left alone: what runs there goes on"
    )
    if default_line(config_text()) == name:
        set_default("local")
        say("it was your default: that is local now")


def show(args: list[str]) -> None:
    if args:
        raise ConnectionProblem("aidc connection list takes no arguments")
    if let_through():
        say(
            "this machine did not take your other machines' connections before: it does now. Look again in a minute"
        )
    config = main_config()
    everyone = everything(config)
    unread = not_read_any_more(config_text())
    default = "" if unread else default_line(config_text()) or "local"
    states = states_of(everyone)
    print(f"{'NAME':<20} {'TYPE':<9} {'DEFAULT':<8} STATE")
    for conn in everyone:
        state = states[conn.name]
        print(f"{conn.name:<20} {conn.type:<9} {'yes' if conn.name == default else '':<8} {state}")
    if unread:
        say(f"no default: {unread}")
    elif default not in [c.name for c in everyone]:
        say(f"your default, {default}, is none of these: aidc connection use <name>")


def on(name: str, *command: str) -> list[str]:
    """What to run so that an aidc command, or one of its questions, is asked of a connection."""
    return ["bash", str(SCRIPTS / "on.sh"), name, *command]


def states_of(everyone: list[Connection]) -> dict[str, str]:
    """Whether each answers, in words: the type's own probe says it."""
    usable = [c for c in everyone if not c.problem]
    answers = runthere.ask_all({c.name: on(c.name, "+probe") for c in usable}, PROBE_LIMIT)
    states = {c.name: f"cannot be used: {c.problem}" for c in everyone if c.problem}
    for conn in usable:
        answer = answers[conn.name]
        state = answer.out.strip() if answer.code == 0 else ""
        state = state or f"cannot be asked: {remote.last_line(answer.err)}"
        states[conn.name] = (
            f"this machine: {state}"
            if conn.is_here and conn.type != "local" and not conn.built_in
            else state
        )
    return states


def print_config(args: list[str]) -> None:
    conn = read_added(args[0])
    if conn.problem:
        raise ConnectionProblem(f"{conn.name} cannot be used: {conn.problem}")
    config = main_config()
    print(write_config(conn.name, cluster_settings(conn, config), config))


def print_names(_: list[str]) -> None:
    for conn in added():
        print(conn.name, conn.reached, conn.type)


def log(args: list[str]) -> None:
    """What scripts/served.py wrote down: what servers with a key to this machine asked of it."""
    if len(args) > 1 or (args and not NAME.fullmatch(args[0])):
        raise ConnectionProblem("aidc connection log takes at most one connection's name")
    try:
        lines = (STATE.parent / "served.log").read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        lines = []
    rows = [line.split("\t") for line in lines]
    rows = [r for r in rows if len(r) >= 5 and (not args or r[1] == args[0])]
    if not rows:
        say("aidc's server has done nothing on this machine" + (f" on {args[0]}" if args else ""))
        return
    print(f"{'WHEN':<21} {'CONNECTION':<14} {'COMMAND':<15} {'SESSION':<20} ")
    for when, place, command, session, became, *_ in rows:
        print(f"{when:<21} {place:<14} {command:<15} {session:<20} {became}")


def over(args: list[str]) -> None:
    """An aidc command on another machine, in this terminal."""
    conn = read_added(args[0])
    if conn.problem:
        raise ConnectionProblem(f"{conn.name} cannot be used: {conn.problem}")
    sys.exit(remote.run(conn.over_ssh(), args[1:]))


def say(text: str) -> None:
    print(f"[aidc] {text}", file=sys.stderr)


def fail(text: str, code: int = 1) -> NoReturn:
    say(f"error: {text}")
    sys.exit(code)


COMMANDS = {
    "add": add,
    "list": show,
    "use": use,
    "remove": remove,
    "log": log,
    "names": print_names,
    "config": print_config,
    "over": over,
}


def main(argv: list[str]) -> None:
    if not argv or (argv[0] != "over" and any(a in ("-h", "--help", "help") for a in argv)):
        print(USAGE, end="")
        return
    if argv[0] not in COMMANDS:
        fail(f"unknown connection subcommand: {argv[0]} (aidc connection --help)", 2)
    try:
        COMMANDS[argv[0]](argv[1:])
    except (ConnectionProblem, yamlfile.YamlFileError, kubeconfig.KubeconfigError) as exc:
        fail(str(exc))
    except OSError as exc:
        fail(f"{exc.filename or ''}: {exc.strerror}")


if __name__ == "__main__":
    main(sys.argv[1:])
