"""Claude Code's hook in a session with no container: one file for each event, where aidc's server reads them
(mcp/src/aidc_mcp/hook_events.py says what is in one; in a container it is .devcontainer/hook-event.sh).

    hook.py <folder>      the hook's input on stdin; the files go to <folder>/hook-events/

Each session runs a copy of its own (sessions.py, `reports`). It never fails or holds up Claude, and says
nothing to it. Standard library only; Python 3.9.
"""

from __future__ import annotations

import json
import os
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

#: How many events are kept: the server reads each within seconds.
KEEP = 200


def main() -> None:
    folder = Path(sys.argv[1])
    said = json.load(sys.stdin)
    at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
    event = {"event": said.get("hook_event_name", ""), "at": at, **said}
    events = folder / "hook-events"
    events.mkdir(mode=0o700, exist_ok=True)
    name = f"{time.time_ns():019d}-{os.getpid()}"
    new = events / f".{name}.tmp"
    new.write_text(json.dumps(event) + "\n", encoding="utf-8")
    new.rename(events / f"{name}.json")
    # Which of the user's conversations are this session's: their folder holds them all.
    path, list_file = said.get("transcript_path"), folder / "transcripts"
    if isinstance(path, str) and path.endswith(".jsonl") and "\n" not in path:
        known = list_file.read_text(encoding="utf-8").splitlines() if list_file.exists() else []
        if path not in known:
            with list_file.open("a", encoding="utf-8") as out:
                out.write(path + "\n")
    for old in sorted(events.glob("*.json"))[:-KEEP]:
        old.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except Exception:  # prawduct:allow prawduct/broad-except -- an event lost, never Claude's turn
        pass
