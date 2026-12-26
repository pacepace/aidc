"""session_end (MCP-48): only a session this server made, only when nothing is lost unasked, and
its branches readable afterwards.

The repositories are real ones on this machine. What a session's container would run runs here
instead (`repo.in_session`), and so does what the git container would: its real reader,
gitctl/git-read.sh (`repo.in_git_container`)."""
import asyncio
import json
import os
import pathlib
import subprocess

import pytest

from aidc_mcp import backend, headless, repo
from aidc_mcp import session_facts as sf
from aidc_mcp import transcript as ts
from aidc_mcp.service import callbacks as cbk
from aidc_mcp.service import common as com
from aidc_mcp.service import config as orc
from aidc_mcp.service import ending as edg
from aidc_mcp.service import made
from aidc_mcp.service import state as ss
from aidc_mcp.service import turns as tn
from tests import toolcall
from tests.statefiles import dead_letters

GIT_READ = pathlib.Path(__file__).parents[2] / "gitctl" / "git-read.sh"


def _git(cwd, *args):
    return subprocess.run(["git", "-c", "user.email=t@example.com", "-c", "user.name=t", *args],
                          cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class World:
    """One session, `task`, and what the backend says about it."""

    def __init__(self, repo_dir, transcripts):
        self.repo = repo_dir
        self.transcripts = transcripts
        self.instance = "id-1"
        self.state = tn.SESSION_EXISTS
        self.taint = None
        self.turn = tn.TURN_IDLE
        self.cli = []
        self.cli_exit = 0
        self.posts = []
        self.git_container = True
        self.exec_ok = True
        self.on_create = None

    async def session_instance(self, name):
        return self.state, self.instance if self.state == tn.SESSION_EXISTS else ""

    async def read_taint(self, name):
        if self.taint == "unknown":
            raise sf.TaintUnknown("no answer")
        return self.taint

    async def session_state(self, container, name):
        return tn.SessionState(True, None, self.turn, "why")

    async def repo_path(self, name):
        return self.repo if self.state == tn.SESSION_EXISTS else None

    async def run_backend(self, *args, timeout=20.0):
        return sf.BackendResult(0 if self.exec_ok else 1, b"", b"")

    def run_cli(self, args, timeout=60.0):
        self.cli.append(backend.cli_args(args))
        if args[0] == "create" and self.on_create is not None:
            self.on_create()
        if args[0] == "kill" and self.cli_exit == 0:
            self.state = tn.SESSION_GONE
        return {"exit": self.cli_exit, "stdout": "done", "stderr": ""}

    async def post_turn(self, base, cid, turn, *, attempt=0, session=""):
        self.posts.append(cbk.callback_body(turn, session))
        return True

    def says(self, **line):
        """A line of the session's transcript."""
        self.transcripts.mkdir(parents=True, exist_ok=True)
        with (self.transcripts / "c.jsonl").open("a") as f:
            f.write(json.dumps(line) + "\n")


@pytest.fixture
def world(tmp_path, monkeypatch):
    origin = tmp_path / "origin.git"
    _git(tmp_path, "init", "-q", "--bare", "-b", "main", str(origin))
    root = tmp_path / "repo"
    _git(tmp_path, "init", "-q", "-b", "main", str(root))
    (root / "a.txt").write_text("one\n")
    (root / "src").mkdir()
    (root / "src" / "mod.py").write_text("def f():\n    return 1\n")
    _git(root, "add", ".")
    _git(root, "commit", "-qm", "first")
    _git(root, "remote", "add", "origin", str(origin))
    _git(root, "push", "-q", "-u", "origin", "main")
    _git(root, "switch", "-qc", "feat/x")
    (root / "a.txt").write_text("one\ntwo\n")
    _git(root, "commit", "-qam", "second")
    real = os.path.realpath(root)

    monkeypatch.setattr(ss, "TRANSCRIPTS_BASE", tmp_path / "transcripts")
    w = World(real, tmp_path / "transcripts" / "task")
    monkeypatch.setattr(tn, "session_instance", w.session_instance)
    monkeypatch.setattr(tn, "session_state", w.session_state)
    monkeypatch.setattr(sf, "read_taint", w.read_taint)
    monkeypatch.setattr(sf, "repo_path", w.repo_path)
    monkeypatch.setattr(sf, "run_backend", w.run_backend)
    monkeypatch.setattr(com, "run_cli", w.run_cli)
    monkeypatch.setattr(cbk, "post_turn", w.post_turn)
    monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "http://orchestrator.local")
    monkeypatch.setattr(repo, "in_session", lambda name, d, inner: (inner, d))

    def in_git_container(git_dir, args):
        if not w.git_container:
            return ["sh", "-c", "echo 'Error: container aidc-git-dev is not running' >&2; exit 1"], None
        return ["bash", str(GIT_READ), git_dir, *args], None
    monkeypatch.setattr(repo, "in_git_container", in_git_container)
    made.record("task", "id-1")
    return w


async def _end(name="task", **kw):
    return await toolcall.tool("session_end")(name=name, **kw)


def _refused(w, res, code):
    assert (res["ok"], res.get("error_code")) == (False, code), res
    assert not [a for a in w.cli if a[0] == "kill"], "a refusal removes nothing"


def _unmade():
    made._store().delete("made_sessions", "task")


def _queue(*prompts):
    ss.queue_loaded.add("task")
    ss.pending_sends["task"] = [
        ts.QueuedPrompt(text, "2026-12-24T00:00:00Z", conversation_id="c1", prompt_id=pid,
                        session_instance="id-1", request_key=key)
        for text, pid, key in prompts]


# --- which sessions ------------------------------------------------------------------

async def test_it_ends_the_session_session_create_made(world):
    _unmade()
    world.state = tn.SESSION_GONE

    def appears():
        world.state = tn.SESSION_EXISTS
    world.on_create = appears
    assert (await toolcall.tool("session_create")(name="task", repo=world.repo))["ok"]
    res = await _end()
    assert res["ok"] and res["data"]["status"] == "ended"
    assert world.cli[-1] == ["kill", "task"]


async def test_on_a_cluster_the_same_verb_is_told_the_backend(world, monkeypatch):
    monkeypatch.setenv(backend.KIND_ENV, "kubernetes")
    monkeypatch.setenv(backend.NAMESPACE_ENV, "aidc-alice")
    assert (await _end())["ok"]
    assert world.cli == [["kill", "task", "--backend", "kubernetes"]]


async def test_a_create_that_failed_over_a_persons_session_does_not_claim_it(world):
    _unmade()
    world.cli_exit = 1    # "already exists": there before the create and there after
    await toolcall.tool("session_create")(name="task", repo=world.repo)
    world.cli_exit = 0
    _refused(world, await _end(), "not_created_here")


async def test_a_session_made_any_other_way_is_refused(world):
    _refused(world, await _end("another"), "not_created_here")
    _refused(world, await _end("git"), "not_created_here")


async def test_a_person_s_session_of_the_same_name_is_refused(world):
    world.instance = "id-2"
    _refused(world, await _end(), "not_created_here")


async def test_a_session_that_is_not_there(world):
    world.state = tn.SESSION_GONE
    _refused(world, await _end(), "no_such_session")
    world.state = tn.SESSION_UNKNOWN
    _refused(world, await _end(), "session_unknown")


# --- the refusals, each with its code --------------------------------------------------

async def test_a_tainted_session_is_refused_whatever_is_passed(world):
    world.taint = {"at": "t", "trigger": "blocklist", "domain": "bad.example"}
    _refused(world, await _end(stop_work=True, discard_changes=True), "tainted")
    world.taint = "unknown"
    _refused(world, await _end(stop_work=True, discard_changes=True), "taint_unknown")


@pytest.mark.parametrize("turn", [tn.TURN_RUNNING, tn.TURN_UNKNOWN])
async def test_a_running_turn_is_refused_unless_stop_work(world, turn):
    world.turn = turn
    _refused(world, await _end(discard_changes=True), "turn_running")
    res = await _end(stop_work=True)
    assert res["ok"] and res["data"]["was_working"]


@pytest.mark.parametrize("runs", [None, [{"run_id": "", "started_at": 0.0, "prompt": "p", "pid": 7}]])
async def test_a_headless_run_counts_as_work_and_so_does_not_knowing(world, runs, monkeypatch):
    async def found(container):
        return runs
    monkeypatch.setattr(headless, "container_runs", found)
    _refused(world, await _end(), "turn_running")


async def test_waiting_prompts_are_refused_unless_stop_work_then_each_is_reported(world):
    _queue(("do this", "p-1", "k-1"), ("then that", "p-2", ""))
    res = await _end()
    _refused(world, res, "prompts_waiting")
    assert res["data"]["prompts"] == [{"prompt_id": "p-1", "request_key": "k-1"},
                                      {"prompt_id": "p-2"}]
    assert len(ss.pending_sends["task"]) == 2

    res = await _end(stop_work=True)
    assert res["data"]["dropped"] == [{"prompt_id": "p-1", "request_key": "k-1"},
                                      {"prompt_id": "p-2"}]
    for _ in range(200):
        if len(world.posts) == 2:
            break
        await asyncio.sleep(0.01)
    assert [p["error_code"] for p in world.posts] == ["prompt_dropped"] * 2
    assert world.posts[0]["prompts"][0]["request_key"] == "k-1"
    assert len(dead_letters(ss.WATCHER_STATE_DIR, "send")) == 2
    assert not ss.pending_sends.get("task")


async def test_a_removal_that_failed_drops_no_prompt(world):
    _queue(("do this", "p-1", "k-1"))
    world.cli_exit = 1
    res = await _end(stop_work=True)
    assert res["error_code"] == "cli_failed"
    assert len(ss.pending_sends["task"]) == 1 and not world.posts
    # half removed: its containers answer nothing now, and it had passed every check
    world.exec_ok, world.taint, world.turn, world.cli_exit = False, "unknown", tn.TURN_UNKNOWN, 0
    assert (await _end())["data"]["status"] == "ended"


@pytest.mark.parametrize("change", ["edited", "new", "staged"])
async def test_uncommitted_changes_are_refused_unless_discard_changes(world, change):
    if change == "new":
        pathlib.Path(world.repo, "src", "new.py").write_text("x\n")
    else:
        pathlib.Path(world.repo, "a.txt").write_text("changed\n")
        if change == "staged":
            _git(world.repo, "add", "a.txt")
    res = await _end(stop_work=True)
    _refused(world, res, "uncommitted_changes")
    path = "src/new.py" if change == "new" else "a.txt"
    assert res["data"]["uncommitted"] == [{"tree": world.repo, "changes": 1, "paths": [path]}]
    assert (await _end(discard_changes=True))["data"]["uncommitted"]
    assert pathlib.Path(world.repo, path).exists(), "the user's folder is left as it is"


async def test_the_session_s_own_worktree_counts_and_another_s_does_not(world):
    own, other = f"{world.repo}/.trees/own", f"{world.repo}/.trees/other"
    for tree in (own, other):
        _git(world.repo, "worktree", "add", "-q", "-b", os.path.basename(tree), tree)
        pathlib.Path(tree, "a.txt").write_text("changed\n")
    world.says(cwd=world.repo, message="git worktree add .trees/own")
    res = await _end()
    _refused(world, res, "uncommitted_changes")
    assert [t["tree"] for t in res["data"]["uncommitted"]] == [own]
    _git(own, "checkout", "-q", "a.txt")
    assert (await _end())["ok"], "another session's tree does not hold this one"


async def test_a_session_started_in_no_repository_is_judged_where_it_worked(world, tmp_path):
    work, world.repo = world.repo, os.path.realpath(tmp_path / "transcripts")
    os.makedirs(world.repo, exist_ok=True)
    world.says(cwd=world.repo)
    world.says(cwd=f"{work}/src")
    pathlib.Path(work, "a.txt").write_text("changed\n")
    _refused(world, await _end(), "uncommitted_changes")
    d = (await _end(discard_changes=True))["data"]
    assert d["repo"] == work and [b["name"] for b in d["branches"]] == ["feat/x"]


async def test_a_session_in_no_repository_at_all_ends(world, tmp_path):
    world.repo = os.path.realpath(tmp_path)
    d = (await _end())["data"]
    assert (d["repo"], d["branches"], d["branches_readable"]) == (None, [], False)


async def test_changes_that_cannot_be_read_are_not_taken_for_none(world, monkeypatch):
    monkeypatch.setattr(repo, "in_session", lambda name, d, inner: (["sh", "-c", "exit 1"], None))
    _refused(world, await _end(discard_changes=True), "session_unknown")


# --- the answer, and a repeat ------------------------------------------------------------

async def test_the_answer_lists_the_branches_not_on_github(world):
    _git(world.repo, "branch", "pushed", "origin/main")
    d = (await _end())["data"]
    sha = _git(world.repo, "rev-parse", "feat/x")
    assert d["branches"] == [{"name": "feat/x", "commits": 1, "commit": sha, "subject": "second"}]
    assert (d["repo"], d["branch"], d["branches_readable"]) == (world.repo, "feat/x", True)


async def test_a_repeat_says_it_has_already_ended_and_answers_the_same(world):
    first = (await _end())["data"]
    # on a cluster the volume can still be there, being deleted
    for state in (tn.SESSION_GONE, tn.SESSION_EXISTS):
        world.state = state
        again = (await _end())["data"]
        assert again["status"] == "already_ended"
        assert again["branches"] == first["branches"] and again["ended_at"] == first["ended_at"]
    assert len(world.cli) == 1


async def test_a_server_that_stopped_during_the_removal_still_knows(world):
    await _end()
    row = made.row_of("task")
    made.update("task", {k: v for k, v in row.items() if k != "ended_at"})
    d = (await _end())["data"]
    assert d["status"] == "already_ended" and d["branches"]


async def test_a_caller_that_goes_away_leaves_a_whole_removal(world, monkeypatch):
    started = asyncio.Event()
    events: list[dict] = []
    monkeypatch.setattr(edg.audit, "log_event", lambda event, **kw: events.append(kw))

    async def slow(container, name):
        started.set()
        await asyncio.sleep(0.05)
        return tn.SessionState(False, None, tn.TURN_IDLE, "")
    monkeypatch.setattr(tn, "session_state", slow)
    call = asyncio.create_task(_end())
    await started.wait()
    call.cancel()
    with pytest.raises(asyncio.CancelledError):
        await call
    assert (await _end())["data"]["status"] == "already_ended"
    # the removal is in the audit log though nobody was there for its answer
    assert [e["ok"] for e in events if e["tool"] == "session_end"] == [True, True]


async def test_nothing_more_is_sent_to_a_session_that_has_ended(world):
    await _end()
    world.state = tn.SESSION_EXISTS
    res = await toolcall.tool("session_send")(name="task", prompt="more", conversation_id="c1")
    assert res["error_code"] == "no_such_session"


# --- its branches afterwards ---------------------------------------------------------------

@pytest.fixture
async def ended(world):
    assert (await _end())["ok"]
    # someone else goes on in the repository: the reads are of the branch it was on
    _git(world.repo, "switch", "-q", "main")
    pathlib.Path(world.repo, "a.txt").write_text("not the session's\n")
    return world


async def _read(tool, **kw):
    return await toolcall.tool(tool)(name="task", **kw)


async def test_the_reads_go_on_answering(ended):
    d = (await _read("file_get", path="a.txt"))["data"]
    assert (d["content"], d["ref"], d["ended"], d["more"]) == ("one\ntwo\n", "feat/x", True, False)
    assert d["path"] == f"{ended.repo}/a.txt"
    assert (await _read("file_get", path="a.txt", ref="main"))["data"]["content"] == "one\n"
    d = (await _read("file_get", path="a.txt", offset=4, limit=2))["data"]
    assert (d["content"], d["size"], d["next_offset"]) == ("tw", 8, 6)
    assert (await _read("file_list", pattern="*.py"))["data"]["files"] == ["src/mod.py"]
    assert (await _read("file_search", pattern="two"))["data"]["matches"] == [
        {"path": "a.txt", "line": 2, "text": "two"}]
    assert (await _read("file_search", pattern="absent"))["data"]["matches"] == []
    d = (await _read("repo_status"))["data"]
    assert (d["branch"], d["changes"]) == ("feat/x", [])
    assert [c["subject"] for c in (await _read("repo_log"))["data"]["commits"]] == ["second", "first"]
    d = (await _read("repo_branches"))["data"]
    assert d["current"] == "feat/x" and {b["name"] for b in d["branches"]} == {"main", "feat/x"}


@pytest.mark.parametrize("ref", ["main", "main..feat/x", "main...HEAD", "main..", "HEAD~1"])
async def test_a_diff_against_the_branch_it_was_on(ended, ref):
    d = (await _read("repo_diff", ref=ref))["data"]
    assert "+two" in d["diff"] and "not the session's" not in d["diff"]


async def test_what_only_a_working_tree_has_is_refused_not_guessed(ended):
    assert (await _read("repo_diff"))["error_code"] == "invalid_argument"
    assert (await _read("repo_diff", ref="main", staged=True))["error_code"] == "invalid_argument"


@pytest.mark.parametrize("kw,code", [
    ({"path": "none.txt"}, "not_found"), ({"path": "src"}, "invalid_argument"),
    ({"path": "../x"}, "outside_repo"), ({"path": "a.txt", "ref": "--output=x"}, "not_found"),
    ({"path": "a.txt", "ref": "nowhere"}, "not_found")])
async def test_a_file_that_cannot_be_read(ended, kw, code):
    assert (await _read("file_get", **kw))["error_code"] == code


async def test_a_git_container_that_is_not_there_is_said_with_what_to_do(ended):
    ended.git_container = False
    res = await _read("repo_log")
    assert res["error_code"] == "branches_unreadable"
    assert "aidc git start" in res["error"] and f"aidc repo add {ended.repo}" in res["error"]


async def test_the_end_says_when_the_branches_cannot_be_read(world):
    world.git_container = False
    d = (await _end())["data"]
    assert d["branches_readable"] is False and "aidc git start" in d["branches_note"]
    assert d["branches"], "they are still listed"
    # and once the user has started it, they are
    world.git_container = True
    assert (await _read("repo_log"))["ok"]


async def test_a_session_a_person_killed_is_not_read_afterwards(world):
    world.state = tn.SESSION_GONE
    assert (await _read("repo_log"))["error_code"] == "no_such_session"


async def test_the_reader_runs_in_the_git_container_as_its_agent(monkeypatch):
    argv, _ = _REAL_IN_GIT_CONTAINER("/r/.git", ["log"])
    assert argv == ["docker", "exec", "-u", "git", "aidc-git-dev", "timeout", "-k", "5", "30",
                    "/opt/aidc/lib/gitctl/git-read.sh", "/r/.git", "log"]
    monkeypatch.setenv(backend.KIND_ENV, "kubernetes")
    monkeypatch.setenv(backend.NAMESPACE_ENV, "aidc-alice")
    argv, _ = _REAL_IN_GIT_CONTAINER("/r/.git", ["log"])
    assert argv[:3] == ["kubectl", "-n", "aidc-alice"]
    assert argv[argv.index("-c") + 1] == "git" and argv[-2:] == ["/r/.git", "log"]


_REAL_IN_GIT_CONTAINER = repo.in_git_container


async def test_a_live_session_s_files_can_be_read_at_a_ref_too(world):
    assert (await _read("file_get", path="a.txt", ref="main"))["data"]["content"] == "one\n"
    assert (await _read("file_get", path="a.txt"))["data"]["content"] == "one\ntwo\n"
    assert (await _read("file_search", pattern="two", ref="main"))["data"]["matches"] == []
    assert "ended" not in (await _read("file_list", ref="main"))["data"]


@pytest.mark.parametrize("again", [False, True])
async def test_its_webhook_closes_after_a_while_unless_the_name_is_in_use_again(
        world, monkeypatch, again):
    monkeypatch.setattr(edg, "LAST_REPLY_S", 0.05)
    watcher = asyncio.create_task(asyncio.sleep(60))
    ss.session_watchers["task"] = watcher
    await _end()
    assert not watcher.done(), "a reply that had just finished still goes out"
    if again:
        world.state, world.instance = tn.SESSION_EXISTS, "id-2"
    await asyncio.sleep(0.3)
    assert watcher.done() is not again
    watcher.cancel()
    ss.session_watchers.pop("task", None)
