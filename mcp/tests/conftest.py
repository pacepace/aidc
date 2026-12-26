import asyncio
import os
import sys

import pytest

from aidc_mcp import headless, session_facts
from aidc_mcp import transcript as ts
from aidc_mcp.service import state as ss
from aidc_mcp.service import turns as tn


def _gnu_tools_first_on_macos():
    """The commands the server runs in a session's container are written for a GNU userland
    (stat -c, find -printf), and the tests run them on this machine in the container's place.
    On macOS, Homebrew's GNU tools go first on PATH for the run, as tests/run-unit.sh does for
    the shell suites; without them those tests fail as they did before."""
    if sys.platform != "darwin":
        return
    for prefix in ("/opt/homebrew", "/usr/local"):
        dirs = [
            f"{prefix}/opt/{pkg}/libexec/gnubin"
            for pkg in ("coreutils", "gnu-sed", "gnu-tar", "grep", "findutils", "gawk")
        ]
        found = [d for d in dirs if os.path.isdir(d)]
        if found:
            os.environ["PATH"] = os.pathsep.join([*found, os.environ.get("PATH", "")])
            return
    print(
        "aidc tests: no Homebrew GNU tools found (brew install coreutils findutils); "
        "tests that run the container's commands here will fail",
        file=sys.stderr,
    )


_gnu_tools_first_on_macos()


async def no_backend(*args, timeout=20.0):
    """What docker says about a session that has nothing to tell: no taint flag, no
    events, no audit mount, no dev container. A test that needs a fact patches
    session_facts.run_backend itself."""
    return session_facts.BackendResult(1, b"", b"cat: No such file or directory")


@pytest.fixture(autouse=True)
def _no_real_docker_for_facts(monkeypatch):
    """session_facts asks docker for a session's taint, audit dir and repository on
    most calls. No test reaches a real docker through it."""
    monkeypatch.setattr(session_facts, "run_backend", no_backend)


async def no_headless_processes(container):
    """What a session's container shows when no headless claude runs in it."""
    return []


@pytest.fixture(autouse=True)
def _no_real_docker_for_headless(monkeypatch):
    """session_status, session_invoke and the invoke guard look for `claude --print`
    processes in the container. No test reaches a real docker through it, and none
    sees another test's runs."""
    monkeypatch.setattr(headless, "container_runs", no_headless_processes)

    async def not_paused(container):
        return ""
    monkeypatch.setattr(headless, "paused_why", not_paused)
    headless._runs.clear()
    ss.invokes_in_flight.clear()
    yield
    headless._runs.clear()
    ss.invokes_in_flight.clear()


@pytest.fixture(autouse=True)
def _sessions_run_aidcs_hooks(request, monkeypatch):
    """Every session a test makes is a 2.0 session: its Claude runs aidc's hooks (MCP-46).
    A test of a session from before them patches tmux.hooks_installed itself; a test of the
    probe itself is marked `real_hooks_probe`."""
    from aidc_mcp.service import tmux
    if request.node.get_closest_marker("real_hooks_probe"):
        return

    async def installed(container):
        return True
    monkeypatch.setattr(tmux, "hooks_installed", installed)


@pytest.fixture(autouse=True)
def _no_limit_menu_recovery(request, monkeypatch):
    """The usage-limit menu's recovery runs in the background and reads the session's screen
    and account files through the backend: no test starts it by accident (a drainer that
    meets the menu, a watcher that delivers a limit refusal). A test of the recovery itself is
    marked `real_limit_recovery` and stubs every exec it makes."""
    from aidc_mcp.service import sending
    if request.node.get_closest_marker("real_limit_recovery"):
        return
    monkeypatch.setattr(sending, "start_limit_recovery", lambda container, name: None)


@pytest.fixture
def idle_session(monkeypatch):
    """A session whose coding agent is not running: _session_state without docker."""
    async def state(container, name):
        return tn.SessionState(False, None, tn.TURN_IDLE, "claude_not_running")
    monkeypatch.setattr(tn, "session_state", state)


@pytest.fixture(autouse=True)
def _docker_server_and_no_cluster(tmp_path_factory, monkeypatch):
    """Every test serves the Docker backend unless it says otherwise (the server's own
    environment must not choose it), and no test can reach a real cluster or Docker: a
    `kubectl` and a `docker` that only fail come first on PATH, so a path a test forgot to
    stub fails loudly instead of talking to the developer's cluster or daemon (learnings
    core.md, "Tests and the real host")."""
    from aidc_mcp import backend
    monkeypatch.delenv(backend.KIND_ENV, raising=False)
    monkeypatch.delenv(backend.NAMESPACE_ENV, raising=False)
    stub_dir = tmp_path_factory.mktemp("no-cluster")
    for tool, what in (("kubectl", "a cluster"), ("docker", "a Docker daemon")):
        stub = stub_dir / tool
        stub.write_text(f"#!/bin/sh\necho '{tool} stub: no test reaches {what}' >&2\nexit 99\n")
        stub.chmod(0o755)
    monkeypatch.setenv("PATH", f"{stub_dir}:{os.environ.get('PATH', '')}")
    monkeypatch.setenv("KUBECONFIG", str(stub_dir / "no-kubeconfig"))


@pytest.fixture(autouse=True)
def _no_operator_config(tmp_path, monkeypatch):
    """session_create reads the backend from $HOME/.config/aidc/config.yaml, as the CLI
    does. No test reads the developer's own config: a `backend: kubernetes` there would
    change every create a test makes."""
    home = tmp_path / "operator-home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))


@pytest.fixture(autouse=True)
def _isolate_audit_log(tmp_path, monkeypatch):
    """Redirect the MCP audit log to a temp file so tests exercise real
    log_event() without touching /var/log/aidc-mcp (unwritable in CI/dev).
    log_event reads the module global at call time, so patching it here works."""
    monkeypatch.setattr("aidc_mcp.audit._AUDIT_PATH", tmp_path / "access.log")
    # Same for the watcher-state dir, which the send-queue dead-letter writer
    # resolves at call time.
    monkeypatch.setattr(ss, "WATCHER_STATE_DIR", tmp_path / "watcher-state")
    yield
    # each test's state stores are its own: closed when it ends, so their file locks go
    from aidc_mcp import store
    store.close_all(within=[tmp_path])


@pytest.fixture(autouse=True)
async def clean_session_watchers():
    """Reset all per-session module state between tests so nothing leaks across
    them: watcher tasks, pending-send queues and their drainers, transcript settle
    state and send locks."""
    def _reset():
        ss.session_watchers.clear()
        ss.pending_sends.clear()
        ss.pending_drainers.clear()
        ss.settle_state.clear()
        ss.session_send_locks.clear()
        ss.git_answer_locks.clear()
        ss.git_answers_claimed.clear()
        ss.sent_awaiting_echo.clear()
        ss.hook_events_read.clear()
        ss.hook_turn_event.clear()
        ss.hooks_installed.clear()
        ss.unanswered_polls.clear()
        ss.reported_interrupts.clear()
        ss.last_free_verdict.clear()
        ss.last_screen_raw.clear()
        ss.unsubmitted_paste.clear()
        ss.waiting_notice_shown.clear()
        ss.drainer_failures.clear()
        ss.queue_loaded.clear()
        ss.session_instances.clear()
        ss.limit_recoveries.clear()
        ss.limit_refusals_handled.clear()
        ss.limit_esc_sent.clear()
        ts._parsed.clear()
        ts._newest_ts.clear()

    _reset()
    yield
    for task in [*ss.session_watchers.values(), *ss.pending_drainers.values(),
                 *ss.limit_recoveries.values()]:
        task.cancel()
        try:
            await asyncio.gather(task, return_exceptions=True)
        except Exception:
            pass
    _reset()
