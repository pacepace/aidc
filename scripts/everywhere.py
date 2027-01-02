#!/usr/bin/env python3
"""One question asked of several connections at once (scripts/lib/connections.sh calls it).

    ask [--quiet] <seconds> <connection,connection...> <+question> [args]
        each line of an answer as "<connection>\\t<line>", in the order of the connections. One that
        gave none within its time, or failed, is "<connection>\\t!\\t<why>", and the exit code is 1.
    find <session> <default> <connection,connection...> <cluster,cluster...>
        the one connection the session is on

What a place says on stderr is passed on, unless --quiet. When a cluster's login is missing or ended
and somebody is at the terminal, they are asked whether to log in, and that one is asked again.
Standard library only; Python 3.9.
"""

from __future__ import annotations

import os
import re
import signal
import subprocess
import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS / "lib"))
os.environ.setdefault("AIDC_SCRIPTS", str(SCRIPTS))

import runthere  # noqa: E402

#: What a question exits with when this machine's login to the place is missing or ended.
NO_LOGIN = 4
#: Looking for a session: how long each place has, and how long the rest have once one has said yes.
FIND_LIMIT, FIND_HURRY = 12.0, 3.0


def on(name: str, *command: str) -> list[str]:
    return ["bash", str(SCRIPTS / "on.sh"), name, *command]


def gather(
    names: list[str], question: list[str], limit: float, hurry: float | None = None
) -> dict[str, runthere.Answer]:
    """What each answered, each in its own time."""
    answers = runthere.ask_all({n: on(n, *question) for n in names}, limit, hurry)
    for name in names:
        if answers[name].code == NO_LOGIN and offer_login(name, answers[name].err):
            answers[name] = runthere.ask_all({name: on(name, *question)}, limit)[name]
    return answers


def offer_login(name: str, said: str) -> bool:
    """Asks whoever is at the terminal whether to log in now, and does. False with nobody there."""
    if not (sys.stdin.isatty() and sys.stderr.isatty()):
        return False
    tell(said)
    script = '. "$1/lib/connections.sh" && aidc_login_offer "$2"'
    return (
        subprocess.run(["bash", "-c", script, "_", str(SCRIPTS), name], check=False).returncode == 0
    )


def tell(text: str) -> None:
    sys.stderr.write(text if not text or text.endswith("\n") else text + "\n")
    sys.stderr.flush()


def why(answer: runthere.Answer) -> str:
    """The reason a place gave for not answering: what aidc says there from its first error on, else the
    last thing said."""
    lines = [line for line in answer.err.splitlines() if line.strip()] or ["it did not say why"]
    first = next((i for i, line in enumerate(lines) if line.startswith("[aidc] error: ")), None)
    if answer.late or first is None:
        said = lines[-1:]
    else:
        said = [line for line in lines[first:] if line.startswith("[aidc] ")]
    words = ". ".join(re.sub(r"^\[aidc\] (error: )?", "", line) for line in said)
    return "".join(c for c in words if c.isprintable())


def ask(args: list[str]) -> int:
    quiet = args[0] == "--quiet"
    args = args[1:] if quiet else args
    limit, names, question = float(args[0]), args[1].split(","), args[2:]
    limit = float(os.environ.get("AIDC_ANSWER_LIMIT") or limit)
    answers = gather(names, question, limit)
    for name, answer in answers.items():
        if answer.code == 0:
            for line in answer.out.splitlines():
                print(f"{name}\t{line}")
        else:
            print(f"{name}\t!\t{why(answer)}")
        if quiet:
            continue
        if answer.late:
            tell(
                f"[aidc] error: {name} gave no answer within {limit:g} seconds, so it is not in this"
            )
        elif answer.code != 0 and not answer.err.strip():
            tell(f"[aidc] error: {name} could not be asked, and did not say why")
        else:
            tell(answer.err)
    return 0 if all(a.code == 0 for a in answers.values()) else 1


def find(args: list[str]) -> int:
    session, default, names, clusters = args[0], args[1], args[2].split(","), args[3].split(",")
    limit = float(os.environ.get("AIDC_ANSWER_LIMIT") or FIND_LIMIT)
    answers = gather(names, ["+session-where", session], limit, FIND_HURRY)
    found, no_login = [], False
    for name, answer in answers.items():
        if answer.code == 0:
            found.append(name)
        elif answer.code == NO_LOGIN:
            no_login = True
            tell(answer.err)  # with what to run
        elif answer.code == 3:
            tell(
                f"[aidc] {words(name)} answered with an error, not whether '{session}' is there ({answer.out.strip()}): "
                f"looking elsewhere (--on {name} to insist)"
            )
        elif answer.code != 1:
            tell("" if answer.late else answer.err)
            tell(
                f"[aidc] {words(name)} did not answer: looking for '{session}' elsewhere (--on {name} to insist)"
            )
    if session == "git" and len(found) > 1:  # each place may run its own git agent
        found = sorted(found, key=lambda n: (n not in clusters, n != default))[:1]
    if len(found) > 1:
        which = "".join(f" --on {n}" for n in found)
        tell(
            f"[aidc] error: '{session}' is a session on more than one connection: say which with one of{which}"
        )
        return 1
    if not found and no_login:
        return 1
    # Nowhere: this machine says so itself, or the first of them.
    print(found[0] if found else "local" if "local" in names else names[0], end="")
    return 0


def words(name: str) -> str:
    """A connection as a sentence starts with it."""
    return {"local": "this machine", "cluster": "the cluster"}.get(name, name)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))  # what was started is then stopped too
    try:
        sys.exit({"ask": ask, "find": find}[sys.argv[1]](sys.argv[2:]))
    except KeyboardInterrupt:
        sys.exit(130)
