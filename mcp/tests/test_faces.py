"""Faces by config (TRS-19): local (the default), mesh, or both, from one process; and what
the server says of itself at /status (the faces, the mesh face's state, the failed audit
publishes and each delivery channel's counts)."""
import json

import pytest
from starlette.testclient import TestClient

from aidc_mcp import auth, faces, server
from aidc_mcp.service import callbacks as cbk
from tests.meshcall import POD_ID

TOKEN = "faces-token"
H = {"Authorization": f"Bearer {TOKEN}"}
MCP_H = {**H, "Accept": "application/json, text/event-stream",
         "Content-Type": "application/json"}


@pytest.mark.parametrize(("raw", "expected"), [
    ("", {"local"}), ("local", {"local"}), ("mesh", {"mesh"}), ("both", {"local", "mesh"}),
    ("local,mesh", {"local", "mesh"}), (" Mesh  local ", {"local", "mesh"})])
def test_the_faces_are_read_from_the_environment(monkeypatch, raw, expected):
    monkeypatch.setenv(faces.ENV, raw)
    assert faces.configured() == expected


@pytest.mark.parametrize("raw", ["api", "local,hub", "both,api"])
def test_a_face_the_server_does_not_have_is_refused(monkeypatch, raw):
    monkeypatch.setenv(faces.ENV, raw)
    with pytest.raises(faces.FacesConfigError):
        faces.configured()


class FakeMesh:
    """Stands in for mesh.MeshFace: started and stopped by the lifespan, a status to show."""

    def __init__(self):
        self.events = []

    async def start(self):
        self.events.append("start")

    async def stop(self):
        self.events.append("stop")

    def status(self):
        return {"connected": True, "audit_publish_failures": 3}


@pytest.fixture
def token(tmp_path, monkeypatch):
    token_file = tmp_path / "mcp-token"
    token_file.write_text(TOKEN + "\n", encoding="utf-8")
    monkeypatch.setattr(auth, "_TOKEN_PATH", token_file)

    async def no_resume(self):
        return None
    monkeypatch.setattr(server.Face, "resume", no_resume)


def _initialize(client):
    return client.post("/mcp", headers=MCP_H, json={
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2025-11-25", "capabilities": {},
                   "clientInfo": {"name": "t", "version": "0"}}})


def test_mesh_alone_serves_no_mcp_endpoint_and_starts_the_mesh(token, tmp_path):
    fake = FakeMesh()
    app = server.build_app(served=frozenset({"mesh"}), mesh_face=fake)
    with TestClient(app) as c:
        assert _initialize(c).status_code == 404
        status = c.get("/status", headers=H).json()
        assert status["faces"] == "mesh"
        assert status["mesh"] == {"connected": True, "audit_publish_failures": 3}
        assert fake.events == ["start"]
    assert fake.events == ["start", "stop"]
    logged = [json.loads(line) for line in (tmp_path / "access.log").read_text().splitlines()]
    assert {"kind": "server_faces", "faces": "mesh"}.items() <= next(
        e for e in logged if e["kind"] == "server_faces").items()


def test_both_faces_serve_the_mcp_endpoint_and_the_mesh_from_one_process(token):
    fake = FakeMesh()
    app = server.build_app(served=frozenset({"local", "mesh"}), mesh_face=fake)
    with TestClient(app) as c:
        assert _initialize(c).status_code == 200
        assert c.get("/status", headers=H).json()["faces"] == "both"
        assert fake.events == ["start"]


def test_local_alone_has_no_mesh_and_status_says_so(token):
    with TestClient(server.build_app(served=frozenset({"local"}))) as c:
        assert _initialize(c).status_code == 200
        status = c.get("/status", headers=H).json()
    assert status["faces"] == "local" and status["mesh"] is None


def test_status_shows_each_delivery_channels_counts(token):
    cbk._channel_counts["probe"] = {"published": 2, "failed_attempts": 1, "dead_lettered": 0}
    try:
        with TestClient(server.build_app(served=frozenset({"local"}))) as c:
            status = c.get("/status", headers=H).json()
        assert status["delivery_channels"]["probe"] == {
            "published": 2, "failed_attempts": 1, "dead_lettered": 0}
    finally:
        cbk._channel_counts.pop("probe", None)


def test_status_is_behind_the_bearer(token):
    with TestClient(server.build_app(served=frozenset({"local"}))) as c:
        assert c.get("/status").status_code == 401


@pytest.mark.parametrize(("env", "reason"), [
    ({faces.ENV: "api"}, "faces_config"),
    ({faces.ENV: "mesh"}, "mesh_config"),           # mesh asked for, nothing to start it with
])
def test_the_server_refuses_to_start_on_faces_it_cannot_serve(monkeypatch, tmp_path, token,
                                                              env, reason):
    for k, v in env.items():
        monkeypatch.setenv(k, v)
    for k in ("AIDC_MCP_MESH_NATS_URL", "AIDC_MCP_MESH_POD_ID", "AIDC_MCP_MESH_ISSUER"):
        monkeypatch.delenv(k, raising=False)
    assert server.main() == 1
    logged = [json.loads(line) for line in (tmp_path / "access.log").read_text().splitlines()]
    refused = [e for e in logged if e["kind"] == "server_start_refused"]
    assert refused and refused[-1]["reason"] == reason


def test_the_server_refuses_to_start_on_a_mesh_key_that_does_not_load(monkeypatch, tmp_path,
                                                                      token):
    """A key that is not Ed25519 refuses the server at start, through main() and build_app,
    labelled as the mesh's settings: never a face that comes up serving nothing."""
    bad = tmp_path / "bad.pem"
    # prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
    bad.write_text("-----BEGIN PRIVATE KEY-----\nnot a key\n-----END PRIVATE KEY-----\n")
    monkeypatch.setenv(faces.ENV, "mesh")
    monkeypatch.setenv("AIDC_MCP_MESH_NATS_URL", "nats://nats.mesh:4222")
    monkeypatch.setenv("AIDC_MCP_MESH_POD_ID", POD_ID)
    monkeypatch.setenv("AIDC_MCP_MESH_ISSUER", "the-hub")
    monkeypatch.setenv("AIDC_MCP_MESH_KEY_FILE", str(bad))
    assert server.main() == 1
    logged = [json.loads(line) for line in (tmp_path / "access.log").read_text().splitlines()]
    refused = [e for e in logged if e["kind"] == "server_start_refused"]
    assert refused and refused[-1]["reason"] == "mesh_config"
    assert str(bad) in refused[-1]["error"]


def test_a_value_error_that_is_not_the_meshs_is_not_labelled_a_mesh_refusal(monkeypatch,
                                                                            tmp_path, token):
    def broken(**_kw):
        raise ValueError("something else")
    monkeypatch.setattr(server, "build_app", broken)
    with pytest.raises(ValueError, match="something else"):
        server.main()
    logged = [json.loads(line) for line in (tmp_path / "access.log").read_text().splitlines()]
    assert not [e for e in logged if e.get("reason") == "mesh_config"]
