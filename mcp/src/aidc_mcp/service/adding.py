"""repo_add: a GitHub repository put on the user's disk by their git container (MCP-52), with
`aidc repo add` and every check it makes, for a repository the user listed (mcp.repo_add)."""

from __future__ import annotations

import asyncio
import re
from collections.abc import Awaitable, Callable
from typing import Any

from aidc_mcp import audit, scope
from aidc_mcp.service import common as com

_REPO = re.compile(r"(?:https://github\.com/)?([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+?)(?:\.git)?/?")
# The line `aidc repo add` names its refusal on for this server (scripts/k8s/repo-add.sh, refuse).
_REFUSED = re.compile(r"^\[aidc\] refused: ([a-z_]+)$", re.MULTILINE)
_PHASES = {
    "waiting for the git container": "listing",
    "for the git container":         "folder",
    "cloning ":                      "cloning",
    "] added ":                      "added",
}
# One at a time: the folder step on the cluster has one name, and two adds of one repository
# would meet in one folder.
_lock = asyncio.Lock()


async def add(
    repo: str, *, progress: Callable[[str], Awaitable[Any]] | None = None,
) -> dict[str, Any]:
    """The repo_add tool's work. tearstools/ holds the tool (its schema and description)."""
    found = _REPO.fullmatch(repo)
    if found is None or found[1].split("/")[1] in (".", ".."):
        return com.envelope_err("repo must be owner/name or https://github.com/owner/name",
                                code="invalid_argument")
    slug = found[1]
    if (why := scope.create_refusal()) is not None:
        audit.log_event("tool_call", tool="repo_add", repo=slug, refused="out_of_scope")
        return com.envelope_err(why, code="create_not_allowed")
    if (why := scope.repo_add_refusal(slug)) is not None:
        audit.log_event("tool_call", tool="repo_add", repo=slug, refused="repo_not_allowed")
        return com.envelope_err(why, code="repo_not_allowed")
    audit.log_event("tool_call", tool="repo_add", repo=slug)

    async def quiet(_: str) -> None:
        return None

    async with _lock:
        result = await com.run_cli_streaming(["repo", "add", slug], progress or quiet, _PHASES)
    log = _REFUSED.sub("", result["stdout"]).strip()
    if result["exit"] != 0:
        said = _REFUSED.findall(result["stdout"])
        audit.log_event("repo_add_failed", repo=slug, refused=said, exit=result["exit"])
        return _refusal(said[-1] if said else "", log or "aidc repo add failed")
    return com.envelope_ok({"repo": slug, "log": log})


def _refusal(said: str, why: str) -> dict[str, Any]:
    """The envelope for what `aidc repo add` called its refusal (nothing: any other failure)."""
    match said:
        case "path_in_use":
            return com.envelope_err(why, code="path_in_use")
        case "encryption_required":
            return com.envelope_err(why, code="encryption_required")
        case "repo_unreadable":
            return com.envelope_err(why, code="repo_unreadable")
        case "git_container_down":
            return com.envelope_err(why, code="git_container_down")
    return com.envelope_err(why, code="cli_failed")
