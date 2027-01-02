"""Behavioral tests for the tool surface (aidc_mcp/tearstools, served by aidc_mcp/server.py).

Every tool shells out (docker exec / the aidc CLI). We mock exactly that layer —
`_run_cli`, `subprocess.run`, and `asyncio.create_subprocess_exec` — and assert on
the returned {"ok", "error"?, "data"?} envelopes and the main error branches, so
the tool bodies are pinned without a real Docker session.

session_send has its own file (test_session_send.py); this covers the rest.
"""
import asyncio
import importlib
import os
import subprocess
import time
from pathlib import Path

import pytest

from aidc_mcp import backend, scope, server
from aidc_mcp.service import common as com
from aidc_mcp.service import config as orc
from aidc_mcp.service import delivery as dlv
from aidc_mcp.service import sending as snd
from aidc_mcp.service import sessions as ses
from aidc_mcp.service import state as ss
from aidc_mcp.service import turns as tn
from tests import toolcall


def _tool(name):
    return toolcall.tool(name)


def _offered():
    """The tool names the local face lists, with the operator's settings as they are."""
    return {t.name for t in server.Face().listing()}


def _create_tool(monkeypatch):
    """session_create exists only where the operator turned it on (scope.ENABLE_CREATE_ENV
    / mcp.session_create), because it needs their home mounted into the container."""
    monkeypatch.setenv(scope.ENABLE_CREATE_ENV, "true")
    return _tool("session_create")


# --- fakes for the subprocess layer ------------------------------------------

class _FakeStream:
    def __init__(self, data: bytes):
        self._chunks = [data] if data else []

    def __aiter__(self):
        return self

    async def __anext__(self):
        if not self._chunks:
            raise StopAsyncIteration
        return self._chunks.pop(0)

    async def read(self):
        d = b"".join(self._chunks)
        self._chunks = []
        return d


class FakeProc:
    """Stand-in for an asyncio subprocess (stdout/stderr streams + returncode)."""

    def __init__(self, stdout=b"", stderr=b"", returncode=0):
        self.stdout = _FakeStream(stdout)
        self.stderr = _FakeStream(stderr)
        self.returncode = returncode

    async def wait(self):
        return self.returncode

    async def communicate(self, input=None):
        return await self.stdout.read(), await self.stderr.read()


class FakeCompleted:
    def __init__(self, returncode=0, stdout=b"", stderr=b""):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


def _patch_async_proc(monkeypatch, proc, record=None):
    async def _create(*args, **kwargs):
        if record is not None:
            record.append(list(args))
        return proc
    monkeypatch.setattr(asyncio, "create_subprocess_exec", _create)


def _patch_sync_run(monkeypatch, result, record=None):
    def _run(argv, **kwargs):
        if record is not None:
            record.append((argv, kwargs))
        if isinstance(result, BaseException):
            raise result
        return result
    monkeypatch.setattr(subprocess, "run", _run)


def _patch_exec_run(monkeypatch, result, record=None):
    """session_exec's run (ses._run_bounded: subprocess.run whose timeout survives a failed
    kill), stood in for as _patch_sync_run stands in for subprocess.run."""
    def _run(name, argv, timeout_seconds):
        if record is not None:
            record.append((argv, {"timeout": timeout_seconds}))
        if isinstance(result, BaseException):
            raise result
        return result
    monkeypatch.setattr(ses, "_run_bounded", _run)


def _patch_cli(monkeypatch, result, record=None):
    def _cli(args, timeout=60.0):
        if record is not None:
            record.append((args, timeout))
        return result(args) if callable(result) else result
    monkeypatch.setattr(com, "run_cli", _cli)


# --- session_create ----------------------------------------------------------

class TestSessionCreate:
    def test_absent_unless_the_operator_enabled_it(self, monkeypatch):
        monkeypatch.delenv(scope.ENABLE_CREATE_ENV, raising=False)
        assert "session_create" not in _offered()
        assert "session_send" in _offered()   # the rest are unaffected

    def test_present_when_enabled(self, monkeypatch):
        monkeypatch.setenv(scope.ENABLE_CREATE_ENV, "true")
        assert "session_create" in _offered()

    def test_any_other_value_leaves_it_off(self, monkeypatch):
        for value in ("1", "yes", "TRUE ", ""):
            monkeypatch.setenv(scope.ENABLE_CREATE_ENV, value)
            present = "session_create" in _offered()
            assert present is (value.strip().lower() == "true"), value

    async def test_requires_repo(self, monkeypatch):
        res = await _create_tool(monkeypatch)(name="proj")
        assert res["ok"] is False and "repo" in res["error"]

    async def test_a_path_outside_the_exposed_home_is_refused(self, monkeypatch, tmp_path):
        """repo and workspace become HOST bind mounts in the new session, but this server
        checks them against its own filesystem. Inside aidc-mcp those differ: /mnt, /srv
        and /tmp exist in the image, so naming one would mount the HOST's directory into
        the session (on WSL2, /mnt is every Windows drive)."""
        monkeypatch.setenv("AIDC_HOST_HOME", str(tmp_path / "home"))
        (tmp_path / "home").mkdir()

        def boom(*a, **k):
            raise AssertionError("the CLI must not run for a refused path")

        monkeypatch.setattr(com, "run_cli", boom)
        create = _create_tool(monkeypatch)
        for repo in ("/mnt", "/srv/x", str(tmp_path / "elsewhere")):
            res = await create(name="proj", repo=repo, ctx=None)
            assert res["ok"] is False, repo
            assert res["error_code"] == "path_not_allowed", repo
            assert str(tmp_path / "home") in res["error"]

    async def test_a_workspace_outside_it_is_refused_too(self, monkeypatch, tmp_path):
        home = tmp_path / "home"
        (home / "repo").mkdir(parents=True)
        monkeypatch.setenv("AIDC_HOST_HOME", str(home))

        def boom(*a, **k):
            raise AssertionError("the CLI must not run for a refused path")

        monkeypatch.setattr(com, "run_cli", boom)
        res = await _create_tool(monkeypatch)(
            name="proj", repo=str(home / "repo"), workspace="/srv", ctx=None)
        assert res["ok"] is False and res["error_code"] == "path_not_allowed"

    async def test_a_path_inside_the_exposed_home_is_allowed(self, monkeypatch, tmp_path):
        home = tmp_path / "home"
        (home / "repo").mkdir(parents=True)
        monkeypatch.setenv("AIDC_HOST_HOME", str(home))
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "created", "stderr": ""})
        res = await _create_tool(monkeypatch)(name="proj", repo=str(home / "repo"), ctx=None)
        assert res["ok"] is True

    async def test_no_host_home_means_no_extra_restriction(self, monkeypatch, tmp_path):
        """On the host (not inside aidc-mcp) the CLI sees the same filesystem the mounts
        are resolved against, so the path check there is the CLI's own."""
        monkeypatch.delenv("AIDC_HOST_HOME", raising=False)
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "created", "stderr": ""})
        res = await _create_tool(monkeypatch)(name="proj", repo="/srv/anything", ctx=None)
        assert res["ok"] is True

    async def test_happy_path(self, monkeypatch):
        monkeypatch.delenv("AIDC_HOST_HOME", raising=False)
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "created", "stderr": ""})
        res = await _create_tool(monkeypatch)(name="proj", repo="/host/repo", ctx=None)
        assert res["ok"] is True
        assert res["data"] == {"name": "proj", "log": "created"}

    async def test_failure_surfaces_stderr(self, monkeypatch):
        _patch_cli(monkeypatch, {"exit": 1, "stdout": "", "stderr": "boom"})
        res = await _create_tool(monkeypatch)(name="proj", repo="/r", ctx=None)
        assert res["ok"] is False and res["error"] == "boom"

    async def test_a_created_session_is_reported_changed_and_a_failed_one_is_not(
            self, monkeypatch):
        # the session list and its status resource change with a create (MCP-09)
        seen = []
        monkeypatch.setattr(ss, "session_change_listeners", [seen.append])
        _patch_cli(monkeypatch, {"exit": 1, "stdout": "", "stderr": "boom"})
        await _create_tool(monkeypatch)(name="proj", repo="/r")
        assert seen == []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "created", "stderr": ""})
        await _create_tool(monkeypatch)(name="proj", repo="/r")
        assert seen == ["proj"]


def _configure_default(value):
    """Write the operator's config with a top-level `connection:` line (value None: no line)."""
    cfg = Path(os.environ["HOME"]) / ".config" / "aidc" / "config.yaml"
    cfg.parent.mkdir(parents=True, exist_ok=True)
    lines = ["mcp:", "  session_create: true"]
    if value is not None:
        lines.insert(0, f"connection: {value}   # where aidc create puts a session")
    cfg.write_text("\n".join(lines) + "\n", encoding="utf-8")


class TestSessionCreateBackend:
    """The Kubernetes create refuses --repo (sessions there see the user's whole disk and
    make their own worktrees), so session_create must build the arguments for the backend
    the CLI will create on, read from the same config line the CLI dispatcher reads.
    Without it every MCP create fails for a user whose config says connection: cluster."""

    @pytest.fixture(autouse=True)
    def _no_host_home(self, monkeypatch):
        monkeypatch.delenv("AIDC_HOST_HOME", raising=False)

    async def test_docker_by_default_passes_the_repo_and_names_the_backend(self, monkeypatch):
        _configure_default(None)
        rec = []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "created", "stderr": ""}, record=rec)
        res = await _create_tool(monkeypatch)(
            name="proj", repo="/host/repo", workspace="/host", ctx=None)
        assert res["ok"] is True
        assert rec[0][0] == ["create", "proj", "--profile", "multi", "--repo", "/host/repo",
                             "--workspace", "/host", "--on", "local"]

    async def test_no_config_at_all_is_docker(self, monkeypatch):
        rec = []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "created", "stderr": ""}, record=rec)
        res = await _create_tool(monkeypatch)(name="proj", repo="/host/repo", ctx=None)
        assert res["ok"] is True and rec[0][0][-2:] == ["--on", "local"]

    async def test_kubernetes_config_leaves_out_the_repo(self, monkeypatch):
        _configure_default("cluster")
        rec = []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "ready", "stderr": ""}, record=rec)
        res = await _create_tool(monkeypatch)(name="proj", profile="python", ctx=None)
        assert res["ok"] is True
        assert rec[0][0] == ["create", "proj", "--profile", "python", "--on", "cluster"]
        assert "--repo" not in rec[0][0]

    async def test_an_added_cluster_and_quotes_are_read_as_the_cli_reads_them(self, monkeypatch):
        _configure_default('"lab"')
        aidc = Path(os.environ["HOME"]) / ".config" / "aidc"
        monkeypatch.setenv("AIDC_CLI", str(Path(__file__).parents[2] / "scripts" / "aidc"))
        for path, text in (("synced/connection-lab.yaml",
                            "name: lab\ntype: cluster\nserver: https://lab.example:6443\n"),
                           ("connections/lab/settings.yaml", "kubeconfig: /nowhere/lab.kc\n")):
            (aidc / path).parent.mkdir(parents=True, exist_ok=True)
            (aidc / path).write_text(text, encoding="utf-8")
        rec = []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "ready", "stderr": ""}, record=rec)
        res = await _create_tool(monkeypatch)(name="proj", ctx=None)
        assert res["ok"] is True and rec[0][0][-2:] == ["--on", "lab"]
        assert "--repo" not in rec[0][0]

    async def test_a_github_repo_on_kubernetes_is_passed_on_as_the_cli_takes_it(self, monkeypatch):
        """On the cluster session_create starts the session in a repo on the user's disk, named
        owner/name or by its GitHub URL, as `aidc create --repo` does (owner ruling 2026-12-02)."""
        _configure_default("cluster")
        for given in ("owner/app", "https://github.com/owner/app.git"):
            rec = []
            _patch_cli(monkeypatch, {"exit": 0, "stdout": "ready", "stderr": ""}, record=rec)
            events: list = []

            def log_event(kind, _events=events, **f):
                _events.append((kind, f))

            monkeypatch.setattr(ses.audit, "log_event", log_event)
            res = await _create_tool(monkeypatch)(name="proj", repo=given, ctx=None)
            assert res["ok"] is True, given
            assert ("tool_call", given) in [(k, f.get("repo")) for k, f in events], given
            assert rec[0][0] == ["create", "proj", "--profile", "multi", "--repo", given,
                                 "--on", "cluster"]

    async def test_a_path_or_a_workspace_on_kubernetes_is_refused_saying_what_it_takes(
            self, monkeypatch):
        _configure_default("cluster")

        def boom(*a, **k):
            raise AssertionError("the CLI must not run for a refused create")

        monkeypatch.setattr(com, "run_cli", boom)
        create = _create_tool(monkeypatch)
        for kwargs in ({"repo": "/home/u/app"}, {"workspace": "/home/u"},
                       {"repo": "owner/app", "workspace": "/home/u"}):
            res = await create(name="proj", ctx=None, **kwargs)
            assert (res["ok"], res["error_code"]) == (False, "invalid_argument"), kwargs
            assert "owner/name" in res["error"], kwargs

    async def test_a_cluster_server_creates_in_its_cluster_with_time_to_wait(self, monkeypatch):
        """The per-user server in the cluster creates the user's sessions there, whatever a
        config line says, and gives the create time for the cluster's two waits (the proxy up
        to five minutes, the dev pod up to ten)."""
        monkeypatch.setenv(backend.KIND_ENV, "kubernetes")
        monkeypatch.setenv(backend.NAMESPACE_ENV, "aidc-u-alice")
        _configure_default("local")
        rec = []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "ready", "stderr": ""}, record=rec)
        res = await _create_tool(monkeypatch)(name="proj", ctx=None)
        assert res["ok"] is True
        assert rec[0][0] == ["create", "proj", "--profile", "multi", "--on", "cluster"]
        assert rec[0][1] >= 900
        res = await _create_tool(monkeypatch)(name="proj", repo="/home/alice/app", ctx=None)
        assert (res["ok"], res["error_code"]) == (False, "invalid_argument")

    async def test_whom_the_session_commits_as_reaches_the_cli_on_both_backends(self, monkeypatch):
        rec = []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "ready", "stderr": ""}, record=rec)
        create = _create_tool(monkeypatch)
        for kind in ("cluster", None):
            _configure_default(kind)
            res = await create(name="proj", repo="" if kind else "/host/repo", ctx=None,
                               git_name="Zoë O'Neil", git_email="z@example.com")
            assert res["ok"] is True
            assert rec[-1][0][-4:-2] == ["--git-name=Zoë O'Neil", "--git-email=z@example.com"]
        made = len(rec)
        for name, email in (("Ann", ""), ("", "a@b"), ("A <x>", "a@b"), ("A\nB", "a@b"), (".", "a@b"), ("-n", "a@b"),
                            ("Ann", "nobody"), ("Ann", "a@b\n")):
            res = await create(name="proj", repo="/host/repo", ctx=None, git_name=name,
                               git_email=email)
            assert (res["ok"], res["error_code"]) == (False, "invalid_argument"), (name, email)
        assert len(rec) == made

    async def test_a_docker_server_creating_on_the_cluster_waits_as_long(self, monkeypatch):
        """The timeout follows the backend the create runs on, not the server's: a Docker
        server whose config says connection: cluster makes a cluster session, with the
        cluster's two waits."""
        _configure_default("cluster")
        rec = []
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "ready", "stderr": ""}, record=rec)
        res = await _create_tool(monkeypatch)(name="proj", ctx=None)
        assert res["ok"] is True and rec[0][0][-2:] == ["--on", "cluster"]
        assert rec[0][1] == ses.CREATE_TIMEOUT_S[backend.KUBERNETES] >= 900
        _configure_default(None)
        rec.clear()
        res = await _create_tool(monkeypatch)(name="proj", repo="/host/repo", ctx=None)
        assert rec[0][1] == 300.0

    async def test_a_cluster_creates_steps_are_reported_as_progress(self, monkeypatch, tmp_path):
        """The cluster create's own lines name its phases (TRS-04), each once, in order: the
        CLI's real output, read by the real streaming reader."""
        cli = tmp_path / "aidc"
        cli.write_text(
            "#!/bin/sh\n"
            "echo '[aidc] creating session proj in aidc-u-alice (repo /home/alice)'\n"
            "echo '[aidc] config: none found (defaults)'\n"
            "echo '[aidc] waiting for the proxy (squid, blocklist, policy, audit)'\n"
            "echo '[aidc] waiting for the dev pod to be ready'\n"
            "echo '[aidc] session proj is ready'\n")
        cli.chmod(0o755)
        monkeypatch.setattr(com, "AIDC", str(cli))
        reported = []

        async def progress(msg):
            reported.append(msg.split(":")[0])
        res = await ses.create_session("proj", ["create", "proj"], progress, False, "", "", "")
        assert res["ok"] is True
        assert reported == ["creating", "proxy", "dev pod", "ready"]

    async def test_only_the_first_top_level_connection_line_counts(self, monkeypatch):
        """The dispatcher takes the first line starting `connection:`; an indented key of
        another section is not it."""
        cfg = Path(os.environ["HOME"]) / ".config" / "aidc" / "config.yaml"
        cfg.parent.mkdir(parents=True)
        cfg.write_text("kubernetes:\n  connection: cluster\nconnection: local\n"
                       "connection: cluster\n", encoding="utf-8")
        assert backend.create_connection() == "local"


# --- session_list / status / kill (thin _run_cli wrappers) -------------------

class TestSimpleCliTools:
    async def test_list_happy(self, monkeypatch):
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "proj running", "stderr": ""})
        res = await _tool("session_list")()
        assert res["ok"] is True and res["data"]["raw"] == "proj running"

    async def test_list_failure(self, monkeypatch):
        _patch_cli(monkeypatch, {"exit": 2, "stdout": "", "stderr": "docker down"})
        res = await _tool("session_list")()
        assert res["ok"] is False and res["error"] == "docker down"

    async def test_status_happy(self, monkeypatch, idle_session):
        _patch_cli(monkeypatch, {"exit": 0, "stdout": "health=ok", "stderr": ""})
        res = await _tool("session_status")(name="proj")
        assert res["ok"] is True and "health=ok" in res["data"]["raw"]

    async def test_status_failure(self, monkeypatch):
        from aidc_mcp.service import turns as tn
        _patch_cli(monkeypatch, {"exit": 1, "stdout": "", "stderr": "no such session"})

        async def instance(name):
            return tn.SESSION_UNKNOWN, ""

        monkeypatch.setattr(tn, "session_instance", instance)
        res = await _tool("session_status")(name="ghost")
        assert res["ok"] is False and res["error"] == "no such session"

    @pytest.mark.parametrize("state, code", [("gone", "no_such_session"),
                                             ("unknown", "cli_failed"),
                                             ("exists", "cli_failed")])
    async def test_a_status_the_cli_refused_names_a_missing_session_as_such(
            self, monkeypatch, state, code):
        """A session that does not exist is no_such_session, as every other tool says it
        (the CLI's own refusal, on either backend, is only its stderr); any other failure,
        or one where whether it exists cannot be told, stays cli_failed."""
        from aidc_mcp.service import turns as tn
        _patch_cli(monkeypatch, {"exit": 1, "stdout": "",
                                 "stderr": "[aidc] error: no session 'ghost' in aidc-u-me"})

        async def instance(name):
            return state, ""

        monkeypatch.setattr(tn, "session_instance", instance)
        res = await _tool("session_status")(name="ghost")
        assert res["ok"] is False and res["error_code"] == code
        assert res["error"] == "[aidc] error: no session 'ghost' in aidc-u-me"

    def test_kill_not_advertised(self):
        """session_kill must NOT be exposed as an MCP tool.

        A weak orchestrator client agent called it and killed a live session
        (prod audit 2026-07-04 17:53). Killing is operator-only via the
        ``aidc kill`` CLI; MCP clients must not be able to discover or call it.
        """
        assert "session_kill" not in _offered()


# --- session_exec ------------------------------------------------------------

class TestSessionExec:
    async def test_happy(self, monkeypatch):
        rec = []
        _patch_exec_run(monkeypatch, FakeCompleted(0, stdout="hi", stderr=""), record=rec)
        res = await _tool("session_exec")(name="proj", cmd="echo hi")
        assert res["ok"] is True
        assert res["data"] == {"stdout": "hi", "stderr": "", "exit": 0}
        # Runs inside the session's dev container as vscode.
        argv = rec[0][0]
        assert argv[:5] == ["docker", "exec", "-u", "vscode", "aidc-proj-dev"]

    async def test_nonzero_exit_is_still_ok_envelope(self, monkeypatch):
        # A failing command is a successful tool call that reports exit!=0.
        _patch_exec_run(monkeypatch, FakeCompleted(3, stdout="", stderr="nope"))
        res = await _tool("session_exec")(name="proj", cmd="false")
        assert res["ok"] is True and res["data"]["exit"] == 3

    async def test_timeout(self, monkeypatch):
        _patch_exec_run(monkeypatch, subprocess.TimeoutExpired(cmd="x", timeout=60))
        res = await _tool("session_exec")(name="proj", cmd="sleep 999", timeout_seconds=60)
        assert res["ok"] is False and "timeout" in res["error"]

    async def test_a_kill_that_fails_still_ends_as_a_timeout(self, monkeypatch):
        """Live: a command that left a child in the background timed out, and the kill raised
        PermissionError (the child was another user's): the tool failed with that error
        instead of answering timeout. Now the timeout is the answer and the kill is logged."""
        events = []
        monkeypatch.setattr(ses.audit, "log_event", lambda kind, **f: events.append((kind, f)))
        monkeypatch.setattr(ses, "EXEC_KILL_WAIT_SECONDS", 0.2)
        monkeypatch.setattr(backend, "exec_argv",
                            lambda *a, **k: ["sh", "-c", "echo started; exec sleep 30"])
        procs = []
        real_kill = subprocess.Popen.kill

        def kill(self):
            procs.append(self)
            raise PermissionError(1, "Operation not permitted")
        monkeypatch.setattr(subprocess.Popen, "kill", kill)
        try:
            res = ses.exec_command("proj", "sleep 30 &", timeout_seconds=1)
        finally:
            for p in procs:
                real_kill(p)
                p.wait()
        assert res["ok"] is False and res["error_code"] == "timeout"
        assert res["error"] == "timeout after 1s"
        assert res["data"]["stdout"] == "started\n"
        kinds = [k for k, _ in events]
        assert "session_exec_kill_failed" in kinds and "session_exec_left_running" in kinds
        failed = dict(events)["session_exec_kill_failed"]
        assert failed["session"] == "proj" and failed["error_type"] == "PermissionError"

    async def test_a_child_already_gone_ends_as_a_timeout(self, monkeypatch):
        monkeypatch.setattr(ses.audit, "log_event", lambda kind, **f: None)
        monkeypatch.setattr(backend, "exec_argv", lambda *a, **k: ["sh", "-c", "exec sleep 30"])
        def kill(self):
            # The child ends just before the kill reaches it.
            self.terminate()
            self.wait()
            raise ProcessLookupError(3, "No such process")
        monkeypatch.setattr(subprocess.Popen, "kill", kill)
        res = ses.exec_command("proj", "x", timeout_seconds=1)
        assert res["ok"] is False and res["error_code"] == "timeout"

    def test_run_bounded_runs_and_kills(self):
        done = ses._run_bounded("proj", ["sh", "-c", "echo out; echo err >&2; exit 4"], 10)
        assert (done.returncode, done.stdout, done.stderr) == (4, "out\n", "err\n")
        start = time.monotonic()
        with pytest.raises(subprocess.TimeoutExpired):
            ses._run_bounded("proj", ["sh", "-c", "exec sleep 30"], 1)
        assert time.monotonic() - start < 10


# --- session_invoke ----------------------------------------------------------

class TestSessionInvoke:
    async def test_happy(self, monkeypatch):
        rec = []
        _patch_async_proc(monkeypatch, FakeProc(stdout=b"the answer", returncode=0), record=rec)
        res = await _tool("session_invoke")(name="proj", prompt="q", ctx=None)
        assert res["ok"] is True and res["data"]["response"] == "the answer"
        # Uses the in-container aidc-claude wrapper in --print mode.
        assert "aidc-claude" in rec[0] and "--print" in rec[0]

    async def test_failure_returns_stderr(self, monkeypatch):
        _patch_async_proc(monkeypatch, FakeProc(stdout=b"partial", stderr=b"kaboom", returncode=1))
        res = await _tool("session_invoke")(name="proj", prompt="q", ctx=None)
        assert res["ok"] is False and res["error"] == "kaboom"
        assert res["data"]["stdout"] == "partial"

    async def test_failure_without_stderr_has_fallback(self, monkeypatch):
        _patch_async_proc(monkeypatch, FakeProc(stdout=b"", stderr=b"", returncode=1))
        res = await _tool("session_invoke")(name="proj", prompt="q", ctx=None)
        assert res["ok"] is False and res["error"] == "claude failed"


# --- session_invoke_async ----------------------------------------------------

class TestSessionInvokeAsync:
    async def test_requires_callback_url(self, monkeypatch):
        monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "")
        res = await _tool("session_invoke_async")(name="proj", prompt="q", conversation_id="c1")
        assert res["ok"] is False and "callback_url" in res["error"]

    async def test_returns_running_immediately(self, monkeypatch):
        monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "http://cb")
        fired = []

        def fake_fire(coro):
            fired.append(coro)
            coro.close()  # don't actually run the background job

        monkeypatch.setattr(com, "fire", fake_fire)
        res = await _tool("session_invoke_async")(name="proj", prompt="q", conversation_id="c1")
        assert res["ok"] is True
        assert res["data"] == {"status": "running", "session": "proj", "conversation_id": "c1"}
        assert len(fired) == 1  # a background job was scheduled


# --- session_run -------------------------------------------------------------

class TestSessionRun:
    def test_run_not_advertised(self):
        """session_run must NOT be exposed as an MCP tool.

        Its synchronous, multi-turn round-trip regularly outlasts the orchestrator
        request window and times out the whole session (see the comment in
        the session tools). The service keeps it for easy re-advertisement, but
        MCP clients must not be able to discover or call it; multi-turn work is
        driven as repeated session_send calls instead.
        """
        assert "session_run" not in _offered()


# --- file_get ----------------------------------------------------------------
# Its confinement and windows are tested against real files in test_repo.py; here,
# only that the tool runs in the session's container and maps refusals to codes.

class TestFileGet:
    async def test_runs_the_reader_in_the_dev_container_as_vscode(self, monkeypatch):
        from aidc_mcp import repo, session_facts

        async def repo_path(name):
            return "/repo"
        monkeypatch.setattr(session_facts, "repo_path", repo_path)
        seen = []

        async def run(argv, *, cwd, cap, timeout=40):
            seen.append(argv)
            return repo.Ran(0, b"/repo/a.txt\n11\nhello world", "", False)
        monkeypatch.setattr(repo, "run_capped", run)
        res = await _tool("file_get")(name="proj", path="a.txt")
        assert res["ok"] is True
        assert res["data"]["content"] == "hello world" and res["data"]["path"] == "/repo/a.txt"
        assert seen[0][:5] == ["docker", "exec", "-u", "vscode", "-w"]
        assert "aidc-proj-dev" in seen[0]
        # the caller's path is an argument of the fixed script, never part of it
        assert seen[0][-4:] == ["/repo", "a.txt", "0", "100000"]

    async def test_no_dev_container_is_no_such_session(self):
        res = await _tool("file_get")(name="ghost", path="a.txt")
        assert res["ok"] is False and res["error_code"] == "no_such_session"


# --- file_put ----------------------------------------------------------------

class TestFilePut:
    async def test_happy(self, monkeypatch):
        rec = []
        _patch_sync_run(monkeypatch, FakeCompleted(0), record=rec)
        res = await _tool("file_put")(name="proj", path="/repo/a.txt", content="data")
        assert res["ok"] is True and res["data"] == {"path": "/repo/a.txt", "bytes": 4}
        assert rec[0][1]["input"] == b"data"  # content streamed via stdin

    async def test_failure(self, monkeypatch):
        _patch_sync_run(monkeypatch, FakeCompleted(1, stderr=b"permission denied"))
        res = await _tool("file_put")(name="proj", path="/repo/a.txt", content="x")
        assert res["ok"] is False and "permission denied" in res["error"]


# --- audit_get ---------------------------------------------------------------

def _docker_answers(monkeypatch, answers):
    """session_facts.run_backend answering by the docker subcommand's target."""
    from aidc_mcp import session_facts

    async def run(*args, timeout=20.0):
        for key, result in answers.items():
            if key in args:
                return result
        return session_facts.BackendResult(1, b"", b"No such file or directory")
    monkeypatch.setattr(session_facts, "run_backend", run)


class TestAuditGet:
    EVENTS = (b'{"at":"2026-01-01T00:00:00Z","trigger":"blocklist","outcome":"tainted"}\n'
              b"not-json-garbage\n"
              b'{"at":"2026-02-01T00:00:00Z","trigger":"tld","outcome":"logged"}\n')

    def _events(self, monkeypatch, events=EVENTS):
        from aidc_mcp import session_facts as sf
        _docker_answers(monkeypatch, {
            sf.POLICY_EVENTS_FILE: sf.BackendResult(0, events, b""),
            "aidc-proj-audit": sf.BackendResult(0, b"/home/u/.local/state/aidc/audit/proj\n", b""),
        })

    async def test_reads_the_policy_sidecars_events_and_the_typed_audit_dir(self, monkeypatch):
        self._events(monkeypatch)
        res = await _tool("audit_get")(name="proj")
        assert res["ok"] is True
        assert [e["trigger"] for e in res["data"]["events"]] == ["blocklist", "tld"]
        assert res["data"]["audit_dir"] == "/home/u/.local/state/aidc/audit/proj"
        assert res["data"]["count"] == 2 and res["data"]["cut"] is False

    async def test_no_events_logged_yet_is_none(self):
        res = await _tool("audit_get")(name="proj")
        assert res["ok"] is True and res["data"]["events"] == [] and res["data"]["count"] == 0

    async def test_no_such_session(self, monkeypatch):
        from aidc_mcp import session_facts as sf
        _docker_answers(monkeypatch, {sf.POLICY_EVENTS_FILE: sf.BackendResult(
            1, b"", b"Error response from daemon: No such container: aidc-ghost-policy")})
        res = await _tool("audit_get")(name="ghost")
        assert res["ok"] is False and res["error_code"] == "no_such_session"

    async def test_since_filter(self, monkeypatch):
        self._events(monkeypatch)
        res = await _tool("audit_get")(name="proj", since="2026-01-15T00:00:00Z")
        assert [e["trigger"] for e in res["data"]["events"]] == ["tld"]

    async def test_kind_filter(self, monkeypatch):
        self._events(monkeypatch)
        res = await _tool("audit_get")(name="proj", kind="tainted")
        assert [e["trigger"] for e in res["data"]["events"]] == ["blocklist"]

    async def test_keeps_the_newest_500(self, monkeypatch):
        many = b"".join(b'{"at":"2026-01-01T00:00:%02dZ","trigger":"t%d","outcome":"logged"}\n'
                        % (i % 60, i) for i in range(600))
        self._events(monkeypatch, many)
        res = await _tool("audit_get")(name="proj")
        assert res["data"]["count"] == 600 and res["data"]["cut"] is True
        assert len(res["data"]["events"]) == 500 and res["data"]["events"][-1]["trigger"] == "t599"


# --- taint_mark --------------------------------------------------------------

class TestTaintMark:
    def test_not_advertised(self):
        """Taint is the policy sidecar's finding about where a session went; an MCP
        client marking it is not a policy signal, so the tool is not offered."""
        assert "taint_mark" not in _offered()


# --- session_watch / session_unwatch -----------------------------------------

@pytest.fixture
def watch_stubs(monkeypatch):
    async def baseline(name, conversation_id):
        return None

    async def fake_watcher(*a, **k):
        await asyncio.Event().wait()  # live until the cleanup fixture cancels it
    monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "http://cb")
    monkeypatch.setattr(dlv, "_baseline_watermark", baseline)
    monkeypatch.setattr(dlv, "_run_transcript_watcher", fake_watcher)


class TestSessionWatch:
    async def test_requires_callback_url(self, monkeypatch):
        monkeypatch.setattr(orc, "orchestrator_callback_url", lambda: "")
        res = await _tool("session_watch")(name="proj", conversation_id="c1")
        assert res["ok"] is False and "callback_url" in res["error"]

    async def test_requires_conversation_id(self, watch_stubs):
        res = await _tool("session_watch")(name="proj", conversation_id=None)
        assert res["ok"] is False and "conversation_id" in res["error"]

    async def test_happy_registers_watcher(self, watch_stubs):
        res = await _tool("session_watch")(name="proj", conversation_id="c1")
        assert res["ok"] is True and res["data"]["status"] == "watching"
        assert "proj" in ss.session_watchers

    async def test_rewatch_keeps_the_new_watcher(self, watch_stubs):
        # Re-watching cancels the old task; its (identity-guarded) done-callback
        # must NOT then evict the replacement that now holds the slot.
        watch = _tool("session_watch")
        await watch(name="proj", conversation_id="c1")
        first = ss.session_watchers["proj"]
        await watch(name="proj", conversation_id="c1")
        second = ss.session_watchers["proj"]
        assert first is not second
        for _ in range(5):  # let the cancelled first task's callback run
            await asyncio.sleep(0)
        assert ss.session_watchers.get("proj") is second


class TestSessionUnwatch:
    async def test_stops_and_evicts_state(self, monkeypatch):

        async def _sleeper():
            await asyncio.sleep(100)

        task = asyncio.create_task(_sleeper())
        ss.session_watchers["proj"] = task
        ss.session_send_locks["proj"] = asyncio.Lock()
        ss.settle_state[("proj", "c1")] = (10, 1.0)
        ss.settle_state[("other", "c1")] = (20, 2.0)

        res = await _tool("session_unwatch")(name="proj")

        assert res["ok"] is True and res["data"]["status"] == "stopped"
        assert task.cancelled()
        assert "proj" not in ss.session_watchers
        assert "proj" in ss.session_send_locks  # lock PRESERVED (may be held live)
        assert ("proj", "c1") not in ss.settle_state
        assert ("other", "c1") in ss.settle_state  # only the named session evicted

    async def test_noop_when_not_watching(self, monkeypatch):
        res = await _tool("session_unwatch")(name="never-watched")
        assert res["ok"] is True and res["data"]["status"] == "stopped"


# --- _evict_session_state (unit) ---------------------------------------------

def test_evict_session_state_evicts_settle_scoped_and_keeps_locks():
    ss.session_send_locks["a"] = asyncio.Lock()
    ss.session_send_locks["b"] = asyncio.Lock()
    ss.settle_state[("a", "c1")] = (1, 1.0)
    ss.settle_state[("a", "c2")] = (2, 2.0)
    ss.settle_state[("b", "c1")] = (3, 3.0)

    ss.evict_session_state("a")

    # settle-state for session "a" is dropped (both conversations); "b" untouched.
    assert not any(k[0] == "a" for k in ss.settle_state)
    assert ("b", "c1") in ss.settle_state
    # send locks are NOT evicted (a live send may hold one) — both remain.
    assert "a" in ss.session_send_locks and "b" in ss.session_send_locks


# --- config parsing (unit) ----------------------------------------------------
#
# These parsers had NO direct coverage — every test monkeypatched
# _orchestrator_callback_url wholesale — which is how the inline-comment bug survived
# to production (2026-07-26). Exercise them against real config text instead.

class TestYamlScalar:
    def test_plain_value(self):
        assert orc._yaml_scalar(" https://m.example.com ") == "https://m.example.com"

    def test_strips_inline_comment(self):
        # The shipped config template documents every key with a trailing
        # comment, so this is the shape a user actually edits.
        raw = ' https://m.example.com    # base URL of your orchestrator'
        assert orc._yaml_scalar(raw) == "https://m.example.com"

    def test_strips_quotes(self):
        assert orc._yaml_scalar(' "https://m.example.com" ') == "https://m.example.com"

    def test_quoted_value_keeps_hash(self):
        # Inside quotes a "# " is content, not a comment.
        assert orc._yaml_scalar('"https://m.example.com/a#b c"') == "https://m.example.com/a#b c"

    def test_unquoted_hash_without_leading_space_is_not_a_comment(self):
        # YAML opens a comment only at line start or after whitespace.
        assert orc._yaml_scalar("https://m.example.com/a#b") == "https://m.example.com/a#b"

    def test_empty_placeholder(self):
        assert orc._yaml_scalar('""    # fill me in') == ""


def _write_cfg(monkeypatch, tmp_path, text):
    cfg = tmp_path / "config.yaml"
    cfg.write_text(text, encoding="utf-8")
    monkeypatch.setattr(orc, "_CONFIG_PATH", cfg)
    return cfg


class TestOrchestratorSendSpeaker:
    def test_off_without_the_key_or_the_file(self, monkeypatch, tmp_path):
        monkeypatch.setattr(orc, "_CONFIG_PATH", tmp_path / "absent.yaml")
        assert orc.orchestrator_send_speaker() is False
        _write_cfg(monkeypatch, tmp_path, "orchestrator:\n  callback_url: http://m\n")
        assert orc.orchestrator_send_speaker() is False

    def test_on_only_for_true(self, monkeypatch, tmp_path):
        _write_cfg(monkeypatch, tmp_path,
                   "orchestrator:\n  send_speaker: true    # after the orchestrator records human turns\n")
        assert orc.orchestrator_send_speaker() is True
        _write_cfg(monkeypatch, tmp_path, "orchestrator:\n  send_speaker: yes\n")
        assert orc.orchestrator_send_speaker() is False

    def test_a_key_under_another_section_does_not_count(self, monkeypatch, tmp_path):
        _write_cfg(monkeypatch, tmp_path,
                   "orchestrator:\n  callback_url: http://m\nmcp:\n  send_speaker: true\n")
        assert orc.orchestrator_send_speaker() is False


class TestOrchestratorCallbackUrl:
    def test_absent_orchestrator_section(self, monkeypatch, tmp_path):
        """The prod failure: config has only an mcp: section, so session_send
        can never open a webhook and every reply is dropped."""
        _write_cfg(monkeypatch, tmp_path, "mcp:\n  bind_address: 10.0.0.1\n  port: 7878\n")
        assert orc.orchestrator_callback_url() == ""

    def test_reads_value(self, monkeypatch, tmp_path):
        _write_cfg(monkeypatch, tmp_path,
                   "mcp:\n  port: 7878\norchestrator:\n  callback_url: https://m.example.com/\n")
        assert orc.orchestrator_callback_url() == "https://m.example.com"

    def test_ignores_inline_comment(self, monkeypatch, tmp_path):
        _write_cfg(monkeypatch, tmp_path,
                   'orchestrator:\n  callback_url: https://m.example.com   # your instance\n')
        assert orc.orchestrator_callback_url() == "https://m.example.com"

    def test_stops_at_next_top_level_key(self, monkeypatch, tmp_path):
        """A callback_url under a DIFFERENT top-level key must not be picked up."""
        _write_cfg(monkeypatch, tmp_path,
                   "orchestrator:\n  turn_settle_seconds: 2\nother:\n  callback_url: https://nope\n")
        assert orc.orchestrator_callback_url() == ""

    def test_missing_file(self, monkeypatch, tmp_path):
        monkeypatch.setattr(orc, "_CONFIG_PATH", tmp_path / "nope.yaml")
        assert orc.orchestrator_callback_url() == ""

    async def test_only_the_orchestrator_section_is_read_and_the_error_names_it(
            self, monkeypatch, tmp_path):
        """No fallback to any other section: a config whose settings sit under another
        name (as an older config's do) leaves callback_url unset, and the tool's error says
        which key to set."""
        for key in ("callback_url", "send_speaker", "turn_settle_seconds"):
            _write_cfg(monkeypatch, tmp_path, f"previous_name:\n  {key}: 5\n")
            assert orc._orchestrator_setting(key) is None
        _write_cfg(monkeypatch, tmp_path, "previous_name:\n  callback_url: https://old.example.com\n")
        res = await _tool("session_invoke_async")(name="proj", prompt="q", conversation_id="c1")
        assert res["ok"] is False
        assert "orchestrator.callback_url not set" in res["error"]
        _write_cfg(monkeypatch, tmp_path, "orchestrator:\n  callback_url: https://new.example.com\n")
        assert orc.orchestrator_callback_url() == "https://new.example.com"

    async def test_the_error_names_a_section_still_holding_callback_url(
            self, monkeypatch, tmp_path):
        """A config written before the rename: the error says which section holds the
        setting and to rename it, on every tool that needs the URL. Still not read."""
        _write_cfg(monkeypatch, tmp_path,
                   "mcp:\n  port: 7878\nprevious_name:  # old\n  # where results go\n"
                   "  callback_url: https://old.example.com\n  send_speaker: true\n")
        assert orc.orchestrator_callback_url() == ""
        assert orc._callback_url_misplaced() == "previous_name"
        res = await _tool("session_invoke_async")(name="proj", prompt="q", conversation_id="c1")
        assert res["ok"] is False and res["error_code"] == "not_configured"
        assert "orchestrator.callback_url not set" in res["error"]
        assert "`previous_name:`" in res["error"]
        assert "rename that section to `orchestrator:`" in res["error"]
        res = await _tool("session_watch")(name="proj", conversation_id="c1")
        assert "`previous_name:`" in res["error"]
        res = await _tool("session_resend")(name="proj", conversation_id="c1")
        assert (res["ok"], res["error_code"]) == (False, "not_configured")
        assert "`previous_name:`" in res["error"]
        assert "rename that section to `orchestrator:`" in res["error"]

    async def test_a_send_with_nowhere_to_deliver_names_the_section_to_rename(
            self, monkeypatch, tmp_path):
        """session_send still sends (ok, never an error a caller would retry), and its
        no-watch reason carries the same hint, so the caller can tell the person what to
        fix rather than only that replies will not come."""
        _write_cfg(monkeypatch, tmp_path, "previous_name:\n  callback_url: https://old.example.com\n")

        async def exists(name):
            return tn.SESSION_EXISTS, "instance-1"

        async def free(container, name, timeout):
            return ""

        async def pasted(container, text, window, **kw):
            return True

        async def nothing_saved(container, name):
            return None

        monkeypatch.setattr(tn, "session_instance", exists)
        monkeypatch.setattr(snd, "wait_until_free", free)
        monkeypatch.setattr(snd, "inject", pasted)
        monkeypatch.setattr(snd, "load_persisted_queue", nothing_saved)
        res = await _tool("session_send")(name="proj", prompt="hello", conversation_id="c1")
        assert res["ok"] is True and res["data"]["reply_goes"] == "nowhere"
        assert "orchestrator.callback_url not set" in res["data"]["delivery"]
        assert "`previous_name:`" in res["data"]["delivery"]
        assert "rename that section to `orchestrator:`" in res["data"]["delivery"]

    def test_a_key_without_a_space_after_the_colon_is_still_named(self, monkeypatch, tmp_path):
        """`callback_url:"x"` is the key, as the reader takes it under orchestrator:, and as
        the shell's aidc_callback_url_misplaced does (tests/unit/test-config-sources.sh)."""
        _write_cfg(monkeypatch, tmp_path, 'previous_name:\n  callback_url:"https://old.example.com"\n')
        assert orc._callback_url_misplaced() == "previous_name"
        _write_cfg(monkeypatch, tmp_path, 'orchestrator:\n  callback_url:"https://new.example.com"\n')
        assert orc.orchestrator_callback_url() == "https://new.example.com"

    def test_no_hint_when_no_section_holds_callback_url(self, monkeypatch, tmp_path):
        """Nothing misplaced (no file, an empty orchestrator section, another section's
        keys): the plain error, no rename hint."""
        monkeypatch.setattr(orc, "_CONFIG_PATH", tmp_path / "nope.yaml")
        assert orc.callback_url_unset() == orc.CALLBACK_URL_UNSET
        _write_cfg(monkeypatch, tmp_path, "mcp:\n  port: 7878\norchestrator:\n  callback_url: \"\"\n")
        assert orc._callback_url_misplaced() is None
        assert orc.callback_url_unset() == orc.CALLBACK_URL_UNSET


class TestTurnSettleSeconds:
    def test_default_when_absent(self, monkeypatch, tmp_path):
        _write_cfg(monkeypatch, tmp_path, "orchestrator:\n  callback_url: https://m\n")
        assert orc.orchestrator_turn_settle_seconds(default=4.0) == 4.0

    def test_reads_value_with_inline_comment(self, monkeypatch, tmp_path):
        # Pre-fix this parsed "2.5  # quiet window" -> ValueError -> silent
        # fallback to the default, so a configured value was ignored outright.
        _write_cfg(monkeypatch, tmp_path,
                   "orchestrator:\n  turn_settle_seconds: 2.5   # quiet window\n")
        assert orc.orchestrator_turn_settle_seconds(default=4.0) == 2.5

    def test_falls_back_on_garbage(self, monkeypatch, tmp_path):
        _write_cfg(monkeypatch, tmp_path, "orchestrator:\n  turn_settle_seconds: soon\n")
        assert orc.orchestrator_turn_settle_seconds(default=4.0) == 4.0


# --- _session_instance: a session is its network; only "not found" ends it ------

async def test_session_instance_exists_with_the_network_id(monkeypatch):
    _patch_async_proc(monkeypatch, FakeProc(stdout=b"572d0316d0a7\n", returncode=0))
    assert await tn.session_instance("proj") == (tn.SESSION_EXISTS, "572d0316d0a7")


async def test_session_instance_gone_when_the_network_is_not_found(monkeypatch):
    # Exact stderr measured from `docker inspect --type network` on Docker 29.8.
    _patch_async_proc(monkeypatch, FakeProc(
        stderr=b"Error response from daemon: network aidc-nosuch-net not found\n",
        returncode=1))
    assert await tn.session_instance("nosuch") == (tn.SESSION_GONE, "")


async def test_session_instance_not_gone_while_aidc_moves_its_network(monkeypatch, tmp_path):
    """aidc upgrade / aidc git start remake a Docker session's network on a new range and mark
    it first (scripts/lib/common.sh, aidc_mcp_moving_mark): the moment the network is missing
    then is not a kill, so nothing queued for the session is dropped. A stale mark (a move that
    failed) lapses, and missing means gone again."""
    monkeypatch.setattr(ss, "MOVING_DIR", tmp_path)
    def not_found():
        return FakeProc(stderr=b"Error response from daemon: network aidc-proj-net not found\n",
                        returncode=1)
    _patch_async_proc(monkeypatch, not_found())
    (tmp_path / "proj").write_text("2026-12-11T07:00:00Z\n")
    assert await tn.session_instance("proj") == (tn.SESSION_UNKNOWN, "")
    _patch_async_proc(monkeypatch, FakeProc(
        stderr=b"Error response from daemon: network aidc-other-net not found\n", returncode=1))
    assert await tn.session_instance("other") == (tn.SESSION_GONE, "")
    _patch_async_proc(monkeypatch, not_found())
    old = time.time() - tn.MOVING_FRESH_S - 5
    os.utime(tmp_path / "proj", (old, old))
    assert await tn.session_instance("proj") == (tn.SESSION_GONE, "")


async def test_session_instance_gone_on_other_not_found_wordings(monkeypatch):
    for stderr in (b"Error: No such network: aidc-x-net\n",
                   b"Error: no such object: aidc-x-net\n"):
        _patch_async_proc(monkeypatch, FakeProc(stderr=stderr, returncode=1))
        assert await tn.session_instance("x") == (tn.SESSION_GONE, "")


async def test_session_instance_gone_when_the_wording_differs_but_names_the_network(
        monkeypatch):
    _patch_async_proc(monkeypatch, FakeProc(
        stderr=b"Error: network \"aidc-proj-net\" not found\n", returncode=1))
    assert await tn.session_instance("proj") == (tn.SESSION_GONE, "")


async def test_a_not_found_about_something_else_is_not_a_gone_session(monkeypatch):
    _patch_async_proc(monkeypatch, FakeProc(
        stderr=b"context \"remote\" not found\n", returncode=1))
    assert await tn.session_instance("proj") == (tn.SESSION_UNKNOWN, "")


async def test_session_instance_unknown_on_any_other_docker_failure(monkeypatch):
    _patch_async_proc(monkeypatch, FakeProc(
        stderr=b"Cannot connect to the Docker daemon at unix:///var/run/docker.sock. "
               b"Is the docker daemon running?\n", returncode=1))
    assert await tn.session_instance("proj") == (tn.SESSION_UNKNOWN, "")


async def test_session_instance_reads_the_session_network(monkeypatch):
    calls = []

    async def fake_exec(*args, **kwargs):
        calls.append(args)
        return FakeProc(stdout=b"id\n", returncode=0)

    monkeypatch.setattr(asyncio, "create_subprocess_exec", fake_exec)
    await tn.session_instance("proj")
    # The network's aidc.instance label when set (a network aidc upgrade moved keeps the old
    # identity there), else its id.
    assert calls == [("docker", "inspect", "--type", "network", "--format",
                      '{{with index .Labels "aidc.instance"}}{{.}}{{else}}{{.Id}}{{end}}',
                      "aidc-proj-net")]


# --- error_code: every failure envelope says what kind of failure it is ----------

def test_every_error_envelope_carries_a_known_code():
    """A caller decides 'tell the person' from 'retry once' by the code, not the prose.
    `code` is a required keyword, so this pins the set and the envelope shape."""
    env = com.envelope_err("There is no session named 'x'", code="no_such_session")
    assert env == {"ok": False, "error": "There is no session named 'x'",
                   "error_code": "no_such_session"}
    import ast
    import inspect as _inspect
    import pkgutil

    import aidc_mcp.service as service
    import aidc_mcp.tearstools as tearstools
    from aidc_mcp import authz
    # Every module that builds envelopes: the authorizer, the tools and the whole service.
    modules = [authz] + [importlib.import_module(f"aidc_mcp.tearstools.{m.name}")
                         for m in pkgutil.iter_modules(tearstools.__path__)] + [
        importlib.import_module(f"aidc_mcp.service.{m.name}")
        for m in pkgutil.iter_modules(service.__path__)]
    used = set()
    for module in modules:
        for node in ast.walk(ast.parse(_inspect.getsource(module))):
            func = node.func if isinstance(node, ast.Call) else None
            called = getattr(func, "id", "") or getattr(func, "attr", "")
            if called == "envelope_err":
                where = f"{module.__name__} line {node.lineno}"
                kw = {k.arg: k.value for k in node.keywords}
                assert "code" in kw, f"envelope_err without code at {where}"
                assert isinstance(kw["code"], ast.Constant), f"non-literal code at {where}"
                used.add(kw["code"].value)
    assert used <= com.ERROR_CODES, used - com.ERROR_CODES
    assert {"no_such_session", "queue_full", "out_of_scope", "cli_failed"} <= used


def test_every_error_code_is_in_the_documented_table():
    """design 10 D6 is the table an orchestrator reads to decide what to do with a
    failure (project-state.yaml names it as the record for MCP-32), so a code that
    exists in the code and not in the table is a contract nobody can act on."""
    from pathlib import Path
    design = (Path(__file__).resolve().parents[2]
              / "docs" / "design-10-turn-state-and-sending.md").read_text(encoding="utf-8")
    missing = sorted(code for code in com.ERROR_CODES if f"`{code}`" not in design)
    assert not missing, f"error codes missing from design 10 D6: {missing}"


def test_the_codes_only_session_run_returned_are_retired():
    """2.0 offers no synchronous session_run, so nothing can return the codes only it
    returned; a client reading the set (TRS-05 registers each code) must not be told
    they can still come (owner ruling 2026-11-26)."""
    assert not com.ERROR_CODES & {"claude_not_running", "paste_failed", "turn_not_finished"}


def test_the_retryable_codes_are_d6s_retryable_column():
    """A failed call carries `retryable` (TRS-05), and a client may act on it, so the set
    is the documented one: design 10 D6's Retryable column, read from the table itself."""
    import re
    from pathlib import Path
    design = (Path(__file__).resolve().parents[2]
              / "docs" / "design-10-turn-state-and-sending.md").read_text(encoding="utf-8")
    d6 = design[design.index("### D6."):design.index("### D7.")]
    column = {}
    for row in d6.splitlines():
        cells = [c.strip() for c in row.strip().strip("|").split("|")]
        if len(cells) == 4 and cells[3] in ("yes", "no"):
            for code in re.findall(r"`([a-z_]+)`", cells[0]):
                column[code] = cells[3] == "yes"
    assert set(column) == set(com.ERROR_CODES), set(column) ^ set(com.ERROR_CODES)
    assert com.RETRYABLE_ERROR_CODES == {c for c, yes in column.items() if yes}
