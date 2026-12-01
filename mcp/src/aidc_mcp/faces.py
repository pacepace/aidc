"""Which faces this server serves (TRS-19): `local` (the MCP endpoint, the default), `mesh`
(a 3tears tool server on NATS), or both, from one process over one service.

`AIDC_MCP_FACES` says which: `local`, `mesh`, or both (`local,mesh` or `both`); `aidc mcp start`
sets it from the aidc config's `mcp.faces`. A value naming anything else stops the server at
start rather than serving a face nobody asked for. Nothing here imports the mesh's packages,
so local mode loads none of them (TRS-01).
"""

from __future__ import annotations

import os
import re

ENV = "AIDC_MCP_FACES"
LOCAL = "local"
MESH = "mesh"
KNOWN = frozenset({LOCAL, MESH})

#: the tools the mesh face does not offer (TRS-20): blocking `session_invoke` cannot be
#: cancelled from the mesh and would sit inside the registry's call deadline
NOT_ON_THE_MESH = frozenset({"session_invoke"})


class FacesConfigError(ValueError):
    """AIDC_MCP_FACES names a face this server does not have, or none."""


class MeshConfigError(ValueError):
    """The mesh face is asked for, and its settings cannot start it (mesh.MeshConfig). Here,
    not in mesh.py, so the server can tell this refusal apart without loading the mesh."""


def configured() -> frozenset[str]:
    """The faces this server serves. Unset or empty: local alone."""
    raw = os.environ.get(ENV, "").strip().lower()
    if not raw:
        return frozenset({LOCAL})
    names = {n for n in re.split(r"[,\s]+", raw) if n}
    if names == {"both"}:
        return frozenset(KNOWN)
    unknown = names - KNOWN
    if unknown or not names:
        raise FacesConfigError(
            f"{ENV}={raw!r}: a face is one of local, mesh, or both "
            f"(not {', '.join(sorted(unknown))})")
    return frozenset(names)


def label(faces: frozenset[str]) -> str:
    """How status and the CLI name a set of faces: local, mesh, or both."""
    return "both" if faces == KNOWN else next(iter(faces))
