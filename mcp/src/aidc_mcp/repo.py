"""Read-only looks at a session's repository: status, diff, log, branches, files.

The repository is the session's, and so is everything in it that git would run:
`core.fsmonitor`, a pager, an external diff driver, a textconv filter. Run on the
host or in this server's container, `git status` on that repo runs the session's
code with this server's reach. So every command here runs INSIDE the session's dev
container, as its own user, with fixed argument lists:

- `-c core.fsmonitor=false -c core.pager=cat --no-pager`, and `--no-ext-diff
  --no-textconv` wherever a diff can be produced;
- `--end-of-options` before every ref: a ref of `--output=/somewhere` would
  otherwise be read as an option and write a file;
- a pattern only as the value of `-e`, and every path after `--`, with
  `--literal-pathspecs` so no path is read as pathspec magic;
- `timeout` inside the container (killing `docker exec` on this side does not stop
  the process inside it) and a client-side timeout as well;
- a byte cap on what is read back: past it the process is stopped and the result
  says it was cut.

A session this server ended (session_end, MCP-48) has no container left. Its repository is
still where it was, so an `EndedRepo` is read through the user's git container, by commit and
never from a working tree, with git run as that container runs it on every repo a session could
write: none of the repo's own settings can make it run anything (gitctl/git-read.sh).

Paths are relative to the repository or absolute inside it; one that leaves it is
refused before anything runs. What comes back is the repository's text, not
instructions.
"""

from __future__ import annotations

import asyncio
import base64
import fnmatch
import posixpath
import re
from dataclasses import dataclass
from typing import Any

from aidc_mcp import backend

# Bytes read back before the process is stopped.
DIFF_CAP = 200_000
READ_CAP = 64_000
# Seconds a git command may run inside the container.
GIT_TIMEOUT_S = 30
# file_get's window: the default, and the most one call returns.
FILE_DEFAULT_LIMIT = 100_000
FILE_MAX_LIMIT = 200_000

_GIT = ["git", "-c", "core.fsmonitor=false", "-c", "core.pager=cat", "--no-pager",
        "--literal-pathspecs"]
_DIFF_SAFE = ["--no-ext-diff", "--no-textconv", "--no-color"]

_STDERR_CAP = 8_000


class RepoRefusal(Exception):
    """A call that cannot run as asked; `code` is one of the server's error codes."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code


@dataclass(frozen=True)
class Ran:
    returncode: int
    stdout: bytes
    stderr: str
    #: stdout went past the cap and the process was stopped
    cut: bool


#: the git container's reader of a repo by commit (gitctl/Dockerfile puts it there)
GIT_READ = "/opt/aidc/lib/gitctl/git-read.sh"


class EndedRepo(str):
    """The repository of a session that has ended: its path, as every function here takes it,
    with what reading it by commit needs."""

    git_dir: str
    #: the branch it was on, or None (detached)
    branch: str | None
    #: what stands for HEAD: that branch, or the commit
    rev: str

    def __new__(cls, repo: str, git_dir: str, branch: str | None, commit: str) -> EndedRepo:
        self = super().__new__(cls, repo)
        self.git_dir = git_dir
        self.branch = branch
        self.rev = f"refs/heads/{branch}" if branch else commit
        return self


def in_git_container(git_dir: str, args: list[str]) -> tuple[list[str], str | None]:
    """The argv that reads the repo at `git_dir` in the user's git container, as its agent
    (which holds no login). Replaced in tests, as `in_session` is."""
    return (backend.exec_argv(
        backend.target(backend.GIT_SESSION),
        ["timeout", "-k", "5", str(GIT_TIMEOUT_S), GIT_READ, git_dir, *args],
        user=backend.GIT_USER), None)


def in_session(name: str, repo: str, inner: list[str]) -> tuple[list[str], str | None]:
    """The argv that runs `inner` in the session's dev container, in its repository, as
    its user, under `timeout`; and the local working dir (None: the container's).
    The seam tests replace to run `inner` against a repository on this machine."""
    return (backend.exec_argv(
        backend.target(name), ["timeout", "-k", "5", str(GIT_TIMEOUT_S), *inner],
        user="vscode", workdir=repo,
        env={"GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_PAGER": "cat"},
    ), None)


async def run_capped(argv: list[str], *, cwd: str | None, cap: int,
                     timeout: float = GIT_TIMEOUT_S + 10) -> Ran:
    """Run argv, keeping at most `cap` bytes of stdout. Past the cap the process is
    killed and `cut` is set; past `timeout` it is killed and RepoRefusal(timeout)."""
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv, cwd=cwd, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    except OSError as exc:
        return Ran(-1, b"", str(exc), False)
    assert proc.stdout is not None and proc.stderr is not None
    stdout, stderr = proc.stdout, proc.stderr
    out = bytearray()
    err = bytearray()
    cut = False

    async def read_out() -> None:
        nonlocal cut
        while True:
            chunk = await stdout.read(65536)
            if not chunk:
                return
            room = cap - len(out)
            if len(chunk) > room:
                out.extend(chunk[:room])
                cut = True
                proc.kill()
                return
            out.extend(chunk)

    async def read_err() -> None:
        while True:
            chunk = await stderr.read(65536)
            if not chunk:
                return
            if len(err) < _STDERR_CAP:
                err.extend(chunk[: _STDERR_CAP - len(err)])

    try:
        await asyncio.wait_for(asyncio.gather(read_out(), read_err()), timeout=timeout)
        rc = await asyncio.wait_for(proc.wait(), timeout=10)
    except TimeoutError:
        proc.kill()
        await proc.wait()
        raise RepoRefusal(
            "timeout", f"the command ran past {timeout:.0f}s and was stopped") from None
    return Ran(rc, bytes(out), err.decode("utf-8", errors="replace").strip(), cut)


def inside(repo: str, path: str) -> str:
    """`path` as a path relative to `repo` ("" for the repo itself), or RepoRefusal
    (outside_repo) when it leaves it. Lexical: git does not follow a symlink out of
    the work tree, and file_get resolves its own path inside the container."""
    if not path or not path.strip():
        return ""
    root = posixpath.normpath(repo)
    full = posixpath.normpath(path if path.startswith("/") else posixpath.join(root, path))
    if full == root:
        return ""
    if not full.startswith(root.rstrip("/") + "/"):
        raise RepoRefusal("outside_repo",
                          f"'{path}' is outside the session's repository ({root})")
    return full[len(root.rstrip("/")) + 1:]


async def _git(name: str, repo: str, args: list[str], *, cap: int = READ_CAP) -> Ran:
    if not isinstance(repo, EndedRepo):
        argv, cwd = in_session(name, repo, [*_GIT, *args])
        return await run_capped(argv, cwd=cwd, cap=cap)
    argv, cwd = in_git_container(repo.git_dir, args)
    ran = await run_capped(argv, cwd=cwd, cap=cap)
    said = _said(ran)
    # git-read's own refusal (10), no such program (an older git image), or an exec that never
    # reached the container (1 with words; git grep's "no match" is 1 without any)
    if not ran.cut and (ran.returncode in (-1, 10, 125, 126, 127)
                        or (ran.returncode == 1 and said and "fatal:" not in said)):
        raise RepoRefusal("branches_unreadable", _unreadable(repo, said))
    return ran


def _said(ran: Ran) -> str:
    """What the command wrote on stderr, without kubectl's own line about its exit code."""
    return "\n".join(line for line in ran.stderr.splitlines()
                     if not line.startswith("command terminated with exit code"))


def _unreadable(repo: EndedRepo, said: str) -> str:
    added = "" if backend.is_kubernetes(backend.kind()) else \
        f" and the repo must be one it was given (aidc repo add {repo})"
    why = said.splitlines()[-1][:300] if said else "no answer"
    return (f"the session has ended, and its repository is read through the user's git "
            f"container, which could not read it: {why}. "
            f"The branches are still in {repo}. The git container must be running, from this "
            f"version's image (aidc git start){added}.")


def _rev(repo: str, ref: str) -> str:
    """`ref` with HEAD (or an end of a range left out) read as the ended session's branch: the
    repo's own HEAD is no longer that session's."""
    if not isinstance(repo, EndedRepo):
        return ref
    parts = re.split(r"(\.\.\.?)", ref, maxsplit=1)
    parts[::2] = [re.sub(r"^(?:HEAD|@)(?=$|[~^])|^$", lambda _: repo.rev, p, count=1)
                  for p in parts[::2]]
    return "".join(parts)


async def commit_of(name: str, repo: str, ref: str) -> str:
    """The commit `ref` names, or RepoRefusal. Its id is what the command that reads it is
    given, so a ref is never read as an option there."""
    if not ref.startswith("-"):
        ran = await _git(name, repo, ["rev-parse", "--verify", "-q", _rev(repo, ref) + "^{commit}"])
        if ran.returncode == 124:
            raise _failed(ran, "git rev-parse")
        sha = _text(ran.stdout).strip()
        if ran.returncode == 0 and sha:
            return sha
    raise RepoRefusal("not_found", f"there is no branch or commit '{ref}' in the session's "
                                   "repository")


def _failed(ran: Ran, what: str) -> RepoRefusal:
    said = _said(ran).splitlines()[-1] if _said(ran) else f"exit {ran.returncode}"
    if ran.returncode == 124:
        return RepoRefusal("timeout", f"{what} ran past {GIT_TIMEOUT_S}s and was stopped")
    return RepoRefusal("command_failed", f"{what} failed: {said[:300]}")


def _text(data: bytes) -> str:
    return data.decode("utf-8", errors="replace")


# ---- status -------------------------------------------------------------------

async def status(name: str, repo: str) -> dict[str, Any]:
    """Branch, upstream, ahead/behind and every changed path."""
    if isinstance(repo, EndedRepo):
        return await _ended_status(name, repo)
    ran = await _git(name, repo, ["status", "--porcelain=v2", "--branch", "-z"])
    if ran.returncode != 0 and not ran.cut:
        raise _failed(ran, "git status")
    fields = _text(ran.stdout).split("\0")
    out: dict[str, Any] = {"repo": repo, "branch": None, "head": None, "upstream": None,
                           "ahead": 0, "behind": 0, "changes": [], "cut": ran.cut}
    skip = False
    for rec in fields:
        if skip:
            skip = False
            continue
        if not rec:
            continue
        if rec.startswith("# branch.oid "):
            oid = rec.split(" ", 2)[2]
            out["head"] = None if oid == "(initial)" else oid[:12]
        elif rec.startswith("# branch.head "):
            head = rec.split(" ", 2)[2]
            out["branch"] = None if head == "(detached)" else head
        elif rec.startswith("# branch.upstream "):
            out["upstream"] = rec.split(" ", 2)[2]
        elif rec.startswith("# branch.ab "):
            parts = rec.split(" ")
            out["ahead"], out["behind"] = int(parts[2]), -int(parts[3])
        elif rec[0] in "12u":
            # "1 XY sub mH mI mW hH hI path"; "2 ... X<score> path" then the old path;
            # "u XY sub m1 m2 m3 mW h1 h2 h3 path"
            n = {"1": 8, "2": 9, "u": 10}[rec[0]]
            parts = rec.split(" ", n)
            out["changes"].append({"path": parts[-1], "status": parts[1]})
            skip = rec[0] == "2"
        elif rec[0] == "?":
            out["changes"].append({"path": rec[2:], "status": "untracked"})
    return out


async def _ended_status(name: str, repo: EndedRepo) -> dict[str, Any]:
    """The same fields for an ended session's branch: it has no working tree, so no changes."""
    out: dict[str, Any] = {"repo": repo, "branch": repo.branch,
                           "head": (await commit_of(name, repo, "HEAD"))[:12], "upstream": None,
                           "ahead": 0, "behind": 0, "changes": [], "cut": False}
    if repo.branch:
        ran = await _git(name, repo, [
            "for-each-ref", "--format=%(upstream:short)%1f%(upstream:track,nobracket)", repo.rev])
        if ran.returncode != 0:
            raise _failed(ran, "git for-each-ref")
        upstream, _, track = _text(ran.stdout).strip("\n").partition("\x1f")
        out["upstream"] = upstream or None
        for way, n in re.findall(r"(ahead|behind) (\d+)", track):
            out[way] = int(n)
    return out


# ---- diff ---------------------------------------------------------------------

async def diff(name: str, repo: str, *, ref: str = "", path: str = "",
               staged: bool = False) -> dict[str, Any]:
    """The working tree's diff (or the index's, or against a ref), capped."""
    rel = inside(repo, path)
    args = ["diff", *_DIFF_SAFE]
    if isinstance(repo, EndedRepo) and (staged or not ref):
        raise RepoRefusal("invalid_argument",
                          "the session has ended, so there is no working tree to diff: name a "
                          "ref (a branch or commit to compare its branch with, or a range)")
    if staged:
        args.append("--cached")
    if ref:
        args += ["--end-of-options", _rev(repo, ref)]
        if isinstance(repo, EndedRepo) and ".." not in ref:
            args.append(repo.rev)
    args += ["--", *([rel] if rel else [])]
    ran = await _git(name, repo, args, cap=DIFF_CAP)
    if ran.returncode != 0 and not ran.cut:
        raise _failed(ran, "git diff")
    return {"repo": repo, "ref": ref, "path": rel, "staged": staged,
            "diff": _text(ran.stdout), "bytes": len(ran.stdout), "cut": ran.cut}


# ---- log ----------------------------------------------------------------------

async def log(name: str, repo: str, *, ref: str = "", path: str = "",
              limit: int = 20) -> dict[str, Any]:
    """The newest commits, newest first: commit, author, date, subject."""
    if not 1 <= limit <= 100:
        raise RepoRefusal("invalid_argument", "limit must be between 1 and 100")
    rel = inside(repo, path)
    args = ["log", *_DIFF_SAFE, "-n", str(limit), "--format=%H%x1f%an%x1f%aI%x1f%s%x1e"]
    if ref or isinstance(repo, EndedRepo):
        args += ["--end-of-options", _rev(repo, ref)]
    args += ["--", *([rel] if rel else [])]
    ran = await _git(name, repo, args)
    if ran.returncode != 0 and not ran.cut:
        raise _failed(ran, "git log")
    commits = []
    for rec in _text(ran.stdout).split("\x1e"):
        parts = rec.strip("\n").split("\x1f")
        if len(parts) == 4:
            commits.append(dict(zip(("commit", "author", "date", "subject"), parts, strict=True)))
    return {"repo": repo, "ref": ref, "path": rel, "commits": commits, "cut": ran.cut}


# ---- branches -----------------------------------------------------------------

async def branches(name: str, repo: str) -> dict[str, Any]:
    """Local and remote branches with their newest commit; the current branch."""
    fmt = ("--format=%(refname)%1f%(objectname:short)%1f%(committerdate:iso-strict)"
           "%1f%(subject)%1f%(upstream:short)%1e")
    ran = await _git(name, repo, ["for-each-ref", fmt, "refs/heads", "refs/remotes"])
    if ran.returncode != 0 and not ran.cut:
        raise _failed(ran, "git for-each-ref")
    local, remote = [], []
    for rec in _text(ran.stdout).split("\x1e"):
        parts = rec.strip("\n").split("\x1f")
        if len(parts) != 5:
            continue
        ref, commit, date, subject, upstream = parts
        if ref.startswith("refs/heads/"):
            local.append({"name": ref[len("refs/heads/"):], "commit": commit, "date": date,
                          "subject": subject, "upstream": upstream or None})
        elif ref.startswith("refs/remotes/") and not ref.endswith("/HEAD"):
            remote.append({"name": ref[len("refs/remotes/"):], "commit": commit,
                           "date": date, "subject": subject})
    return {"repo": repo, "current": await current_branch(name, repo),
            "branches": local, "remotes": remote, "cut": ran.cut}


async def current_branch(name: str, repo: str) -> str | None:
    """The checked-out branch, or None when detached or unknown."""
    if isinstance(repo, EndedRepo):
        return repo.branch
    ran = await _git(name, repo, ["symbolic-ref", "-q", "--short", "HEAD"])
    branch = _text(ran.stdout).strip()
    return branch if ran.returncode == 0 and branch else None


async def head(name: str, repo: str) -> str | None:
    """The short id of HEAD, or None."""
    ran = await _git(name, repo, ["rev-parse", "--short=12", "--verify", "-q", "HEAD"])
    sha = _text(ran.stdout).strip()
    return sha if ran.returncode == 0 and sha else None


# ---- what a session leaves behind (session_end) ----------------------------------

# Prints the repo's git dir and, for each branch with commits on no branch of origin, how many
# and its newest. Run in the session with the git command to use as its arguments. 20: not in a
# repository, or git would not say; 21: its branches could not be read.
_UNPUSHED_SCRIPT = r"""
common=$("$@" rev-parse --path-format=absolute --git-common-dir) || exit 20
printf '%s\036' "$common"
refs=$("$@" for-each-ref --format='%(refname)' refs/heads) || exit 21
printf '%s\n' "$refs" | while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    n=$("$@" rev-list --count "$ref" --not --remotes=origin) || exit 21
    if [ "$n" -gt 0 ]; then
        fmt="%(refname)%1f$n%1f%(objectname)%1f%(contents:subject)%1e"
        "$@" for-each-ref --format="$fmt" "$ref" || exit 21
    fi
done
"""


async def unpushed(name: str, repo: str) -> tuple[str, list[dict[str, Any]]] | None:
    """The git dir of the repository `repo` is in, and its branches with commits that are on no
    branch of origin, as last fetched; None when `repo` is in no repository."""
    argv, cwd = in_session(name, repo, ["sh", "-c", _UNPUSHED_SCRIPT, "sh", *_GIT])
    ran = await run_capped(argv, cwd=cwd, cap=DIFF_CAP)
    if ran.returncode == 20 and "not a git repository" in ran.stderr:
        return None
    if ran.returncode != 0 or ran.cut:
        raise _failed(ran, "listing the branches")
    git_dir, *recs = _text(ran.stdout).split("\x1e")
    out = []
    for rec in recs:
        parts = rec.strip("\n").split("\x1f")
        if len(parts) == 4:
            out.append({"name": parts[0][len("refs/heads/"):], "commits": int(parts[1]),
                        "commit": parts[2], "subject": parts[3]})
    return git_dir, out


async def worktrees(name: str, repo: str) -> list[str]:
    """The folders of the repository's working trees that are there, the main one included."""
    ran = await _git(name, repo, ["worktree", "list", "--porcelain"], cap=DIFF_CAP)
    if ran.returncode != 0 or ran.cut:
        raise _failed(ran, "git worktree list")
    found = []
    for rec in _text(ran.stdout).split("\n\n"):
        lines = rec.splitlines()
        if lines and lines[0].startswith("worktree ") and not any(
                ln == "bare" or ln.split(" ")[0] == "prunable" for ln in lines):
            found.append(lines[0][len("worktree "):])
    return found


async def top_of(name: str, folder: str) -> str | None:
    """The working tree `folder` is in, or None: in none, or not there any more."""
    argv, cwd = in_session(name, "/", [*_GIT, "-C", folder, "rev-parse", "--show-toplevel"])
    ran = await run_capped(argv, cwd=cwd, cap=READ_CAP)
    if ran.returncode == 0:
        return _text(ran.stdout).rstrip("\n") or None
    if ran.returncode == 128 and ("not a git repository" in ran.stderr
                                  or "cannot change to" in ran.stderr
                                  or "must be run in a work tree" in ran.stderr):
        return None
    raise _failed(ran, "git rev-parse")


async def uncommitted(name: str, tree: str, others: list[str]) -> list[str]:
    """The paths changed and not committed in the working tree `tree`. The working trees in
    `others` that lie inside it are not its own, and git shows each as one untracked folder."""
    ran = await _git(name, tree, ["status", "--porcelain", "-z", "--untracked-files=all"])
    if ran.returncode != 0 and not ran.cut:
        raise _failed(ran, f"git status in {tree}")
    out = []
    recs = iter(_text(ran.stdout).split("\0"))
    for rec in recs:
        if len(rec) < 4:
            continue
        if rec[0] in "RC":
            next(recs, None)   # the name it had
        path = rec[3:]
        if not (rec.startswith("??")
                and posixpath.join(tree, path.rstrip("/")) in others):
            out.append(path)
    return out


# ---- files --------------------------------------------------------------------

def _at(repo: str, ref: str) -> str:
    """The ref to read files at, or "" for the working tree, which an ended session has not."""
    return ref or ((repo.branch or repo.rev) if isinstance(repo, EndedRepo) else "")


async def list_files(name: str, repo: str, *, path: str = "", pattern: str = "",
                     limit: int = 500, ref: str = "") -> dict[str, Any]:
    """Tracked and untracked (not ignored) files under `path`, matching a glob; with `ref`,
    the files in that commit."""
    if not 1 <= limit <= 5000:
        raise RepoRefusal("invalid_argument", "limit must be between 1 and 5000")
    rel = inside(repo, path)
    ref = _at(repo, ref)
    if ref:
        ran = await _git(name, repo, ["ls-tree", "-r", "-z", "--name-only",
                                      await commit_of(name, repo, ref),
                                      "--", *([rel] if rel else [])])
    else:
        ran = await _git(name, repo, ["ls-files", "-z", "--cached", "--others",
                                      "--exclude-standard", "--", *([rel] if rel else [])])
    if ran.returncode != 0 and not ran.cut:
        raise _failed(ran, "listing the files")
    names = list(dict.fromkeys(p for p in _text(ran.stdout).split("\0") if p))
    if ran.cut and names:
        names.pop()  # the last name may have been cut mid-way
    if pattern:
        names = [n for n in names if fnmatch.fnmatchcase(n, pattern)
                 or ("/" not in pattern and fnmatch.fnmatchcase(posixpath.basename(n), pattern))]
    return {"repo": repo, "path": rel, "pattern": pattern, "files": names[:limit],
            **({"ref": ref} if ref else {}), "total": len(names),
            "cut": ran.cut or len(names) > limit}


async def search(name: str, repo: str, *, pattern: str, path: str = "", regex: bool = False,
                 limit: int = 200, ref: str = "") -> dict[str, Any]:
    """Lines matching `pattern` in tracked and untracked files: path, line, text; with `ref`,
    in that commit's files."""
    if not pattern:
        raise RepoRefusal("invalid_argument", "pattern is required")
    if not 1 <= limit <= 2000:
        raise RepoRefusal("invalid_argument", "limit must be between 1 and 2000")
    rel = inside(repo, path)
    # The pattern only as -e's value: `git grep --end-of-options <pattern>` reads the
    # pattern as a revision (measured on git 2.34), and a bare pattern starting with
    # `-` is an option.
    ref = _at(repo, ref)
    commit = await commit_of(name, repo, ref) if ref else ""
    args = ["grep", "-n", "-I", "--no-color", "--null", *([] if ref else ["--untracked"]),
            *([] if regex else ["-F"]), "-e", pattern, *([commit] if ref else []),
            "--", *([rel] if rel else [])]
    ran = await _git(name, repo, args)
    if ran.returncode not in (0, 1) and not ran.cut:
        raise _failed(ran, "git grep")
    matches = []
    lines = _text(ran.stdout).split("\n")
    if ran.cut and lines:
        lines.pop()
    for line in lines:
        parts = line.split("\0", 2)
        if len(parts) == 3 and parts[1].isdigit():
            # of a commit, git writes the path as <commit>:<path>
            found = parts[0].removeprefix(f"{commit}:") if ref else parts[0]
            matches.append({"path": found, "line": int(parts[1]), "text": parts[2][:500]})
    return {"repo": repo, "pattern": pattern, "path": rel, "matches": matches[:limit],
            **({"ref": ref} if ref else {}),
            "cut": ran.cut or len(matches) > limit}


# file_get's reader, run inside the container with its arguments passed positionally
# ($1 repo, $2 path, $3 offset, $4 limit), so nothing the caller gave is ever parsed
# as shell. The path is checked twice: as written, with `..` folded but no symlink
# followed (so a path outside the repository is refused whether or not it exists),
# and resolved (so a symlink inside the repository pointing out of it is refused).
FILE_GET_SCRIPT = r"""
root=$(realpath -e -- "$1") || exit 10
case "$2" in /*) p=$2 ;; *) p=$root/$2 ;; esac
lex=$(realpath -m -s -- "$p") || exit 12
case "$lex" in "$root"|"$root"/*) ;; *) exit 12 ;; esac
real=$(realpath -e -- "$p") || exit 11
case "$real" in "$root"|"$root"/*) ;; *) exit 12 ;; esac
[ -d "$real" ] && exit 13
[ -f "$real" ] || exit 14
size=$(stat -c %s -- "$real") || exit 15
printf '%s\n%s\n' "$real" "$size"
tail -c +"$(( $3 + 1 ))" -- "$real" | head -c "$4"
"""


def file_get_argv(name: str, repo: str, path: str, offset: int, limit: int
                  ) -> tuple[list[str], str | None]:
    inner = ["sh", "-c", FILE_GET_SCRIPT, "sh", repo, path, str(offset), str(limit)]
    argv, cwd = in_session(name, repo, inner)
    return argv, cwd


def _decode_window(data: bytes) -> tuple[str, str, int]:
    """(encoding, content, bytes used): utf-8 when the window is text, with a multibyte
    character cut at the window's end left for the next call; else base64."""
    for trim in range(0, 4):
        part = data[: len(data) - trim] if trim else data
        try:
            return "utf-8", part.decode("utf-8"), len(part)
        except UnicodeDecodeError:
            continue
    return "base64", base64.b64encode(data).decode("ascii"), len(data)


_FILE_GET_EXITS = {
    10: ("not_found", "the session's repository {repo} is not there"),
    11: ("not_found", "there is no file '{path}' in the session's repository"),
    12: ("outside_repo", "'{path}' is outside the session's repository ({repo})"),
    13: ("invalid_argument", "'{path}' is a directory; file_list lists one"),
    14: ("invalid_argument", "'{path}' is not a regular file"),
}


async def read_file(name: str, repo: str, path: str, *, offset: int = 0,
                    limit: int = FILE_DEFAULT_LIMIT, ref: str = "") -> dict[str, Any]:
    """One window of a file inside the repository; with `ref`, as that commit has it."""
    if not path or not path.strip():
        raise RepoRefusal("invalid_argument", "path is required")
    if offset < 0:
        raise RepoRefusal("invalid_argument", "offset must be 0 or more")
    if not 1 <= limit <= FILE_MAX_LIMIT:
        raise RepoRefusal("invalid_argument", f"limit must be between 1 and {FILE_MAX_LIMIT}")
    ref = _at(repo, ref)
    if ref:
        return await _read_committed(name, repo, path, offset, limit, ref)
    argv, cwd = file_get_argv(name, repo, path, offset, limit)
    ran = await run_capped(argv, cwd=cwd, cap=limit + 8192)
    if ran.returncode in _FILE_GET_EXITS:
        code, text = _FILE_GET_EXITS[ran.returncode]
        raise RepoRefusal(code, text.format(path=path, repo=repo))
    if ran.returncode != 0:
        raise RepoRefusal("command_failed", f"reading '{path}' failed: "
                          f"{ran.stderr[:300] or f'exit {ran.returncode}'}")
    first, _, rest = ran.stdout.partition(b"\n")
    size_line, _, body = rest.partition(b"\n")
    resolved = first.decode("utf-8", errors="replace")
    return _window(resolved, int(size_line or b"0"), offset, body[:limit])


def _window(resolved: str, size: int, offset: int, body: bytes) -> dict[str, Any]:
    encoding, content, used = _decode_window(body)
    next_offset = offset + used
    return {"path": resolved, "size": size, "offset": offset, "returned": used,
            "more": next_offset < size, "next_offset": next_offset if next_offset < size else None,
            "encoding": encoding, "content": content}


# How far into a committed file a read may reach: git gives it from the start each time.
_COMMITTED_FILE_CAP = 32 * 1024 * 1024


async def _read_committed(name: str, repo: str, path: str, offset: int, limit: int,
                          ref: str) -> dict[str, Any]:
    rel = inside(repo, path)
    if not rel:
        raise RepoRefusal("invalid_argument", f"'{path}' is a directory; file_list lists one")
    commit = await commit_of(name, repo, ref)
    ran = await _git(name, repo, ["ls-tree", "-l", "-z", commit, "--", rel])
    if ran.returncode != 0:
        raise _failed(ran, "git ls-tree")
    # "<mode> <type> <id> <size>\t<path>"
    entry = _text(ran.stdout).partition("\t")[0].split()
    if len(entry) != 4:
        raise RepoRefusal("not_found", f"there is no file '{path}' at {ref}")
    mode, kind, blob, size = entry
    if kind == "tree":
        raise RepoRefusal("invalid_argument", f"'{path}' is a directory; file_list lists one")
    if kind != "blob" or mode == "120000":
        raise RepoRefusal("invalid_argument", f"'{path}' is not a regular file at {ref}")
    if offset + limit > _COMMITTED_FILE_CAP and int(size) > _COMMITTED_FILE_CAP:
        raise RepoRefusal("invalid_argument", f"a committed file is read up to its first "
                                              f"{_COMMITTED_FILE_CAP} bytes")
    ran = await _git(name, repo, ["cat-file", "blob", blob], cap=offset + limit)
    if ran.returncode != 0 and not ran.cut:
        raise _failed(ran, f"reading '{path}'")
    return {**_window(posixpath.join(repo, rel), int(size), offset, ran.stdout[offset:]),
            "ref": ref}
