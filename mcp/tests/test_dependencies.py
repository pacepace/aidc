"""TRS-02: the server runs on the MCP SDK 2.x only, and on one 3tears minor.

The 3tears family has no compatibility across minor versions, so two of its packages from
different minors (or, while aidc builds on an unreleased branch, from different commits) can
import fine and still disagree about a type or a protocol rule. These read what the lock
resolved, since that is what the image installs (`uv sync --frozen`)."""
import pathlib
import re
import tomllib

MCP_DIR = pathlib.Path(__file__).resolve().parent.parent


def _lock():
    return tomllib.loads((MCP_DIR / "uv.lock").read_text(encoding="utf-8"))


def _pyproject():
    return tomllib.loads((MCP_DIR / "pyproject.toml").read_text(encoding="utf-8"))


def _packages(lock):
    return {p["name"]: p for p in lock["package"]}


def _major_minor(version):
    major, minor = version.split(".")[:2]
    return int(major), int(minor)


def _git_rev(package):
    """The commit a git-sourced lock entry resolved to (the part after '#'), or None."""
    git = package.get("source", {}).get("git")
    return git.rsplit("#", 1)[1] if git and "#" in git else None


def _tears_packages(packages):
    return {n: p for n, p in packages.items() if n == "3tears" or n.startswith("3tears-")}


def test_the_lock_resolves_the_mcp_sdk_to_2_x():
    # a 1.x SDK has another server registration API; 3tears-mcp no longer supports it
    version = _packages(_lock())["mcp"]["version"]
    assert _major_minor(version)[0] == 2, f"mcp resolved to {version}, not 2.x"


def test_the_lock_holds_the_3tears_packages_local_mode_needs():
    names = set(_tears_packages(_packages(_lock())))
    assert {"3tears-mcp", "3tears-tool-contract", "3tears-tool-schema",
            "3tears-observe"} <= names


def test_every_3tears_package_in_the_lock_is_on_one_minor():
    tears = _tears_packages(_packages(_lock()))
    minors = {n: _major_minor(p["version"]) for n, p in tears.items()}
    assert len(set(minors.values())) == 1, f"3tears packages on different minors: {minors}"


def test_every_git_sourced_3tears_package_comes_from_one_commit():
    # one package from another commit would be the two-minors problem inside one minor
    tears = _tears_packages(_packages(_lock()))
    revs = {n: _git_rev(p) for n, p in tears.items() if _git_rev(p)}
    assert len(set(revs.values())) <= 1, f"3tears packages from different commits: {revs}"
    # a git-sourced package beside a registry one would mix the branch with a release
    if revs:
        assert set(revs) == set(tears), (
            f"some 3tears packages are not from the branch commit: {set(tears) - set(revs)}")


def test_every_3tears_dependency_is_pinned_to_one_minor_range():
    # `>=0.N,<0.N+1` for each: a re-lock cannot move one package to the next minor alone
    deps = [d for d in _pyproject()["project"]["dependencies"] if d.startswith("3tears")]
    assert deps
    ranges = set()
    for dep in deps:
        m = re.fullmatch(r"(3tears[\w-]*)(\[[\w,-]+\])?>=0\.(\d+),<0\.(\d+)", dep.replace(" ", ""))
        assert m, f"{dep!r} is not pinned as >=0.N,<0.N+1"
        assert int(m.group(4)) == int(m.group(3)) + 1, f"{dep!r} spans more than one minor"
        ranges.add(m.group(3))
    assert len(ranges) == 1, f"3tears dependencies pinned to different minors: {deps}"


def test_the_git_sources_name_one_full_commit():
    # a branch name or short sha would let the lock and a fresh resolve disagree
    sources = _pyproject()["tool"]["uv"]["sources"]
    revs = {n: s.get("rev") for n, s in sources.items() if n.startswith("3tears")}
    assert revs
    assert len(set(revs.values())) == 1, f"3tears sources on different revs: {revs}"
    assert all(rev and re.fullmatch(r"[0-9a-f]{40}", rev) for rev in revs.values()), revs


def test_the_mesh_extra_is_declared():
    # TRS-17: mesh mode's dependencies live behind an extra, so local mode stays light
    mesh = _pyproject()["project"]["optional-dependencies"]["mesh"]
    names = {re.match(r"[\w-]+", d).group(0) for d in mesh}
    assert {"3tears-agent-tools", "3tears-registry", "3tears-agent-audit"} <= names


def test_the_mesh_extra_is_pinned_to_the_same_minor_as_the_rest():
    deps = _pyproject()["project"]["optional-dependencies"]["mesh"]
    base = [d for d in _pyproject()["project"]["dependencies"] if d.startswith("3tears")]
    minor = {re.search(r">=0\.(\d+),<", d.replace(" ", "")).group(1) for d in [*deps, *base]}
    assert len(minor) == 1, f"the mesh extra is on another minor: {deps}"


def _resolved(lock, extras: frozenset[str]) -> set[str]:
    """Every package an install of aidc-mcp with `extras` resolves, read from the lock: its
    base dependencies, the extras named, and each dependency's own (with the extras each
    edge asks for), transitively."""
    packages = _packages(lock)
    seen: set[str] = set()
    todo: list[tuple[str, tuple[str, ...]]] = [("aidc-mcp", tuple(extras))]
    while todo:
        name, wanted = todo.pop()
        package = packages[name]
        key_new = name not in seen
        seen.add(name)
        edges = list(package.get("dependencies", [])) if key_new else []
        for extra in wanted:
            edges += package.get("optional-dependencies", {}).get(extra, [])
        for edge in edges:
            todo.append((edge["name"], tuple(edge.get("extra", ()))))
    return seen


_PLATFORM = {"nats-py", "psycopg", "psycopg2", "psycopg-binary", "3tears-agent-tools",
             "3tears-registry", "3tears-agent-audit"}


def _platform(names: set[str]) -> set[str]:
    return {n for n in names if n in _PLATFORM or n.startswith(("langgraph", "langchain"))}


def test_local_mode_resolves_none_of_the_platform():
    # TRS-17 (amended 2026-11-26): an install of local mode (no extra) needs no NATS client,
    # LangGraph or LangChain, and no Postgres driver but asyncpg, which 3tears core's SQLite
    # L3 raises the errors of (aidc's state store). Read from the lock's graph, since the
    # image installs the mesh extra too (design-13 Q3): a 3tears package that started pulling
    # one in would make every local install carry it.
    heavy = _platform(_resolved(_lock(), frozenset()))
    assert not heavy, f"local mode resolves platform packages: {sorted(heavy)}"


def test_the_mesh_extra_brings_the_platform_the_mesh_face_needs():
    # the guard above must be able to fail: the same walk with the extra finds them
    found = _resolved(_lock(), frozenset({"mesh"}))
    assert {"nats-py", "3tears-agent-tools", "3tears-registry", "3tears-agent-audit"} <= found


def test_the_state_store_comes_from_3tears_core_on_the_same_commit():
    # TRS-25: the SQLite L3 is 3tears core's, pinned like the rest of the family
    names = set(_packages(_lock()))
    assert {"3tears", "asyncpg", "sqlalchemy"} <= names


def test_the_one_image_carries_the_mesh_face():
    # design-13 Q3 (ruled 2026-12-01): one image, its faces chosen by configuration, so the
    # image installs the mesh extra from the lock and checks the mesh face imports
    dockerfile = (MCP_DIR / "Dockerfile").read_text(encoding="utf-8")
    sync = next(line for line in dockerfile.splitlines() if "uv sync" in line)
    assert "--frozen" in sync and "--no-dev" in sync and "--extra mesh" in sync
    assert "import aidc_mcp.mesh" in dockerfile
