"""repo_add (MCP-52): only a repository the user listed is added, and each refusal of
`aidc repo add` has a code of its own."""

from __future__ import annotations

import asyncio
import shutil
import time
from pathlib import Path

import pytest

from aidc_mcp import faces, scope, server
from aidc_mcp.service import adding
from aidc_mcp.service import common as com


@pytest.fixture
def cli(monkeypatch):
    """The CLI's answer, and what it was run with."""
    ran: list[list[str]] = []
    answer = {"exit": 0, "stdout": "[aidc] added octo/hello at /home/alice/hello", "stderr": ""}

    async def run(args, progress, phases, *, timeout):
        assert timeout == adding.ADD_TIMEOUT_S
        ran.append(args)
        for line in answer["stdout"].splitlines():
            for needle, phase in phases.items():
                if needle in line:
                    await progress(phase)
                    break
        return dict(answer)
    monkeypatch.setattr(com, "run_cli_streaming", run)
    monkeypatch.setenv(scope.REPO_ADD_ENV, "octo/hello acme/*")
    monkeypatch.delenv(scope.ENV, raising=False)
    return ran, answer


@pytest.mark.parametrize("listed", [None, "", "octo/hello acme/*"])
def test_offered_only_where_the_user_listed_repos(monkeypatch, listed):
    if listed is None:
        monkeypatch.delenv(scope.REPO_ADD_ENV, raising=False)
    else:
        monkeypatch.setenv(scope.REPO_ADD_ENV, listed)
    names = {t.name for t in server.Face().listing()}
    assert ("repo_add" in names) is bool(listed)
    assert "session_send" in names


@pytest.mark.parametrize("given", ["octo/hello", "https://github.com/octo/hello",
                                   "https://github.com/octo/hello.git", "octo/hello/"])
async def test_a_listed_repo_is_added(cli, given):
    ran, _ = cli
    phases = []

    async def progress(said):
        phases.append(said)
    result = await adding.add(given, progress=progress)
    assert result["ok"] is True and result["data"]["repo"] == "octo/hello"
    assert ran == [["repo", "add", "octo/hello"]]
    assert phases == ["added"]


@pytest.mark.parametrize(("given", "allowed"), [
    ("Octo/Hello", True), ("acme/anything", True), ("ACME/x", True),
    ("octo/hello2", False), ("octo/hell", False), ("acme-two/x", False), ("other/acme", False),
])
async def test_only_what_is_listed(cli, given, allowed):
    ran, _ = cli
    result = await adding.add(given)
    assert result["ok"] is allowed
    assert bool(ran) is allowed
    if not allowed:
        assert result["error_code"] == "repo_not_allowed"
        assert "mcp.repo_add" in result["error"]


@pytest.mark.parametrize("bad", ["", "octo", "octo/*", "acme/*", "acme/..", "acme/.", "--path/x",
                                 "acme/x y", "acme/x\n", "acme/x/y", "/home/alice/x",
                                 "http://github.com/acme/x", "https://gitlab.com/acme/x",
                                 "git@github.com:acme/x"])
async def test_what_is_no_github_repo_is_refused_before_anything_runs(cli, bad):
    ran, _ = cli
    result = await adding.add(bad)
    assert (result["ok"], result["error_code"]) == (False, "invalid_argument")
    assert ran == []


async def test_a_server_limited_to_named_sessions_adds_nothing(cli, monkeypatch):
    ran, _ = cli
    monkeypatch.setenv(scope.ENV, "proj")
    result = await adding.add("octo/hello")
    assert (result["error_code"], ran) == ("create_not_allowed", [])


@pytest.mark.parametrize(("said", "code"), [
    ("[aidc] refused: path_in_use\n[aidc] error: /home/alice/hello is not empty", "path_in_use"),
    ("[aidc] refused: encryption_required", "encryption_required"),
    ("[aidc] refused: repo_unreadable\n[aidc] error: could not clone", "repo_unreadable"),
    ("[aidc] refused: git_container_down\n[aidc] error: none", "git_container_down"),
    ("[aidc] error: the cluster did not answer", "cli_failed"),
    ("[aidc] refused: something_new", "cli_failed"),
    ("a clone that prints [aidc] refused: path_in_use in a line", "cli_failed"),
])
async def test_each_refusal_has_its_code(cli, said, code):
    _, answer = cli
    answer.update(exit=1, stdout=said)
    result = await adding.add("octo/hello")
    assert (result["ok"], result["error_code"]) == (False, code)
    if "error: " in said:
        assert "refused: " not in result["error"] and "error: " in result["error"]


def test_the_mesh_offers_it_too():
    assert "repo_add" not in faces.NOT_ON_THE_MESH


async def test_a_caller_that_goes_away_leaves_the_add_and_its_turn_to_finish(monkeypatch):
    monkeypatch.setenv(scope.REPO_ADD_ENV, "octo/*")
    monkeypatch.delenv(scope.ENV, raising=False)
    monkeypatch.setattr(adding, "_lock", asyncio.Lock())
    now: list[str] = []
    go = asyncio.Event()

    async def run(args, progress, phases, *, timeout):
        assert now == [], "two adds at once"
        now.append(args[-1])
        await go.wait()
        now.clear()
        return {"exit": 0, "stdout": "", "stderr": ""}
    monkeypatch.setattr(com, "run_cli_streaming", run)
    first = asyncio.create_task(adding.add("octo/one"))
    await asyncio.sleep(0)
    await asyncio.sleep(0)
    first.cancel()
    with pytest.raises(asyncio.CancelledError):
        await first
    waited = []

    async def progress(said):
        waited.append(said)
    second = asyncio.create_task(adding.add("octo/two", progress=progress))
    await asyncio.sleep(0.05)
    assert now == ["octo/one"] and waited == ["waiting: another repository is being added"]
    go.set()
    assert (await second)["ok"] is True


async def test_a_cli_that_hangs_is_stopped_with_what_it_started_and_may_clean_up(
        monkeypatch, tmp_path):
    cli = tmp_path / "aidc"
    cli.write_text("#!/bin/bash\ntrap 'echo cleaned; exit 130' TERM\necho begun\nsleep 60\n")
    cli.chmod(0o755)
    monkeypatch.setattr(com, "AIDC", str(cli))

    async def progress(_):
        return None
    began = time.monotonic()
    result = await com.run_cli_streaming(["x"], progress, {}, timeout=1.0)
    assert time.monotonic() - began < 15
    assert result["exit"] == -1
    assert "begun" in result["stdout"] and "stopped: not finished after 1s" in result["stdout"]


@pytest.mark.parametrize(("kind", "ran"), [("kubernetes", "k8s"), ("docker", "docker")])
async def test_the_real_cli_adds_on_this_servers_backend_with_no_config_to_name_it(
        monkeypatch, tmp_path, kind, ran):
    """A cluster's server has no config file under HOME, so the CLI on its own takes Docker."""
    scripts = tmp_path / "aidc" / "scripts"
    root = Path(__file__).parents[2]
    shutil.copytree(root / "scripts", scripts)
    shutil.copy(root / "VERSION", tmp_path / "aidc")
    for where in ("k8s", "docker"):
        (scripts / where / "repo-add.sh").write_text(f'echo "ran {where} $*"\n')
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("AIDC_MCP_BACKEND", kind)
    monkeypatch.setenv(scope.REPO_ADD_ENV, "octo/hello")
    monkeypatch.delenv(scope.ENV, raising=False)
    monkeypatch.setattr(com, "AIDC", str(scripts / "aidc"))
    result = await adding.add("octo/hello")
    assert (result["ok"], result["data"]["log"]) == (True, f"ran {ran} octo/hello")
