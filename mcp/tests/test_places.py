"""Sessions on another of the user's machines, and sessions with no container (aidc_mcp.places).

The server's side is the real code over a real ssh key; `ssh` is a stand-in that does what sshd does with the
line `aidc mcp connect` puts in ~/.ssh/authorized_keys; behind it are the real aidc, the real tmux and a stand-in
for Claude Code. Docker on that machine is a stand-in too, its session's tmux the same real one."""

import asyncio
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

import pytest

from aidc_mcp import authz, places
from aidc_mcp import transcript as ts
from aidc_mcp.service import config as orc
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import ending as edg
from aidc_mcp.service import sending as snd
from aidc_mcp.service import sessions as ses
from aidc_mcp.service import state as ss
from aidc_mcp.service import turns as tn

REPO = pathlib.Path(__file__).resolve().parents[2]
AIDC = REPO / "scripts" / "aidc"
HOST_KEY = "ssh-ed25519 " + "A" * 68

# What sshd does: the key has to be in authorized_keys, and then only its command runs.
SSH = r'''#!{python}
import os, re, subprocess, sys
home = {home!r}
args, key = sys.argv[1:], ""
open({log!r}, "a").write(" ".join(args) + "\n")
while args[0] != "--":
    if args[0] == "-o":
        if args[1].startswith("IdentityFile="):
            key = args[1].partition("=")[2]
        args = args[2:]
    else:
        args = args[1:]
if os.path.exists({away!r}):
    sys.stderr.write("ssh: connect to host x port 22: No route to host\n"); sys.exit(255)
public = open(key + ".pub").read().split()[1]
try:
    lines = open(home + "/.ssh/authorized_keys").read().splitlines()
except OSError:
    lines = []
for line in lines:
    m = re.match(r'restrict,command="((?:[^"\\]|\\.)*)" ssh-ed25519 (\S+) ', line)
    if m and m.group(2) == public:
        env = {{"HOME": home, "USER": "other", "SHELL": "/bin/sh", "SSH_ORIGINAL_COMMAND": args[2],
               "PATH": {bin!r} + ":" + home + "/.local/bin:/usr/bin:/bin", "LANG": "C.UTF-8",
               "TMPDIR": {tmp!r}}}
        os.chdir(home)
        sys.exit(subprocess.run(["bash", "-c", m.group(1).replace('\\"', '"')], env=env).returncode)
sys.stderr.write("other@x: Permission denied (publickey).\n"); sys.exit(255)
'''

# Docker there: one session, demo, whose dev container's tmux is a real one.
DOCKER = r'''#!/bin/bash
case "$*" in
    "network inspect"*aidc-demo-net) echo net-1 ;;
    "network inspect"*) echo "Error response from daemon: network not found" >&2; exit 1 ;;
    *"cat /var/state/tainted") if [ -f "{tmp}/tainted" ]; then cat "{tmp}/tainted"; else echo "cat: No such file or directory" >&2; exit 1; fi ;;
    "inspect -f"*aidc-demo-dev) echo AIDC_REPO_PATH=/work/shop ;;
    "exec -i -u vscode aidc-demo-dev tmux "*) shift 6; exec tmux -S "{tmp}/demo.sock" "$@" ;;
    *) echo "docker stub: $*" >&2; exit 99 ;;
esac
'''

pytestmark = pytest.mark.skipif(
    not all(shutil.which(t) for t in ("tmux", "ssh-keygen", "yq", "jq")),
    reason="needs tmux, ssh-keygen, yq and jq")


class There:
    """The other machine."""

    def __init__(self, tmp):
        self.tmp, self.home, self.bin = tmp, tmp / "there", tmp / "bin"
        self.away = tmp / "away"
        self.keys = self.home / ".ssh" / "authorized_keys"
        for folder in (self.home / ".local" / "bin", self.home / "work" / "shop", self.bin,
                       tmp / "hostkeys"):
            folder.mkdir(parents=True)
        (tmp / "hostkeys" / "ssh_host_ed25519_key.pub").write_text(f"{HOST_KEY} root@there\n")
        claude = f'#!/bin/bash\nexec "{sys.executable}" "{REPO}/tests/unit/lib/fake-claude.py" "$@"\n'
        self.program("claude", claude)
        self.program("docker", DOCKER.format(tmp=tmp))
        self.program("kubectl", "#!/bin/sh\nexit 99\n")
        self.program("ssh", SSH.format(python=sys.executable, home=str(self.home), bin=str(self.bin),
                                       away=str(self.away), log=str(tmp / "ssh.log"), tmp=str(tmp)))
        aidc = self.home / ".local" / "bin" / "aidc"
        aidc.write_text(f'#!/bin/bash\nexec bash "{AIDC}" "$@"\n')
        aidc.chmod(0o755)

    def program(self, name, text):
        (self.bin / name).write_text(text)
        (self.bin / name).chmod(0o755)

    def aidc(self, *args, text="", **env):
        """aidc typed on that machine."""
        return subprocess.run(
            ["bash", str(AIDC), *args], input=text, capture_output=True, text=True, cwd=self.home,
            env={"HOME": str(self.home), "PATH": f"{self.bin}:/usr/bin:/bin", "USER": "other",
                 "AIDC_HOST_KEYS": str(self.tmp / "hostkeys"), "LANG": "C.UTF-8",
                 "TMPDIR": str(self.tmp), **env})

    def stop(self):
        sockets = [*(self.home / ".local/state/aidc/tmux").glob("*.sock"), self.tmp / "demo.sock"]
        for sock in sockets:
            subprocess.run(["tmux", "-S", str(sock), "kill-server"], capture_output=True)


@pytest.fixture
def there(monkeypatch):
    # Short: a socket's path is at most 107 characters.
    tmp = pathlib.Path(tempfile.mkdtemp(prefix="aidc-pl.", dir="/tmp"))
    machine = There(tmp)
    monkeypatch.setenv("PATH", f"{machine.bin}:{os.environ['PATH']}")
    monkeypatch.setenv("TMPDIR", str(tmp))
    monkeypatch.setenv("AIDC_CLI", str(AIDC))
    monkeypatch.setattr(ss, "PLACES_DIR", tmp / "state" / "places")
    monkeypatch.setattr(places, "FRESH_S", 0.0)
    monkeypatch.setattr(places, "AWAY_S", 0.0)
    for table in (places._looks, places._looking, places._asking):
        table.clear()
    yield machine
    machine.stop()
    shutil.rmtree(tmp, ignore_errors=True)


def turn_on(there, capsys, name="desk", kind="tmux"):
    """What `aidc mcp connect` does."""
    assert places.main(["key", name]) == 0
    ident, _, key = capsys.readouterr().out.strip().partition(" ")
    said = there.aidc("--served", f"{kind}={name}", "let-in", ident, text=key)
    assert said.returncode == 0, said.stderr
    person = json.loads(said.stdout)
    places._put(name, {"kind": kind, "user": person["user"], "host": "", "address": "192.0.2.9",
                       "port": 22, "known": person["keys"]})
    return ident


async def announce():
    return None


async def until(check, what):
    for _ in range(240):
        got = await check()
        if got:
            return got
        await asyncio.sleep(0.25)
    from aidc_mcp import audit
    said = audit._AUDIT_PATH.read_text() if audit._AUDIT_PATH.exists() else ""
    raise AssertionError(f"never: {what}\n{said[-4000:]}")


async def free(name):
    async def check():
        places.forget(name)
        return tn.paste_reason(await tn.session_state("", name)) == ""
    await until(check, f"{name} is free")


@pytest.fixture
def replies(monkeypatch):
    """An orchestrator that takes replies, and a watcher that asks often."""
    got = []

    async def post(callback_base, conversation_id, turn, *, attempt, session):
        got.append((session, conversation_id, turn.text))
        return True
    monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "http://orchestrator.local")
    monkeypatch.setattr(orc, "orchestrator_turn_settle_seconds", lambda: 0.0)
    monkeypatch.setattr(dlv, "ELSEWHERE_POLL_S", 0.3)
    monkeypatch.setattr(dlv.cbk, "post_turn", post)
    monkeypatch.setattr(tn, "FREE_POLL_S", 0.2)
    monkeypatch.setattr(snd, "_QUEUE_POLL_S", 2.0)
    return got


async def test_a_session_with_no_container_from_create_to_end(there, capsys, replies):
    turn_on(there, capsys)
    assert await asyncio.to_thread(places.main, ["try", "desk"]) == 0, capsys.readouterr().err

    made = await ses.create("demo", repo="work/shop", connection="desk")
    assert made["ok"], made
    assert made["data"]["name"] == "demo@desk" and made["data"]["container"] is False
    assert "no container" in made["data"]["note"]
    await free("demo@desk")

    sent = await snd.send("demo@desk", "say hello", "conv-1", announce=announce)
    assert sent["ok"] and sent["data"]["status"] == "sent", sent

    async def came():
        return replies
    (session, conversation, text), *more = await until(came, "the reply")
    assert (session, conversation) == ("demo@desk", "conv-1")
    assert text.startswith("DID: ") and "say hello" in text and not more

    view = await ses.transcript("demo@desk")
    assert "say hello" in json.dumps(view["data"]["turns"])
    status = (await ses.status("demo@desk"))["data"]
    assert status["container"] is False and status["connection"] == "desk"
    assert status["claude_running"] is True and status["working"] is False
    assert status["repo"] == str(there.home / "work" / "shop")
    assert "no container" in status["raw"]

    ended = await edg.end("demo@desk", announce=announce)
    assert ended["ok"] and ended["data"]["status"] == "ended", ended
    assert "demo" not in there.aidc("--here", "tmux=desk", "+sessions").stdout
    assert (there.home / "work" / "shop").is_dir()
    again = await edg.end("demo@desk", announce=announce)
    assert again["data"]["status"] == "already_ended"


async def test_a_prompt_waits_for_a_busy_claude_and_goes_in_after(there, capsys, replies,
                                                                  monkeypatch):
    monkeypatch.setattr(snd, "SEND_FREE_WAIT_S", 0.5)
    (there.home / "keep-working").touch()
    turn_on(there, capsys)
    assert (await ses.create("demo", repo="work/shop", connection="desk"))["ok"]
    await free("demo@desk")
    await snd.send("demo@desk", "work hard", "conv-1", announce=announce)
    joined = await snd.send("demo@desk", "and then this", "conv-1", deliver="join",
                            announce=announce)
    assert joined["data"]["status"] == "queued", joined
    assert joined["data"]["waiting_reason"] == "claude_busy"
    (there.home / "keep-working").unlink()

    async def both():
        return len(replies) >= 2
    await until(both, "both replies")
    assert [("work hard" in r[2], "and then this" in r[2]) for r in replies] == \
        [(True, False), (False, True)]
    assert not ss.pending_sends.get("demo@desk")


async def test_a_permission_question_is_named_and_nothing_is_typed_into_it(there, capsys, replies):
    turn_on(there, capsys)
    assert (await ses.create("demo", repo="work/shop", connection="desk"))["ok"]
    await free("demo@desk")
    await snd.send("demo@desk", "ask me", "conv-1", announce=announce)

    async def asking():
        report = await ses.session_report("demo@desk")
        return report if report.get("dialog") == "permission_menu" else None
    report = await until(asking, "the question")
    assert report["why"] == tn.WHY_ON_PERMISSION
    sent = await snd.send("demo@desk", "another", "conv-1", announce=announce)
    assert sent["data"]["status"] == "queued"
    assert sent["data"]["waiting_reason"] == tn.WHY_NOT_AT_PROMPT


async def test_a_machine_that_is_away_keeps_its_prompts_and_says_so(there, capsys, replies,
                                                                    monkeypatch):
    turn_on(there, capsys)
    assert (await ses.create("demo", repo="work/shop", connection="desk"))["ok"]
    await free("demo@desk")
    there.away.touch()
    sent = await snd.send("demo@desk", "later", "conv-1", announce=announce)
    assert sent["data"]["status"] == "queued"
    assert sent["data"]["waiting_reason"] == tn.WHY_AWAY
    status = (await ses.status("demo@desk"))["data"]
    assert status["working"] is None and "cannot be reached" in status["note"]
    refused = await edg.end("demo@desk", announce=announce)
    assert refused["error_code"] == "session_unknown"
    monkeypatch.setattr(ses.com, "run_cli", lambda a: {"exit": 0, "stdout": "", "stderr": ""})
    listed = (await ses.list_sessions())["data"]
    assert listed["connections"][1]["answers"] is False
    assert "No route to host" in listed["connections"][1]["problem"]
    there.away.unlink()

    async def came():
        return replies
    assert "later" in (await until(came, "the reply"))[0][2]


async def test_a_prompt_lost_on_the_way_is_looked_for_before_it_is_typed_again(
        there, capsys, replies, monkeypatch):
    turn_on(there, capsys)
    assert (await ses.create("demo", repo="work/shop", connection="desk"))["ok"]
    await free("demo@desk")
    real, tries = places.type_in, []

    async def lost(name, text):
        tries.append(text)
        await real(name, text)
        raise places.NotReached("the connection broke")
    monkeypatch.setattr(places, "type_in", lost)
    await snd.send("demo@desk", "once only", "conv-1", announce=announce)

    async def gone():
        return not ss.pending_sends.get("demo@desk") and replies
    await until(gone, "the queue is empty")
    assert len(tries) == 1


async def test_list_names_every_place_and_which_sessions_have_no_container(there, capsys,
                                                                           monkeypatch):
    turn_on(there, capsys)
    assert (await ses.create("demo", repo="work/shop", connection="desk"))["ok"]
    monkeypatch.setattr(ses.com, "run_cli", lambda a: {"exit": 0, "stdout": "", "stderr": ""})
    listed = (await ses.list_sessions())["data"]
    assert listed["connections"] == [
        {"name": "local", "type": "local", "container": True, "answers": True},
        {"name": "desk", "type": "tmux", "container": False, "answers": True}]
    (row,) = listed["sessions"]
    assert (row["name"], row["connection"], row["container"]) == ("demo@desk", "desk", False)


async def test_docker_on_another_machine(there, capsys, replies):
    """Its session is followed and typed into through the docker there."""
    turn_on(there, capsys, "mac", "local")
    subprocess.run(["tmux", "-f", "/dev/null", "-S", str(there.tmp / "demo.sock"), "new-session",
                    "-d", "-s", "main", "-n", "claude", "-x", "200", "-y", "50",
                    f"{there.bin}/claude"], check=True,
                   env={**os.environ, "HOME": str(there.home), "LANG": "C.UTF-8"})
    kept = there.home / ".local/state/aidc-mcp/transcripts/demo/hook-events"
    kept.mkdir(parents=True)
    event = {"event": "SessionStart", "at": ts.now_iso(), "source": "startup"}
    (kept / "1700000000000000000-1.json").write_text(json.dumps(event))
    await free("demo@mac")
    seen = await places.look("demo@mac")
    assert seen.instance == "net-1" and seen.repo == "/work/shop" and seen.container
    assert await places.type_in("demo@mac", "say hello") == "free"
    assert "DID: say hello" in (await places.look("demo@mac")).screen
    (there.tmp / "tainted").write_text('{"tainted_at": "2026-01-01", "trigger": "malware"}')
    refused = await authz.refusal_of("session_send", {"name": "demo@mac"})
    assert refused["error_code"] == "tainted"
    with pytest.raises(places.PlaceError, match="tainted"):
        await places.type_in("demo@mac", "no")
    assert (await places.look("gone@mac")).state == places.GONE


@pytest.mark.parametrize("tool", ["session_exec", "file_get", "file_put", "repo_diff", "audit_get",
                                  "session_invoke", "session_interrupt", "session_mcp_set"])
async def test_what_needs_a_container_is_refused_with_why(there, capsys, tool):
    turn_on(there, capsys)
    turn_on(there, capsys, "mac", "local")
    refused = await authz.refusal_of(tool, {"name": "demo@desk"})
    assert refused["error_code"] == "not_there" and "has none" in refused["error"]
    refused = await authz.refusal_of(tool, {"name": "demo@mac"})
    assert refused["error_code"] == "not_there" and "on another machine (mac)" in refused["error"]


async def test_a_place_that_is_not_turned_on_is_refused(there, capsys):
    ident = turn_on(there, capsys)
    refused = await authz.refusal_of("session_send", {"name": "demo@mac"})
    assert refused["error_code"] == "no_such_session"
    assert "aidc mcp connect" in refused["error"] and "turned on: desk" in refused["error"]
    assert (await ses.create("x", repo="work", connection="mac"))["error_code"] == "not_configured"
    # Turned off while the server runs: known at once, its key gone.
    assert places.main(["drop", "desk"]) == 0
    assert capsys.readouterr().out.strip() == ident
    assert (await authz.refusal_of("session_send", {"name": "demo@desk"}))["error_code"] \
        == "no_such_session"
    assert (await tn.session_instance("demo@desk"))[0] == tn.SESSION_GONE
    assert list(ss.PLACES_DIR.glob("desk*")) == []


async def test_create_there_refuses_what_it_has_no_use_for(there, capsys):
    turn_on(there, capsys)
    for more, named in (({"workspace": "/x"}, "workspace"), ({"profile": "go"}, "profile"),
                        ({"git_name": "A", "git_email": "a@b.example"}, "git_name")):
        refused = await ses.create("demo", repo="work", connection="desk", **more)
        assert refused["error_code"] == "invalid_argument" and named in refused["error"]
    refused = await ses.create("demo", connection="desk")
    assert "repo is required" in refused["error"]
    refused = await ses.create("demo", repo="/etc", connection="desk")
    assert refused["error_code"] == "cli_failed" and "has to be a folder inside" in refused["error"]


@pytest.mark.parametrize("said", [
    {"kind": "ssh"}, {"user": "-oProxyCommand=x"}, {"address": "-x"}, {"port": "x"}, {"port": 0},
    {"known": []}, {"known": ["a\nb c"]}, {"host": "a b"}])
def test_what_is_known_of_a_place_is_checked(there, said):
    good = {"kind": "tmux", "user": "me", "host": "", "address": "192.0.2.1", "port": 22,
            "known": [HOST_KEY]}
    places.parse("desk", good)
    with pytest.raises(places.PlaceError):
        places.parse("desk", {**good, **said})


def test_ssh_uses_this_places_own_key_and_known_host(there, capsys):
    turn_on(there, capsys)
    argv = places.place_of("desk").argv(["+probe"])
    for option in (f"IdentityFile={ss.PLACES_DIR}/desk.key", "IdentitiesOnly=yes",
                   "StrictHostKeyChecking=yes", "HostKeyAlias=desk", "BatchMode=yes",
                   f"UserKnownHostsFile={ss.PLACES_DIR}/desk.known"):
        assert option in argv
    assert any(a.startswith("ControlPath=") and "/aidc-ssh/desk/" in a for a in argv)
    assert (ss.PLACES_DIR / "desk.known").read_text() == f"desk {HOST_KEY}\n"
    assert (ss.PLACES_DIR / "desk.key").stat().st_mode & 0o77 == 0


def test_a_mirror_takes_only_what_follows_what_it_has(tmp_path):
    import base64
    def part(start, text):
        return {"from": start, "data": base64.b64encode(text).decode(), "time": 1.0, "more": False}
    def said(name, piece):
        return {"files": {name: piece}, "events": [["../x.json", "{}"]], "more": False}
    places._keep(tmp_path, "i", said("a.jsonl", part(0, b"one\n")))
    places._keep(tmp_path, "i", said("a.jsonl", part(4, b"two\n")))
    places._keep(tmp_path, "i", said("a.jsonl", part(99, b"no\n")))
    places._keep(tmp_path, "i", said("../b.jsonl", part(0, b"no\n")))
    assert (tmp_path / "a.jsonl").read_bytes() == b"one\ntwo\n"
    assert not (tmp_path.parent / "b.jsonl").exists() and not (tmp_path / "x.json").exists()
