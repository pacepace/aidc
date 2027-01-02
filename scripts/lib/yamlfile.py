"""YAML files as Python values, read and written through the `yq` program.

Knows nothing of who uses it: paths and values are passed in. Standard library only; Python 3.9.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
from pathlib import Path
from typing import Any


class YamlFileError(Exception):
    """A file that cannot be read, is not what was asked for, or cannot be written."""


def read_mapping(path: Path, max_bytes: int = 1 << 20) -> dict[str, Any]:
    """The mapping a YAML file holds; an empty file is an empty one.

    The text goes to `yq` on its stdin: no path, and nothing in the file, is ever part of a
    command or of an expression.

    :raises YamlFileError: when it is not a regular file that can be read, is larger than
        max_bytes, is not YAML, or holds something else than a mapping
    """
    try:
        if not stat.S_ISREG(path.stat().st_mode):
            raise YamlFileError(f"{path} is not a file")
        with open(path, "rb") as handle:
            text = handle.read(max_bytes + 1)
    except OSError as exc:
        raise YamlFileError(f"cannot read {path}: {exc.strerror}") from exc
    if len(text) > max_bytes:
        raise YamlFileError(f"{path} is larger than {max_bytes} bytes")
    return parse_mapping(text, str(path))


def parse_mapping(text: bytes, what: str) -> dict[str, Any]:
    """The mapping some YAML text holds; `what` names it in an error.

    :raises YamlFileError: when it is not YAML or holds something else than a mapping
    """
    if not text.strip():
        return {}
    out = _yq(["-p=yaml", "-o=json", "-I=0", "."], text, what)
    try:
        value = json.loads(out)
    except ValueError as exc:
        raise YamlFileError(f"{what} is not one YAML document") from exc
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise YamlFileError(f"{what} is not a mapping")
    return value


def dump(value: dict[str, Any], comment: str = "") -> bytes:
    """A mapping as YAML text, after an optional one-line comment."""
    text = _yq(["-p=json", "-o=yaml", "-P", "."], json.dumps(value).encode(), "the new file")
    return (f"# {comment}\n".encode() if comment else b"") + text


def write(path: Path, text: bytes, mode: int = 0o600) -> None:
    """Puts a whole file in place in one rename: a reader sees the old one or the new one.

    Its folder is made when missing, for its owner alone. A file that holds the same already is
    left as it is, its time too.

    :raises YamlFileError: when it cannot be written
    """
    try:
        if path.is_file() and not path.is_symlink() and path.read_bytes() == text:
            return
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        handle, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
        try:
            with os.fdopen(handle, "wb") as out:
                out.write(text)
            os.chmod(temporary, mode)
            os.replace(temporary, path)
        except OSError:
            os.unlink(temporary)
            raise
    except OSError as exc:
        raise YamlFileError(f"cannot write {path}: {exc.strerror}") from exc


def _yq(args: list[str], text: bytes, what: str) -> bytes:
    try:
        done = subprocess.run(
            ["yq", "eval", *args, "-"], input=text, capture_output=True, check=False
        )
    except FileNotFoundError as exc:
        raise YamlFileError("yq is needed, and is not on your PATH") from exc
    if done.returncode != 0:
        said = done.stderr.decode(errors="replace").strip().splitlines()
        raise YamlFileError(f"{what} is not YAML ({said[-1] if said else 'yq failed'})")
    return done.stdout
