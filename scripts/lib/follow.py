"""What a program that reads files from afar has not read yet: the new ones in a folder, and what was
added to the end of one that only grows.

Knows nothing of what the files are. Standard library only; Python 3.9.
"""

from __future__ import annotations

import base64
import hashlib
import os
import stat
from pathlib import Path
from typing import Any

#: How much of a file's end says that it is still the file that was read.
_END = 256


def end_of(data: bytes) -> str:
    """What is remembered of a file already read: a digest of its last bytes."""
    return hashlib.sha256(data[-_END:]).hexdigest()[:16]


def answer(events: Path, files: list[Path], have: Any, most: int = 4_000_000) -> dict[str, Any]:
    """{events: [[name, text]], files: {name: what was added}} past what `have` says the reader has: the
    name of its newest event, and for each file its size and `end_of`. The newest `files` go first, as far
    as `most` bytes reach; `more` says to ask again at once."""
    have = have if isinstance(have, dict) else {}
    sizes = have.get("files") if isinstance(have.get("files"), dict) else {}
    after = have.get("events") if isinstance(have.get("events"), str) else ""
    out: dict[str, Any] = {}
    more = False
    for path in newest(files, 3):
        part = added(path, sizes.get(path.name), most)
        if part is None:
            continue
        out[path.name] = part
        more = more or bool(part["more"])
        most -= len(part["data"])
        if most <= 0:
            more = True
            break
    return {"events": new_files(events, after, 200), "files": out, "more": more}


def newest(files: list[Path], most: int) -> list[Path]:
    """The files that were written last, the last one first."""
    times = {}
    for path in files:
        try:
            times[path] = path.stat().st_mtime
        except OSError:
            continue
    return sorted(times, key=lambda p: times[p], reverse=True)[:most]


def new_files(folder: Path, after: str, most: int) -> list[tuple[str, str]]:
    """Name and text of the `.json` files in `folder` whose names sort after `after`, the newest `most`."""
    try:
        names = sorted(p.name for p in folder.iterdir() if p.suffix == ".json" and p.name > after)
    except OSError:
        return []
    found = []
    for name in names[-most:]:
        text = _regular(folder / name)
        if text is not None:
            found.append((name, text.decode("utf-8", "replace")))
    return found


def added(path: Path, have: Any, most: int) -> dict[str, Any] | None:
    """What `path` holds past what a reader has (`[size, end_of(what it read)]`, or nothing), in whole lines
    and at most about `most` bytes: {from, data, time, more}. `from` is 0 when it is another file than
    the one that was read. None when it cannot be read."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return None
    with open(fd, "rb") as handle:
        about = os.fstat(fd)
        if not stat.S_ISREG(about.st_mode):
            return None
        start = 0
        if isinstance(have, list) and len(have) == 2 and isinstance(have[0], int):
            if 0 < have[0] <= about.st_size:
                handle.seek(max(0, have[0] - _END))
                if end_of(handle.read(have[0] - handle.tell())) == have[1]:
                    start = have[0]
        handle.seek(start)
        data = handle.read(most)
        # A line longer than that is read on to its end: cut short it would never get across.
        if b"\n" not in data and len(data) == most:
            data += handle.readline()
    data = data[: data.rfind(b"\n") + 1]
    return {
        "from": start,
        "data": base64.b64encode(data).decode(),
        "time": about.st_mtime,
        "more": bool(data) and start + len(data) < about.st_size and len(data) >= most // 2,
    }


def _regular(path: Path) -> bytes | None:
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        with open(fd, "rb") as handle:
            return handle.read() if stat.S_ISREG(os.fstat(fd).st_mode) else None
    except OSError:
        return None
