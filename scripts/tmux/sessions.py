"""Sessions in tmux with no container (docs/guide/connections.md, "With no container").

A session is a tmux server of its own, on a socket of its own, so it never meets the tmux the user runs
themselves. What the socket says is all there is: no file has to agree with it. Claude is the user's own,
with their own settings and logins, and asks before it acts.

    sessions.py <command> [args]    the aidc command, or one of aidc's questions (+sessions, +probe, ...)

Everything aidc does by having a container is refused here with a sentence, never skipped in silence.
Standard library only; Python 3.9.
"""

from __future__ import annotations

import fcntl
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import NoReturn

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "mcp" / "src"), str(ROOT / "scripts" / "lib"), str(ROOT / "scripts")]

import follow  # noqa: E402
import messages  # noqa: E402
from claude_terminal import driver  # noqa: E402

HOME = Path(os.environ["HOME"])
SOCKETS = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local" / "state") / "aidc" / "tmux"
NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,30}")
PLACE = os.environ.get("AIDC_CONNECTION", "tmux")
SWITCH = os.environ.get("AIDC_ACT_AS_SWITCH", "")
#: The longest path a socket can have (macOS; Linux allows 4 more).
SOCKET_MAX = 103

#: Of this process's environment, what a session must not get: aidc's own words about this run, the
#: tmux this was typed in, whose agent the one who typed it is, and a Claude Code this was typed by, which
#: another refuses to start inside.
NOT_PASSED = re.compile(
    r"AIDC_.*|TMUX.*|THREETEARS_AGENT_MESSAGING_.*|CLAUDECODE|CLAUDE_CODE_(ENTRYPOINT|SESSION_ID|SSE_PORT|CHILD_SESSION)"
)

#: What a container gives a session, as `create` and `status` say that this one has none of it.
WITHOUT = """\
  files      Claude can read and change whatever you can, not only the repo
  network    no filter: no malware list, no country list, and it is never marked tainted
  git        no approvals: it can commit and push with your own logins
  record     none is kept: no web requests, no commands; Claude's own history is in ~/.claude
  storage    aidc does not encrypt or check anything"""

#: Commands about what only a container has. `aidc <command>`, and why there is none.
ONLY_IN_A_CONTAINER = {
    "proxy": "ports are opened into a container; a program here listens on this machine itself",
    "network": "networks are joined by a container; here Claude is on this machine's own",
    "egress": "the network filter is a container's. Nothing filters what Claude reaches here",
    "refresh": "the malware lists are the network filter's, and there is none here",
    "upgrade": "nothing of aidc's runs in the session. Claude Code updates itself",
    "restart": "aidc kill it and create it again; /resume in Claude takes up the conversation",
    "audit": "no record is kept of a session without one",
    "git": "the git container approves what containers push. Claude pushes with your own logins here",
    "repo": "the git container's repos are for containers. Here you work in your own folder",
    "storage": "aidc encrypts and checks disks for containers",
    "mcp": "the server runs on Docker or a cluster. To let it use these sessions: aidc mcp connect <this connection>",
    "claude": "accounts are given to containers. Claude uses your own login here",
    "claude-token": "tokens are given to containers. Claude uses your own login here",
    "config": "these settings are about containers. Claude uses your own settings here",
    "images": "images are what containers are made from",
    "rebuild": "images are what containers are made from",
    "clean-env": "it is about what a container is given",
}


def say(text: str) -> None:
    print(f"[aidc] {text}", file=sys.stderr)


def fail(text: str, code: int = 1) -> NoReturn:
    say(f"error: {text}")
    sys.exit(code)


def socket_of(name: str) -> Path:
    if not NAME.fullmatch(name):
        fail(
            f"'{name}' cannot be a session's name: lowercase letters, digits and dashes, at most 31"
        )
    path = SOCKETS / f"{name}.sock"
    if len(os.fsencode(path)) > SOCKET_MAX:
        fail(f"{path} is too long for a socket: choose a shorter name")
    return path


def program() -> str:
    found = shutil.which("tmux")
    if found is None:
        fail(f"tmux is not installed on {PLACE}, or not on your PATH there")
    return found


def tmux(name: str, *args: str, text: str = "") -> tuple[int, str]:
    """A tmux command in a session's own server, with none of the user's tmux settings."""
    done = subprocess.run(
        [program(), "-u", "-f", "/dev/null", "-S", str(socket_of(name)), *args],
        input=text,
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        env={k: v for k, v in os.environ.items() if not NOT_PASSED.fullmatch(k)},
        check=False,
    )
    return done.returncode, done.stdout


def alive(name: str) -> bool:
    return socket_of(name).exists() and tmux(name, "has-session", "-t", "main")[0] == 0


def notes(name: str) -> Path:
    """What the session's Claude reports of itself (hook.py), for aidc's server to read."""
    return socket_of(name).with_suffix(".notes")


def agent_home(name: str) -> Path:
    """Where the session's agent has its key, when it is one (docs/guide/messages.md)."""
    return messages.STATE / "sessions" / name


def with_messages(name: str) -> list[str]:
    """The folder of its agent's key and that of the hooks and tools, for a new session's Claude; empty when no
    messaging service is set, or the program for it cannot be had."""
    shutil.rmtree(agent_home(name), ignore_errors=True)  # of an earlier session of this name
    try:
        if messages.setting() is None:
            return []
        return [str(agent_home(name)), messages.with_plugin(agent_home(name))]
    except messages.Problem as exc:
        say(f"messages: none in {name}: {exc}")
        return []


def in_session(args: list[str]) -> None:
    """The messaging client as the session has it (docker/messaging.sh says what is asked and answered)."""
    name, rest = args[0], args[1:]
    if not NAME.fullmatch(name) or not alive(name):
        sys.exit(messages.GONE)
    if rest[:1] in (["--no-way"], ["--hooks"]):
        return  # it is on this machine's own network, and its Claude has the hooks or there is no joining it
    if not (agent_home(name) / "plugin").exists():
        fail(f"{name} was made when no messaging service was set: aidc kill {name} and create it again", messages.TOO_OLD)
    if rest[:1] != ["--way"]:
        done = subprocess.run([messages.program(), *rest], env=messages.environment(agent_home(name)), check=False)
        sys.exit(done.returncode)


def reports(name: str) -> str:
    """The hook command of a new session's Claude. It outlives this aidc: an update removes the folder this
    runs from, and maybe this Python. So the program is the session's own copy. And it always ends with 0:
    for a hook, 2 is a decision (a prompt refused, an answer held back), and it is what Python ends with
    when its program is gone."""
    own = notes(name) / "hook.py"
    shutil.copyfile(Path(__file__).with_name("hook.py"), own)
    run = '[ -x "$1" ] || set -- python3 "$2" "$3"; "$1" -I "$2" "$3" >/dev/null 2>&1; exit 0'
    words = ("/bin/sh", "-c", run, "aidc-hook", sys.executable, str(own), str(notes(name)))
    return " ".join(shlex.quote(w) for w in words)


def names() -> list[str]:
    found = (p.stem for p in SOCKETS.glob("*.sock"))
    return [n for n in sorted(found) if NAME.fullmatch(n) and alive(n)]


def must_be(args: list[str], command: str) -> str:
    """The one session a command names."""
    if len(args) != 1 or args[0].startswith("-"):
        extra = next((a for a in args if a.startswith("-")), "")
        fail(
            f"aidc {command} takes one session{f', and no {extra}, on {PLACE}' if extra else ''}", 2
        )
    if not alive(args[0]):
        fail(f"no such session on {PLACE}: {args[0]}")
    return args[0]


def window(name: str) -> driver.Window:
    # Nothing contains Claude here, so a prompt must not be a command it runs without asking.
    return driver.Window(
        lambda args, text: tmux(name, *args, text=text), commands=False, has_login=has_login
    )


def has_login() -> bool:
    return driver.keeps_login(lambda args: subprocess.run(args, check=False).returncode)


#: Claude Code keeps its login in the keychain there, and macOS opens that to no program started over ssh.
KEYCHAIN = (
    " (macOS keeps the login you have there from a program started over ssh)"
    if sys.platform == "darwin" and os.environ.get("SSH_CONNECTION")
    else ""
)


def claude() -> str:
    """The user's own Claude Code: on the PATH, or where its installers put it."""
    for where in ("claude", str(HOME / ".local/bin/claude"), str(HOME / ".claude/local/claude")):
        found = shutil.which(where)
        if found:
            return found
    fail(f"Claude Code is not installed on {PLACE}, or not on your PATH there")


def create(args: list[str]) -> None:
    name = repo = ""
    while args:
        arg = args.pop(0)
        key, eq, value = arg.partition("=")
        if key == "--repo":
            repo = value if eq else (args.pop(0) if args else "")
            if not repo:
                fail("--repo needs a folder", 2)
        elif arg.startswith("-"):
            fail(
                f"{key} is about a container, and {PLACE} has none: aidc create <name> --on {PLACE} [--repo PATH]. Nothing was made",
                2,
            )
        elif name:
            fail(f"aidc create takes one name (got: {name} {arg})", 2)
        else:
            name = arg
    if not name:
        fail(f"say its name: aidc create <name> --on {PLACE} [--repo PATH]", 2)
    socket = socket_of(name)
    folder = os.path.realpath(os.path.expanduser(repo or "."))
    if not os.path.isdir(folder):
        fail(f"there is no folder {folder} on {PLACE}: nothing was made")
    if alive(name):
        fail(f"{name} is a session on {PLACE} already: aidc attach {name}")
    runs = claude()
    encrypted = subprocess.run(
        ["bash", str(Path(__file__).with_name("encryption.sh")), folder], check=False
    )
    if encrypted.returncode != 0:
        fail("nothing was made")
    SOCKETS.mkdir(mode=0o700, parents=True, exist_ok=True)
    SOCKETS.chmod(0o700)  # who can open the socket can type as the user
    socket.unlink(missing_ok=True)  # of one that ended without us: a restart of the machine
    shutil.rmtree(notes(name), ignore_errors=True)
    notes(name).mkdir(mode=0o700)
    hooks = {
        event: [{"hooks": [{"type": "command", "command": reports(name)}]}]
        for event in ("SessionStart", "Stop", "Notification", "UserPromptSubmit")
    }
    # Claude gets a process group of its own (-m), so tmux can tell it from the shell it leaves behind.
    # Its permission questions are on whatever the user's settings say.
    shell = os.environ.get("SHELL") or "/bin/sh"
    # Job control, so that tmux names Claude and not this bash while it runs. macOS's own bash takes it only
    # as a command: `bash -mc` does nothing there.
    start = (
        'set -m; c=$1 s=$2 h=$3; shift 3; [ $# = 0 ] || { export THREETEARS_AGENT_MESSAGING_HOME="$1"; set -- --plugin-dir "$2"; }; '
        '"$c" --permission-mode default --settings "$h" "$@"; set +m; exec "$s" -l'
    )
    talks = with_messages(name)
    code, _ = tmux(
        name,
        *("new-session", "-d", "-s", "main", "-n", "claude", "-c", folder, "-x", "200", "-y", "50"),
        *("bash", "-c", start, "aidc-claude", runs, shell, json.dumps({"hooks": hooks}), *talks),
        *(";", "set-option", "-g", "history-limit", "50000"),
        *(";", "set-option", "-g", "default-terminal", "screen-256color"),
        *(";", "set-option", "-g", "status-right", f"{PLACE}: no container "),
        *(";", "set-option", "-g", "@repo", folder),
        *(";", "new-window", "-d", "-t", "main:", "-n", "shell", "-c", folder),
    )
    if code != 0 or not alive(name):
        fail(f"tmux on {PLACE} did not start the session")
    if talks:
        messages.created(name)
    say(f"{name} has no container. Claude runs as you on {PLACE}, and asks before it acts:")
    print(WITHOUT, file=sys.stderr)
    print(f"{name} is running in {folder}. Open it: aidc attach {name}")
    state = window(name).started()
    if state == driver.TRUST:
        print(
            "Claude first asks whether you trust this folder: answer it there. Until then it takes no prompt."
        )
    elif state == driver.LOGGED_OUT:
        print(f"Claude is {STATES[state].format(name + SWITCH)}")


def rows() -> None:
    for name in names():
        _, out = tmux(name, "display-message", "-t", "main", "-p", "#{session_created}")
        made = out.strip()
        when = (
            datetime.fromtimestamp(int(made), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            if made.isdigit()
            else "-"
        )
        status = {driver.LOGGED_OUT: "not logged in", driver.LOGIN_ENDED: "login ended"}.get(window(name).state(), "running")
        print(f"{name}|{status}|-|{when}|-|no container")


STATES = {
    driver.FREE: "waiting for a prompt",
    driver.WORKING: "working",
    driver.TRUST: "asking whether you trust this folder: open it and answer, aidc attach {0}",
    driver.PERMISSION: "waiting for you to answer a permission question: aidc attach {0}",
    driver.ASKING: "asking you something: aidc attach {0}",
    driver.TYPED: "waiting, with text in its input box that nobody sent: aidc attach {0}",
    driver.LOGGED_OUT: f"not logged in, and answers nothing: open it and type /login, aidc attach {{0}}{KEYCHAIN}",
    driver.LOGIN_ENDED: "waiting, and its login has ended: open it and type /login, aidc attach {0}",
    driver.NOT_RUNNING: "not running: aidc attach {0}, and start it there with claude",
    driver.UNKNOWN: "showing something aidc does not know: aidc attach {0}",
}


def status(args: list[str]) -> None:
    name = must_be(args, "status")
    _, folder = tmux(name, "show-options", "-gv", "@repo")
    _, clients = tmux(name, "list-clients", "-t", "main", "-F", "#{client_readonly}")
    print(f"Session:    {name}, on {PLACE}, in tmux with no container")
    print(f"Folder:     {folder.strip()}")
    print(f"Claude:     {STATES[window(name).state()].format(name + SWITCH)}")
    print(f"Terminals:  {len(clients.split())} attached")
    print(f"\nIt has no container, so none of what aidc does by one:\n{WITHOUT}")


def logs(args: list[str]) -> None:
    for arg in args:
        if arg.startswith("--component"):
            fail(
                f"{PLACE} has no container, so a session has no other part than Claude's window", 2
            )
        if arg in ("-f", "--follow"):
            fail(f"to follow it: aidc attach {args[0]} --watch{SWITCH}", 2)
    name = must_be(args, "logs")
    _, out = tmux(name, "capture-pane", "-t", "main:claude", "-p", "-J", "-S", "-")
    print(out.rstrip("\n"))


def kill(args: list[str]) -> None:
    name = must_be(args, "kill")
    tmux(name, "kill-server")
    socket_of(name).unlink(missing_ok=True)
    shutil.rmtree(notes(name), ignore_errors=True)
    shutil.rmtree(agent_home(name), ignore_errors=True)
    print(f"{name} has ended. Your folder is as it was left, and aidc keeps no record of it.")


def type_in(name: str, prompt: str) -> str:
    """Gives Claude a prompt: driver.FREE when it took it, else why not."""
    # Two at once would each read an empty input box and then type into the same one.
    with open(SOCKETS / f"{name}.lock", "w", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return window(name).send(prompt)


def follow_it(args: list[str]) -> None:
    """Everything aidc's server wants to know of a session, in one answer: what Claude shows, and what it
    reported and wrote since the server last asked (on stdin: what it has)."""
    name = args[0] if args else ""
    if not NAME.fullmatch(name) or not alive(name):
        print('{"gone": true}')
        return
    have = json.load(sys.stdin)
    _, about = tmux(
        name,
        "display-message",
        "-t",
        "main:claude",
        "-p",
        "#{session_created}-#{pid} #{pane_current_command}",
    )
    instance, _, command = about.strip().partition(" ")
    _, screen = tmux(name, "capture-pane", "-t", "main:claude", "-p", "-e", "-J")
    _, repo = tmux(name, "show-options", "-gv", "@repo")
    try:
        own = (notes(name) / "transcripts").read_text(encoding="utf-8").splitlines()
    except OSError:
        own = []
    answer = follow.answer(notes(name) / "hook-events", [Path(p) for p in own], have)
    answer.update(
        instance=instance, command=command, screen=screen, repo=repo.strip(), tainted=None,
        login=has_login(), keychain=bool(KEYCHAIN),
    )
    print(json.dumps({**answer, "now": time.time()}))


def send(args: list[str]) -> None:
    if not args:
        fail("aidc send <name> <prompt>, or - for a prompt on stdin", 2)
    name, words = must_be(args[:1], "send"), args[1:]
    prompt = sys.stdin.read() if words == ["-"] else " ".join(words)
    if not prompt.strip():
        fail("there is no prompt: aidc send <name> <prompt>, or - for one on stdin", 2)
    before = window(name).state()
    state = type_in(name, prompt)
    if state == driver.FREE:
        print(f"sent to {name}")
        if before == driver.LOGIN_ENDED:
            say(f"Claude's login there had ended. If it says so again: open it and type /login, aidc attach {name}{SWITCH}")
        return
    if state == driver.COMMAND:
        fail(
            "a prompt that starts with ! is a command Claude runs without asking, and here nothing contains it: not sent",
            2,
        )
    why = {
        driver.WORKING: f"Claude is working in {name}: send it again when it is done (aidc status {name}{SWITCH})",
        driver.NOT_TAKEN: f"it was typed into {name}, and Claude did not take it: see aidc attach {name}{SWITCH}",
    }.get(state, f"Claude in {name} is {STATES[state].format(name + SWITCH)}")
    say(f"error: {'' if state == driver.NOT_TAKEN else 'not sent: '}{why}")
    sys.exit(3)


def probe() -> None:
    program()
    print("answers: tmux, no container")


def main(command: str, args: list[str]) -> None:
    if command in ONLY_IN_A_CONTAINER:
        fail(
            f"aidc {command} does not apply on {PLACE}, which has no container: {ONLY_IN_A_CONTAINER[command]}",
            2,
        )
    if any(a in ("-h", "--help") for a in args) and command != "send":
        print(
            f"On {PLACE}: aidc create|attach|status|logs|send|kill <name> (docs/guide/connections.md)"
        )
        return
    if command == "socket":
        print(socket_of(must_be(args, "attach")))
    elif command == "+session-where":
        sys.exit(0 if args and NAME.fullmatch(args[0]) and alive(args[0]) else 1)
    elif command == "+audit":
        print("note|no record is kept of its sessions: they have no container")
    elif command == "+disks":
        print(
            "your folders and Claude's files||note are your own there, and not checked: its sessions have no container"
        )
    elif command == "+follow":
        follow_it(args)
    elif command == "+send":
        print(type_in(must_be(args, "send"), sys.stdin.read()))
    elif command == "+messaging":
        in_session(args)
    elif command == "+logins":
        # Claude is the user's own, with its own login. Another machine that asks is told of this one's to messages
        if os.environ.get("AIDC_HERE"):
            messages.main(["+login-row"])
    elif command == "+versions":
        pass  # nothing of aidc's runs in a session
    elif command in COMMANDS:
        COMMANDS[command](args)
    else:
        fail(f"aidc {command.lstrip('+')} is not available on {PLACE}, which has no container", 2)


COMMANDS = {
    "create": create,
    "status": status,
    "logs": logs,
    "kill": kill,
    "send": send,
    "+sessions": lambda _: rows(),
    "+probe": lambda _: probe(),
}

if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2:])
