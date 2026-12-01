"""mcp/published-tools.json is what the code offers, so a copy an orchestrator keeps
is a true copy. A new tool, a renamed one or a changed schema fails here until the
file is regenerated (uv run python scripts/publish_tools.py)."""
import json

from aidc_mcp import publish


def test_the_published_file_is_what_the_code_offers():
    assert publish.PUBLISHED.exists(), "run: uv run python scripts/publish_tools.py"
    assert publish.PUBLISHED.read_text(encoding="utf-8") == publish.render()


def test_the_published_list_names_every_tool_and_no_withdrawn_one():
    names = {t["name"] for t in json.loads(publish.PUBLISHED.read_text(encoding="utf-8"))}
    assert {"session_create", "session_send", "session_transcript", "session_interrupt",
            "session_queue_cancel", "repo_status", "repo_diff", "repo_log", "repo_branches",
            "file_get", "file_list", "file_search"} <= names
    assert not names & {"taint_mark", "session_kill", "session_run"}


def test_every_tool_names_its_mesh_name_beside_its_local_name():
    # TRS-15: plain on the MCP face, `aidc.` on the mesh, both in the published list; a tool
    # the mesh does not offer (TRS-20) says so with a null mesh name
    from aidc_mcp import faces
    tools = json.loads(publish.PUBLISHED.read_text(encoding="utf-8"))
    for tool in tools:
        if tool["name"] in faces.NOT_ON_THE_MESH:
            assert tool["mesh_name"] is None, tool["name"]
        else:
            assert tool["mesh_name"] == f"aidc.{tool['name']}", tool["name"]
    assert {t["name"] for t in tools if t["mesh_name"] is None} == {"session_invoke"}
