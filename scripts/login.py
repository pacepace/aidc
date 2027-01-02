#!/usr/bin/env python3
"""aidc login [<connection>|messages] [--check]: every login aidc needs, for one connection or all of them.

What is logged in is asked of each connection (docker/logins.sh, k8s/logins.sh). What is missing is
done by the command that always did it: `aidc user creds`, `aidc git login`, `aidc claude account add`.
Only getting a cluster login from another of the user's machines is new, and it is here. Another
machine's own logins are asked of it, and made on it, over ssh in this terminal.

`aidc login <connection> --give` is the other machine's side of that, run over ssh: it prints a login
it has just made, never to a terminal. What arrives is data: its address, certificate and token are
taken, and nothing else of it (lib/kubeconfig.py). Standard library only; Python 3.9.
"""

from __future__ import annotations

import dataclasses
import json
import os
import re
import shutil
import socket
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import connections as places
import messages
from connections import kubeconfig, remote, runthere, yamlfile

AIDC = str(places.SCRIPTS / "aidc")
USER = os.environ.get("AIDC_USER_ASKED", "")
ACCOUNT = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*")
FINE = ("ok", "ends")
#: The row of the login to messages: a machine's own, and no connection's. An aidc from before it takes a row it
#: does not know for a Claude account, named by what follows the seventh letter: here, none.
MESSAGES = "message"
HERE = "this machine"

USAGE = """\
aidc login [<connection>|messages] [--check] [--cluster] [--user NAME]

Logs in wherever a login is missing or ended, and skips what is fine. With no connection: all of them.

  --check      only say what is logged in. Exit 1 when something is not
  --cluster    only the login to the cluster itself
  --user NAME  on a cluster: the login this machine keeps for that aidc user

  a cluster         a new login from another of your machines, over ssh (your remote connections, and
                    the ones in sync.peers). If none has one: the command its admin runs, and where
                    the file goes
  another machine   this machine's ssh key is put there; your password there is asked for once. Then
                    what that machine itself needs, of the rest of this list
  GitHub            for the git container: a code you approve in your browser
  Claude accounts   each account whose login ended, in your browser
  messages          with a code that works once, when a messaging service is set (aidc messages).
                    Another machine of yours gets its code from this one, with nothing to type
"""


@dataclass(frozen=True)
class Row:
    """One login of a connection. All but the first three are a cluster's: where the login is kept,
    the aidc user, their namespace, the context to keep it under, whose it is by its token, the
    command an admin makes it again with, and whether the admin's login is on this machine."""

    what: str
    state: str
    detail: str
    file: str = ""
    user: str = ""
    namespace: str = ""
    context: str = ""
    whose: str = ""
    renew: str = ""
    admin: str = ""

    @property
    def title(self) -> str:
        if self.what == "cluster":
            return "the cluster"
        if self.what == "ssh":
            return "the machine, over ssh"
        if self.what == "github":
            return "GitHub"
        if self.what == MESSAGES:
            return "messages"
        return (
            f"Claude account {self.what[len('claude:') :]}"
            if self.what.startswith("claude:")
            else self.what
        )

    @property
    def words(self) -> str:
        said = {
            "ok": "logged in",
            "ends": "logged in",
            "missing": "NOT LOGGED IN",
            "ended": "LOGIN ENDED",
            "refused": "LOGIN REFUSED",
            "unknown": "unknown",
        }.get(self.state, self.state)
        return f"{said}{', ' + self.detail if self.detail else ''}"


def logins(conn: places.Connection, only: str = "") -> list[Row]:
    """What a connection has and lacks, as its own side says it."""
    if conn.problem:
        return [Row("connection", "unknown", conn.problem)]
    if conn.reached == "ssh":
        return machine_logins(conn)
    done = subprocess.run(
        places.on(conn.name, "+logins", *([only] if only else [])),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    rows = rows_of(done.stdout)
    if done.returncode != 0 and not rows:
        rows.append(Row("connection", "unknown", remote.last_line(done.stderr)))
    return rows


def machine_logins(conn: places.Connection) -> list[Row]:
    """The login to another machine, then the ones it needs itself."""
    said = remote.ask(conn.over_ssh(), ["+logins"])
    if said.problem:
        why = said.problem.replace(f": aidc login {conn.name}", "")
        return [Row("ssh", "missing" if said.fixable else "unknown", why)]
    rows = [Row("ssh", "ok", ""), *rows_of(said.out)]
    if said.code != 0:
        rows.append(Row("connection", "unknown", remote.last_line(said.err)))
    return rows


def rows_of(text: str) -> list[Row]:
    """The rows of `+logins`, which another machine's aidc may be newer at: fields this one does not know
    come last and are left out, and a line that is no row is said."""
    rows = []
    for line in filter(None, text.splitlines()):
        cells = line.split("\t")
        if len(cells) >= 3:
            rows.append(Row(*cells[: len(dataclasses.fields(Row))]))
        else:
            rows.append(Row("a login", "unknown", "this aidc does not understand it: aidc update"))
    return rows


def aidc(conn: places.Connection, *args: str, user: bool = True) -> int:
    """An aidc command on a connection, in this terminal."""
    sys.stdout.flush()
    who = ["--user", USER] if user and USER else []
    return subprocess.run(["bash", AIDC, *args, "--on", conn.name, *who], check=False).returncode


def renew_here(conn: places.Connection, row: Row) -> bool:
    """A new login made on this machine: with the admin's, or with the one it replaces."""
    return aidc(conn, "user", "creds", row.user, "--out", row.file, user=False) == 0


def other_machines() -> list[tuple[str, str]]:
    """The user's other machines, name and address: the connections that are one, then those `aidc
    sync` is paired with."""
    config = places.main_config()
    found = [
        (c.name, c.shared["ssh"])
        for c in places.everything(config)
        if c.type in ("remote", "tmux") and c.reached == "ssh"
    ]
    known = {address.rpartition("@")[2].lower() for _, address in found}
    sync = config.get("sync")
    peers = sync.get("peers") if isinstance(sync, dict) else None
    me = socket.gethostname().split(".")[0].lower()
    for peer in peers if isinstance(peers, list) else []:
        address = peer.get("address") if isinstance(peer, dict) else None
        if not runthere.valid_address(address) or address.lower() in known:
            continue
        name = peer.get("name")
        name = name if isinstance(name, str) and ACCOUNT.fullmatch(name) else address
        if me not in (name.lower(), address.split(".")[0].lower()):
            found.append((name, address))
    return found


def ask_machine(address: str, conn: places.Connection, user: str) -> bytes:
    """What another machine answers when asked for a login: the command it runs is one of ours, with
    checked names in it. It never asks for a password: one that wants one is passed over.

    :raises places.ConnectionProblem: saying why there is none
    """
    machine = remote.Machine(address, address)
    said = remote.ask_plain(machine, ["login", conn.name, "--give", "--user", user], limit=60)
    if said.problem or said.code != 0:
        words = f"ssh: {said.words}" if said.words else ""
        raise places.ConnectionProblem(words or remote.last_line(said.err))
    return said.out.encode()


def take(answer: bytes, row: Row) -> kubeconfig.Login:
    """The login in another machine's answer, for this machine's file.

    :raises kubeconfig.KubeconfigError: when it is not one, or not this user's
    """
    new = kubeconfig.login(yamlfile.parse_mapping(answer, "what it gave"))
    kubeconfig.check_received(new)
    whose = kubeconfig.token_claims(new.token).get("sub")
    area = f"system:serviceaccount:{row.namespace}:aidc-user"
    if not isinstance(whose, str) or not (whose == area or whose.startswith(f"{area}-")):
        raise kubeconfig.KubeconfigError(
            f"it gave a login of someone else ({whose}), not {row.user}'s"
        )
    if row.whose and whose != row.whose:
        raise kubeconfig.KubeconfigError("its login there is another person's than the one here")
    return dataclasses.replace(new, context=row.context or row.namespace, namespace=row.namespace)


def log_in_cluster(conn: places.Connection, row: Row) -> bool:
    """A login to a cluster: made here, else by another machine, else the words for its admin."""
    if (row.admin or row.state == "ends") and renew_here(conn, row):
        now = logins(conn, "cluster")
        if now and now[0].state in FINE:
            return True
    if row.state != "missing" and not row.whose:
        places.say(f"aidc did not make the login in {row.file}, and cannot make it again.")
        places.say("Get a new one from whoever gave you that one, and save it there")
        return False
    tried = []
    askable = shutil.which("ssh") and places.LABEL.fullmatch(row.user)
    for name, address in other_machines() if askable else []:
        places.say(f"asking {name} for a login to {conn.name}")
        try:
            new = take(ask_machine(address, conn, row.user), row)
            kubeconfig.put(Path(row.file), new)
        except (
            places.ConnectionProblem,
            kubeconfig.KubeconfigError,
            yamlfile.YamlFileError,
        ) as exc:
            tried.append(f"{name}: {exc}")
            continue
        now = logins(conn, "cluster")
        if now and now[0].state in FINE:
            places.say(f"logged in to {conn.name}, with a new login made on {name}: {row.file}")
            return True
        tried.append(f"{name}: its login is in {row.file}, and does not work here")
    for line in tried:
        places.say(f"  {line}")
    places.say(
        f"{'none of your other machines gave a login' if tried else 'no login can be made from here'}. To get one:"
    )
    command = row.renew or f"aidc user creds {row.user}"
    places.say(f"  1. ask the admin of the cluster to run: {command}")
    places.say(f"  2. save the file they give you as {row.file}")
    return False


def log_in_machine(conn: places.Connection) -> bool:
    """ssh to another machine without a password from now on."""
    print(f"\n{conn.name}, over ssh")
    sys.stdout.flush()
    done = remote.let_in(conn.over_ssh())
    now = logins(conn)[0]
    if now.state == "ok":
        places.say(f"this machine gets in to {conn.name} now")
        return True
    places.say(f"{conn.name}: {now.detail}")
    if done and now.state == "missing":
        places.say("if this machine's ssh key has a passphrase, run ssh-add first, then this again")
    return False


def log_in_messages(conn: places.Connection | None) -> bool:
    """This machine signed in to its messaging service (None), or another one with a code this one makes."""
    if conn is None:
        if not sys.stdin.isatty():
            places.say("messages need a code from you, in a terminal: aidc login messages")
            return False
        print("\nmessages")
        messages.sign_in()
        return True
    try:
        chosen = messages.needed()
        messages.signed_in(chosen)
        code = messages.connector(messages.STATE, "code", "--only")
    except messages.Problem as exc:
        places.say(f"messages ({conn.name}): this machine can make no code for it: {exc}")
        return False
    command = conn.over_ssh().argv(["login", "messages"])
    done = subprocess.run(command, input=code, text=True, capture_output=True, check=False)
    if done.returncode != 0:
        places.say(f"messages ({conn.name}): {messages.last(done.stderr)}")
        return False
    places.say(f"{conn.name} is signed in to messages, with a code this machine made")
    return True


def log_in(conn: places.Connection, row: Row) -> bool:
    """One missing login, done. False when it is not."""
    if row.what == MESSAGES:
        return log_in_messages(conn)
    if row.what == "cluster":
        return log_in_cluster(conn, row)
    if row.what == "ssh" and sys.stdin.isatty():
        return log_in_machine(conn)
    if not sys.stdin.isatty():
        if row.state == "ends":
            return True
        places.say(f"{row.title} ({conn.name}) needs you, in a terminal: aidc login {conn.name}")
        return False
    print(f"\n{row.title} ({conn.name})")
    if row.what == "github":
        return aidc(conn, "git", "login") == 0
    account = row.what[len("claude:") :]
    return bool(ACCOUNT.fullmatch(account)) and aidc(conn, "claude", "account", "add", account) == 0


def give(conn: places.Connection) -> None:
    """Prints a new login to a cluster, for another of the user's machines."""
    if sys.stdout.isatty():
        raise places.ConnectionProblem(
            "--give is for another of your machines to run: a login is never shown"
        )
    rows = logins(conn, "cluster")
    row = rows[0] if rows else None
    if row is not None and row.state not in FINE and row.admin:
        subprocess.run(
            ["bash", AIDC, "user", "creds", row.user, "--on", conn.name, "--out", row.file],
            stdout=sys.stderr,
            check=False,
        )
        row = (logins(conn, "cluster") or [None])[0]
    if row is None or row.what != "cluster" or row.state not in FINE:
        raise places.ConnectionProblem(f"it has no login to {conn.name} that works either")
    done = subprocess.run(
        ["bash", AIDC, "user", "creds", row.user, "--on", conn.name, "--token"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if done.returncode != 0:
        why = (done.stderr.strip().splitlines() or ["no reason given"])[-1]
        raise places.ConnectionProblem(f"it could not make a login ({why})")
    have = kubeconfig.login(yamlfile.read_mapping(Path(row.file)), row.context)
    cluster: dict[str, Any] = {"server": have.server}
    if have.ca_data:
        cluster["certificate-authority-data"] = have.ca_data
    if have.tls_server_name:
        cluster["tls-server-name"] = have.tls_server_name
    name = row.namespace
    context = {"cluster": name, "user": name, "namespace": name}
    json.dump(
        {
            "apiVersion": "v1",
            "kind": "Config",
            "current-context": name,
            "clusters": [{"name": name, "cluster": cluster}],
            "contexts": [{"name": name, "context": context}],
            "users": [{"name": name, "user": {"token": done.stdout.strip()}}],
        },
        sys.stdout,
    )


def messages_row() -> Row | None:
    """This machine's login to messages. None when no service is set."""
    said = messages.login_row()
    return None if said is None else Row(MESSAGES, *said)


def about_messages(check: bool) -> int:
    """`aidc login messages`: signs in again too, since somebody who asks for it has a code."""
    row = messages_row()
    if check:
        print(f"{HERE:<20} {'messages':<24} {row.words if row else 'no service is set: aidc messages'}")
        return 1 if row and row.state not in FINE else 0
    messages.sign_in()
    return 0


def main(argv: list[str]) -> int:
    check = giving = False
    only = ""
    names = []
    for arg in argv:
        if arg in ("-h", "--help", "help"):
            print(USAGE, end="")
            return 0
        if arg == "--check":
            check = True
        elif arg == "--cluster":
            only = "cluster"
        elif arg == "--give":
            giving = True
        elif arg.startswith("-"):
            places.fail(f"unknown switch: {arg} (aidc login --help)", 2)
        else:
            names.append(arg)
    if "messages" in names and not (giving or only or USER):
        return about_messages(check)
    if len(names) > 1 or (giving and not names):
        places.fail("one connection: aidc login <name>, or none for all of them", 2)
    config = places.main_config()
    chosen = (
        [places.find(names[0], config)] if names else places.each_place(places.everything(config))
    )
    if USER or only:
        chosen = [c for c in chosen if c.type == "cluster"]
        if not chosen:
            places.fail("that is about a cluster, and this is none", 2)
    if giving:
        give(chosen[0])
        return 0
    # Asked about everything, or by another machine about this one (+logins said it then)
    own = None if names or USER or only or os.environ.get("AIDC_HERE") else messages_row()
    with ThreadPoolExecutor(max_workers=8) as pool:
        found = list(zip(chosen, pool.map(lambda c: logins(c, only), chosen)))
    if own is not None:
        print(f"{HERE:<20} {own.title:<24} {own.words}")
    for conn, rows in found:
        for row in rows:
            print(f"{conn.name:<20} {row.title:<24} {row.words}")
        if not rows:
            print(f"{conn.name:<20} {'-':<24} needs no login")
    bad = [(c, r) for c, rows in found for r in rows if r.state not in FINE]
    amiss = own is not None and own.state not in FINE
    if check:
        return 1 if bad or amiss else 0
    left = amiss and not (own is not None and own.state != "unknown" and log_in_messages(None))
    for conn, rows in found:
        for row in rows:
            if row.state == "unknown":
                left = True
            elif row.state != "ok":
                done = log_in(conn, row)
                left = left or not (done or row.state == "ends")
                # What else it needs could not be asked before.
                if done and row.what in ("cluster", "ssh") and row.state != "ends" and not only:
                    for more in logins(conn):
                        if more.what != row.what and more.state in ("missing", "ended"):
                            left = not log_in(conn, more) or left
    return 1 if left else 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
    except (
        places.ConnectionProblem,
        yamlfile.YamlFileError,
        kubeconfig.KubeconfigError,
        messages.Problem,
    ) as problem:
        places.fail(str(problem))
