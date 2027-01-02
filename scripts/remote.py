"""Another machine's own aidc, run over ssh: what a connection of type `remote` is, and a `tmux` one
that is not this machine's.

The command typed here runs there, by the aidc installed there, which is told with its first argument
which of its own two places is meant and what this side calls it: `aidc --here local=mac list`. So it is
asked about that place alone, never about its connections, and names it as the person does.
Standard library only; Python 3.9.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import NoReturn

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))

import runthere  # noqa: E402

HOME = Path(os.environ["HOME"])
SHARE = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local" / "state") / "aidc" / "ssh"

#: What a person types answers to, so these get a terminal there. Everything else gets none.
TALKS = {
    *(("attach",), ("login",), ("git", "attach"), ("git", "login"), ("claude", "account")),
    *(("config", "edit"), ("config", "global")),
}
#: About clusters, or about this machine's own list: nothing another machine's Docker or tmux has.
NOT_THERE = {
    "user": "aidc user manages users of a cluster",
    "k8s": "aidc k8s sets up and checks a cluster",
    "sync": "aidc sync is between your machines and a cluster",
    "connection": "aidc connection is about the connections this machine knows",
}

# Finds aidc there and hands over to it. $1 is this side's name for the machine, $2 its address.
# One from before this cannot be told which place is meant, so it is asked first whether it can.
_HAND_OVER = """\
n=$1 h=$2; shift 2
a=$(command -v aidc) || { echo "[aidc] error: aidc is not installed on $n ($h), or not on the PATH of a login shell there. Install it on that machine (docs/guide/install.md), then this again" >&2; exit 127; }
"$a" --here >/dev/null 2>&1 || { echo "[aidc] error: the aidc on $n ($h) is too old to be used from here. On that machine, run: aidc update" >&2; exit 126; }
exec "$a" "$@"
"""


@dataclass(frozen=True)
class Machine:
    """Another machine as a connection names it. `kind` is which of its places: local or tmux."""

    name: str
    address: str
    kind: str = "local"

    def argv(self, args: list[str], *, tty: bool = False, log: Path | None = None) -> list[str]:
        """What to run here so that `aidc <args>` runs there, about the place this connection is."""
        return self.plain(["--here", f"{self.kind}={self.name}", *args], tty=tty, log=log)

    def plain(self, args: list[str], *, tty: bool = False, log: Path | None = None) -> list[str]:
        """The same, as if it were typed there."""
        SHARE.mkdir(mode=0o700, parents=True, exist_ok=True)
        ssh = runthere.Ssh(self.address, ask=tty, log=log, share=SHARE)
        command = ["sh", "-c", _HAND_OVER, "aidc", self.name, self.address, *args]
        return ssh.argv(command, tty=tty)

    def problem(self, said: str) -> str:
        """Why ssh did not run it, as a person is told, with what to do about it."""
        kind, words = runthere.ssh_problem(said)
        if kind == runthere.REFUSED:
            return f"{self.name} does not let this machine in over ssh ({self.address}): aidc login {self.name}"
        if kind == runthere.UNKNOWN:
            return f"this machine has never connected to {self.name} ({self.address}), so it cannot tell it is the right one: aidc login {self.name}"
        if kind == runthere.CHANGED:
            host = self.address.rpartition("@")[2]
            return (
                f"{self.name} ({self.address}) has another ssh key than before. If you know why (it was installed again), run "
                f"ssh-keygen -R {host}, then aidc login {self.name}. If not, something else may be answering for it"
            )
        return f"cannot reach {self.name} over ssh ({self.address}): {words}"


@dataclass(frozen=True)
class Said:
    """What a command there answered; `problem` is why ssh did not run it, "" when it did, `words` is
    what ssh said, and `fixable` whether `aidc login` can settle it."""

    code: int
    out: str
    err: str
    problem: str = ""
    fixable: bool = False
    words: str = ""


def ask(machine: Machine, args: list[str], limit: float = 20, where: bool = True) -> Said:
    """One question asked there, with nobody to answer a prompt. Without `where`, which machine it is."""
    here = [f"{machine.kind}={machine.name}"] if where else []
    return ask_plain(machine, ["--here", *here, *args], limit)


def ask_plain(machine: Machine, args: list[str], limit: float) -> Said:
    """`aidc <args>` there as if typed there."""
    with tempfile.NamedTemporaryFile(prefix="aidc-ssh.") as log:
        command = machine.plain(args, log=Path(log.name))
        answer = runthere.ask_all({"it": command}, limit)["it"]
        said = Path(log.name).read_text(encoding="utf-8", errors="replace")
    if answer.code is None:
        return Said(-1, answer.out, answer.err, f"{machine.name}: {last_line(answer.err)}")
    if answer.code == runthere.SSH_FAILED:
        said = said or answer.err
        kind, words = runthere.ssh_problem(said)
        settled = (runthere.REFUSED, runthere.UNKNOWN)
        return Said(answer.code, "", answer.err, machine.problem(said), kind in settled, words)
    return Said(answer.code, answer.out, answer.err)


def can_be_let_in(said: Said) -> bool:
    """Whether what stopped ssh is something a person at this terminal can settle now."""
    return said.fixable and sys.stdin.isatty() and sys.stderr.isatty()


def let_in(machine: Machine) -> bool:
    """Puts this machine's public key on the other one, which asks for the password there once. ssh's own
    program does it, and ssh itself asks whether a machine never seen before is the right one."""
    if shutil.which("ssh-copy-id") is None:
        say(
            f"ssh-copy-id is not installed here: put your public key in ~/.ssh/authorized_keys on {machine.name}"
        )
        return False
    keys = list((HOME / ".ssh").glob("id*.pub"))
    agent = subprocess.run(["ssh-add", "-L"], capture_output=True, check=False).returncode == 0
    if not keys and not agent:
        say(
            "this machine has no ssh key yet. It makes one now; a passphrase is asked for (Enter for none)"
        )
        made = ["ssh-keygen", "-t", "ed25519", "-f", str(HOME / ".ssh" / "id_ed25519")]
        if subprocess.run(made, check=False).returncode != 0:
            return False
    say(
        f"{machine.name} has to know this machine's ssh key. Your password on {machine.address} is asked for, this once"
    )
    return subprocess.run(["ssh-copy-id", machine.address], check=False).returncode == 0


def last_line(text: str) -> str:
    lines = [line for line in text.splitlines() if line.strip()] or ["no answer"]
    printable = "".join(c for c in lines[-1] if c.isprintable()).strip()
    return printable.replace("[aidc] error: ", "")[:400]


def _folder(path: str) -> str:
    """A folder of this machine as the other one is told it: in the home folder, the same place in the
    home folder there, whatever that is called; anywhere else, the same path. A command there starts
    in the home folder, so the first is said without it."""
    full = os.path.realpath(os.path.expanduser(path))
    home = os.path.realpath(HOME)
    return os.path.relpath(full, home) if full == home or full.startswith(home + "/") else full


def _with_folders(args: list[str]) -> tuple[list[str], str]:
    """`aidc create`'s arguments for another machine, and the folder it is made in."""
    out, repo, i = [], "", 0
    while i < len(args):
        name, eq, value = args[i].partition("=")
        if name in ("--repo", "--workspace"):
            if not eq:
                value = args[i + 1] if i + 1 < len(args) else ""
                i += 1
            value = _folder(value) if value else ""
            out += [name, value]
            repo = value if name == "--repo" else repo
        else:
            out.append(args[i])
        i += 1
    if not repo:
        repo = _folder(".")
        out += ["--repo", repo]
    return out, repo


def run(machine: Machine, args: list[str]) -> int:
    """A command there, in this terminal: its output, its exit code. 255 when ssh could not run it."""
    # What aidc's server did there is that machine's to say; the rest of `connection` is this one's.
    if args[0] in NOT_THERE and args[:2] != ["connection", "log"]:
        fail(f"{NOT_THERE[args[0]]}, not about {machine.name}: drop --on {machine.name}", 2)
    asks_help = any(a in ("-h", "--help") for a in args)
    if args[0] == "create" and not asks_help:
        rest, repo = _with_folders(args[1:])
        args = ["create", *rest]
        shown = repo if repo.startswith("/") else ("~" if repo == "." else f"~/{repo}")
        say(f"on {machine.name}, in {shown} there")
    talks = tuple(args[:1]) in TALKS or tuple(args[:2]) in TALKS
    tty = talks and not asks_help and sys.stdin.isatty() and sys.stdout.isatty()
    with tempfile.NamedTemporaryFile(prefix="aidc-ssh.") as log:
        process = subprocess.Popen(machine.argv(args, tty=tty, log=Path(log.name)))
        while True:
            try:
                code = process.wait()
                break
            except KeyboardInterrupt:  # ssh got it too, and ends
                continue
        said = Path(log.name).read_text(encoding="utf-8", errors="replace")
    if code == runthere.SSH_FAILED:
        say(f"error: {machine.problem(said)}")
    return code if code >= 0 else 128 - code


def say(text: str) -> None:
    print(f"[aidc] {text}", file=sys.stderr)
    sys.stderr.flush()


def fail(text: str, code: int = 1) -> NoReturn:
    say(f"error: {text}")
    sys.exit(code)
