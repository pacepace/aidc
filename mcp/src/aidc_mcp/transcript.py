"""JSONL transcript delivery core (design-09, MCP-15..19).

Pure, dependency-free logic for turning Claude Code's native per-session JSONL
transcript into deliverable assistant turns, plus the durable high-water mark
that makes delivery exactly-once across restarts. The watcher (service/delivery.py)
wires file I/O and the callback POST around this; everything here is unit-testable
against recorded `.jsonl` fixtures.

Schema facts this relies on (verified 2026-06-09 against real transcripts; see
docs/design-09-callback-delivery.md):
  - Each line is one JSON object with a top-level `type`.
  - Message lines are type "user" / "assistant"; everything else is noise.
  - A turn spans many assistant lines; it is COMPLETE only when an assistant
    line has stop_reason in {"end_turn", "stop_sequence"}. "tool_use" continues
    the turn; null is incomplete.
  - Deliverable content = "text" content blocks only (drop "thinking"/"tool_use").
  - Skip lines flagged isSidechain / isCompactSummary / isVisibleInTranscriptOnly.
  - A Stop hook that blocks writes an isMeta "Stop hook feedback:" user line, when
    the hook finishes, and Claude then keeps working. A stop that goes through
    writes a system turn_duration line. Every stop with hooks configured writes a
    system stop_hook_summary; its hookErrors lists blocks AND hooks that merely
    failed, so it cannot tell the two apart (measured on Claude Code
    2.1.270/2.1.274; see docs/design-10-turn-state-and-sending.md).
  - Esc after Claude has written anything writes a "[Request interrupted by
    user" line; Esc before that writes nothing at all.
  - A local slash command (/clear, /model, /login) is written as a plain user line
    like a skill's command, but Claude never replies to it. It follows an isMeta
    <local-command-caveat> line, and /clear is followed by a system local_command
    line (measured on 2.1.222 to 2.1.287; see is_local_command).
  - Every Claude run writes its OWN file: `--continue` starts a new one and leaves
    the old in place (measured on 2.1.274, design-10 D8). A per-file byte offset +
    terminal-uuid is still a sound exactly-once key WITHIN a file; across files the
    watcher follows the move (design-10 D8) and the delivery ledger is what keeps
    delivery to once.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import threading
import time
from collections.abc import Sequence
from dataclasses import asdict, dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Any

from aidc_mcp import store as state_store

# Assistant stop_reason values that mark a turn as complete (control returns to user).
TERMINAL_STOP = frozenset({"end_turn", "stop_sequence"})

# Harness tools whose "result" is a human decision, not an automated tool_result.
# A turn that ends on one of these hands control back to the user exactly like
# end_turn — the awaited tool_result is a choice only a human can make, so it
# never arrives on its own. Such a turn MUST be delivered (rendered from the
# tool_use input, since the question is not in a text block), or an orchestrated
# session waits forever for a tool_result that never comes — the AskUserQuestion
# deadlock (design-09: interactive-block delivery).
INTERACTIVE_BLOCK_TOOLS = frozenset({"AskUserQuestion", "ExitPlanMode"})

# Top-level line types that carry conversation messages. Everything else
# (attachment, file-history-snapshot, last-prompt, ai-title, agent-name, mode,
# permission-mode, queue-operation, ...) is ignored, and so is every "system"
# line except the two subtypes below.
_MESSAGE_TYPES = frozenset({"user", "assistant"})

# The user line Claude Code writes when a Stop hook blocks the stop. Claude keeps
# working after it, so the reply before it is not the end of the turn. It is the
# only reliable block signal: the stop_hook_summary's hookErrors also lists a hook
# that crashed without blocking, after which Claude does stop.
STOP_HOOK_FEEDBACK_PREFIX = "Stop hook feedback:"
# System line subtypes about a stop. `stop_hook_summary` says the Stop hooks have
# finished; `turn_duration` is written only once the stop went through, so it marks
# the turn really over.
_STOP_HOOK_SUMMARY = "stop_hook_summary"
_TURN_DURATION = "turn_duration"


@dataclass
class Turn:
    """A completed assistant turn ready for delivery decisions."""

    terminal_uuid: str
    text: str
    ok: bool = True  # False for API-error turns (delivered as a failure result)
    # The person-typed prompt lines that opened this turn (see human_prompt_text),
    # in file order. Empty when the turn was opened by something Claude Code
    # synthesized (hook feedback, a task notification, an auto-continue) or when
    # the turn is a continuation with no prompt of its own in the read window.
    # The watcher matches these against the prompts IT injected to decide which
    # were typed at the terminal by a person (consume_sent_prompt, in the drain).
    prompts: tuple[str, ...] = ()
    # The prompt lines Claude Code held while a turn ran and then ran as this turn's
    # opener (promptSource "queued", see queued_prompt_text). Their line alone does not
    # say who sent them, so the watcher matches them against the send record as it does
    # `prompts`, held entries included (hold_sent_entry). Not part of equality: what
    # opened the turn is told by `prompts` and the delivery's origin.
    queued_prompts: tuple[str, ...] = field(default=(), compare=False)
    # Set by the watcher at delivery time: "terminal" when at least one prompt
    # was typed at the terminal (the delivered content then carries it), "person"
    # when the MCP injected it for a person named by session_send's ``sent_by``,
    # "orchestrator" when every prompt was one the MCP injected for the caller
    # itself, "" when unknown.
    prompt_origin: str = ""
    # Who a "person" prompt came from: session_send's ``sent_by``, as the caller
    # gave it. Empty for every other origin.
    sent_by: str = ""
    # True when the person pressed Esc and cut the turn off; `text` is then what
    # Claude had written up to that point, possibly nothing.
    interrupted: bool = False
    # How many replies in this group were followed by more assistant work with no
    # Stop-hook pushback or prompt between them. A block that leaves no trace in
    # the transcript would look like this, and would be delivered early; the
    # watcher logs it so that case is visible. Not part of equality: it is a
    # diagnostic, not what the turn is.
    superseded: int = field(default=0, compare=False)
    # True when a Stop-hook pushback arrived with no reply left in this read window
    # to withdraw: the reply before it was already delivered as finished, because
    # the hook ran longer than the watcher waited. Diagnostic, like `superseded`.
    late_pushback: bool = field(default=False, compare=False)
    # Set only on a callback that is not a reply: "prompt_dropped" when a queued
    # prompt could not be pasted because its session is gone, "prompt_waiting" when
    # one has waited long. Everything it says is also in `text`, so a receiver that
    # ignores the code still reads it right.
    error_code: str = field(default="", compare=False)
    # Set by the watcher at delivery time: "human" when every prompt the turn answers
    # was typed at the terminal, "agent" otherwise. Sent only when the aidc setting
    # orchestrator.send_speaker is on (design 10 D4).
    speaker: str = field(default="", compare=False)
    # Set by the watcher at delivery time from the send record: the time the batch
    # this turn answers was pasted (ISO UTC), and that batch's prompts in paste order
    # as ``{"prompt_id", "sent_by", "conversation_id"}``. Empty for a turn no paste of
    # the MCP's opened. Delivery metadata, not what the turn is.
    pasted_at: str = field(default="", compare=False)
    batch: tuple[dict, ...] = field(default=(), compare=False)
    # Set when the turn's terminal is Claude Code's own filler (NO_RESPONSE_FILLER), written
    # for a turn that ended with no reply once the next prompt comes: when the turn's last
    # line before the filler was written (epoch seconds); None when none says. The watcher
    # does not deliver such a turn when that is from before its watch was (re)anchored (a
    # watch start, or its registration after an MCP restart): it is history, only closed now
    # (live 2026-11-27, a cut-off turn of an earlier run).
    filler_after: float | None = field(default=None, compare=False)
    # Set when the callback is built: the one id its webhook POST and its mesh subject copy
    # carry, on every retry of either (design-10 D5, TRS-24). Delivery metadata.
    delivery_id: str = field(default="", compare=False)

    @property
    def is_empty(self) -> bool:
        return not self.text.strip()


def parse_jsonl(data: str) -> list[dict]:
    """Parse JSONL text into objects, defensively skipping malformed lines.

    A torn/partial trailing line (mid-append) or any unparseable line is
    skipped rather than raising — the transcript is written by yolo-mode Claude
    and must never crash the watcher (design-09 "defensive parsing").
    """
    out: list[dict] = []
    for line in data.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        # RecursionError (a deeply-nested crafted line) is not a ValueError, so it
        # must be caught explicitly or it escapes and crashes the watcher.
        except (ValueError, TypeError, RecursionError):
            continue
        if isinstance(obj, dict):
            out.append(obj)
    return out


# ---- reading a transcript without parsing it again -----------------------------
#
# The watcher polls every two seconds, and a transcript grows to tens of megabytes
# (120 MB seen). Reading and parsing all of it on every poll, and every sibling
# file beside it, kept the server at about 85% of a core for as long as one large
# session was watched, with every tool call waiting behind a pass that took twelve
# seconds (measured 2026-10-12). What is parsed is kept, keyed by the file's inode,
# size and modification time:
#
#   - an unchanged file is not opened;
#   - a file that grew is read, the part already parsed is checked by its hash, and
#     only the new lines are parsed;
#   - anything else (shrunk, rewritten, a different file under the name) is parsed
#     from the start, as before.
#
# The mirror replaces a changed file by rename and leaves an unchanged one alone
# (.devcontainer/transcript-mirror.sh), so an unchanged stamp is unchanged content,
# with one exception: a file written twice inside one tick of the filesystem's
# clock, to the same size, keeps its stamp. So a stamp is believed only once the
# file was at least _STAMP_SETTLE_NS old when it was read; until then the bytes are
# read again and checked by their hash (no parsing when they match).

_STAMP_SETTLE_NS = 2_000_000_000

_Stamp = tuple[int, int, int]


@dataclass
class _ParsedTranscript:
    stamp: _Stamp
    #: the file was old enough when read for its stamp alone to mean "unchanged"
    settled: bool
    #: bytes through the last newline, parsed into ``objs``, and their hash
    consumed: int
    digest: bytes
    objs: list[dict]
    #: what the last line without a newline parsed to (a write in progress): parsed
    #: again on every read, never kept as part of ``objs``
    tail: list[dict]
    #: len(text.encode("utf-8")) of the whole file as read_text would decode it
    encoded_len: int
    consumed_encoded_len: int


_parsed: dict[Path, _ParsedTranscript] = {}
_newest_ts: dict[Path, tuple[_Stamp, bool, str]] = {}
_read_lock = threading.Lock()


def _stamp_of(st: os.stat_result) -> _Stamp:
    return (st.st_ino, st.st_size, st.st_mtime_ns)


def _settled(stamp: _Stamp) -> bool:
    return time.time_ns() - stamp[2] > _STAMP_SETTLE_NS


def _as_read_text(raw: bytes | memoryview) -> str:
    """``raw`` as ``Path.read_text(encoding="utf-8", errors="replace")`` returns it,
    universal newlines included."""
    return str(raw, "utf-8", "replace").replace("\r\n", "\n").replace("\r", "\n")


def read_transcript(path: Path) -> tuple[list[dict], int]:
    """The transcript's objects and its length in bytes as decoded text: exactly what
    ``parse_jsonl(path.read_text(encoding="utf-8", errors="replace"))`` and the
    encoded length of that text give, without parsing again what was parsed before.

    Raises OSError as ``read_text`` does. The list is the caller's own.
    One file is kept per directory: a session reads one transcript at a time.
    """
    path = Path(path)
    with _read_lock:
        kept = _parsed.get(path)
        with path.open("rb") as fh:
            stamp = _stamp_of(os.fstat(fh.fileno()))
            if kept is not None and kept.stamp == stamp and kept.settled:
                return [*kept.objs, *kept.tail], kept.encoded_len
            settled = _settled(stamp)
            raw = memoryview(fh.read())
        # What was parsed before is kept only if the file still starts with exactly
        # those bytes: growth alone does not show that (a rewrite can be longer).
        objs, start, encoded, hasher = [], 0, 0, hashlib.blake2b()
        if kept is not None and len(raw) >= kept.consumed:
            prefix = hashlib.blake2b(raw[:kept.consumed])
            if prefix.digest() == kept.digest:
                objs, start, encoded = kept.objs, kept.consumed, kept.consumed_encoded_len
                hasher = prefix
        end = raw.obj.rfind(b"\n") + 1  # type: ignore[attr-defined]
        if end > start:
            text = _as_read_text(raw[start:end])
            objs.extend(parse_jsonl(text))
            encoded += len(text.encode("utf-8"))
            hasher.update(raw[start:end])
        else:
            end = start
        tail_text = _as_read_text(raw[end:])
        tail = parse_jsonl(tail_text)
        entry = _ParsedTranscript(
            stamp=stamp, settled=settled, consumed=end, digest=hasher.digest(), objs=objs,
            tail=tail, encoded_len=encoded + len(tail_text.encode("utf-8")),
            consumed_encoded_len=encoded)
        for other in [p for p in _parsed if p.parent == path.parent and p != path]:
            del _parsed[other]
        _parsed[path] = entry
        return [*objs, *tail], entry.encoded_len


def newest_message_ts_of(path: Path) -> str:
    """``newest_message_ts`` of the transcript at ``path``, read once per version of
    the file. Raises OSError as ``read_text`` does."""
    path = Path(path)
    # The lock guards the cache only. Reading and parsing a large file happens outside
    # it, so a worker thread scanning a session's earlier transcripts never holds up
    # the event loop's own read of the live one.
    with path.open("rb") as fh:
        stamp = _stamp_of(os.fstat(fh.fileno()))
        with _read_lock:
            kept = _newest_ts.get(path)
        if kept is not None and kept[0] == stamp and kept[1]:
            return kept[2]
        settled = _settled(stamp)
        raw = fh.read()
    newest = newest_message_ts(parse_jsonl(_as_read_text(raw)))
    with _read_lock:
        _newest_ts[path] = (stamp, settled, newest)
    return newest


def forget_transcripts(transcript_dir: Path) -> None:
    """Drop the parsed transcript kept for ``transcript_dir``.

    The newest-message stamp of each earlier transcript is kept: it is one short
    string per file, and learning it again means reading every one of them (hundreds
    of megabytes for a long-lived session), which an orchestrator that re-watches
    before each send paid on every send. Only the stamps of files that are gone are
    dropped, so the cache holds no more entries than there are transcripts on disk."""
    d = Path(transcript_dir)
    with _read_lock:
        for path in [p for p in _parsed if p.parent == d]:
            del _parsed[path]
        for path in [p for p in _newest_ts if p.parent == d and not p.exists()]:
            del _newest_ts[path]


def _is_skippable(obj: dict) -> bool:
    """Sidechain/subagent lines and resume/compaction summary lines are not turns."""
    return bool(
        obj.get("isSidechain")
        or obj.get("isCompactSummary")
        or obj.get("isVisibleInTranscriptOnly")
    )


def _text_of(message: dict) -> str:
    """Concatenate 'text' content blocks; ignore thinking/tool_use."""
    content = message.get("content")
    if isinstance(content, list):
        # Require the text value itself to be a str: the transcript is
        # attacker-influenced, and a non-str text (e.g. {"text": 999}) would make
        # "".join raise TypeError and crash the watcher (parse-layer contract).
        parts = [
            b["text"]
            for b in content
            if isinstance(b, dict) and b.get("type") == "text"
            and isinstance(b.get("text"), str)
        ]
        return "".join(parts)
    if isinstance(content, str):
        return content
    return ""


def _blocking_tool_use_block(message: dict) -> dict | None:
    """Return the tool_use block for an interactive-input tool, or None.

    AskUserQuestion / ExitPlanMode stop the turn awaiting a human choice;
    structurally the assistant line carries a tool_use block whose name is in
    INTERACTIVE_BLOCK_TOOLS. The line's stop_reason is "tool_use" (never a
    TERMINAL_STOP), so the ordinary terminal check would treat the turn as still
    in flight and never deliver it.
    """
    content = message.get("content")
    if not isinstance(content, list):
        return None
    for b in content:
        if not (isinstance(b, dict) and b.get("type") == "tool_use"):
            continue
        # `name` is attacker-influenced (yolo-mode Claude writes the transcript):
        # gate the frozenset membership on a str, or an unhashable name (list/dict)
        # would raise TypeError and crash the watcher — the module's parse layer
        # must never do that (see parse_jsonl docstring).
        name = b.get("name")
        if isinstance(name, str) and name in INTERACTIVE_BLOCK_TOOLS:
            return b
    return None


def current_question(objs: list[dict]) -> dict | None:
    """The input of the AskUserQuestion the session's current turn waits on: the newest tool
    call, a question no later tool_result answers. None when none waits. A question left
    open by a turn that was cut off does not count: a prompt (or an interrupt) after it
    started another turn, and so does an answered question followed by other tool calls.

    The transcript half of "is a question open" (service/turns.open_question adds the
    screen, which the transcript can lag)."""
    answered: set[str] = set()
    for obj in reversed(objs):
        if not isinstance(obj, dict) or _is_skippable(obj):
            continue
        message = obj.get("message")
        content = message.get("content") if isinstance(message, dict) else None
        if obj.get("type") == "user":
            blocks = [b for b in content if isinstance(b, dict)] \
                if isinstance(content, list) else []
            results = [b for b in blocks if b.get("type") == "tool_result"]
            for b in results:
                if isinstance(b.get("tool_use_id"), str):
                    answered.add(b["tool_use_id"])
            if results or obj.get("isMeta"):
                continue
            return None         # a prompt, or an interrupt: a turn after any question
        if obj.get("type") != "assistant" or not isinstance(content, list):
            continue
        uses = [b for b in content if isinstance(b, dict) and b.get("type") == "tool_use"]
        if not uses:
            continue
        for b in uses:
            if (b.get("name") == "AskUserQuestion" and b.get("id") not in answered
                    and isinstance(b.get("input"), dict)):
                return b["input"]
        return None
    return None


def _render_interactive_prompt(block: dict) -> str:
    """Render an interactive-input tool_use block into deliverable text.

    The user-facing content of AskUserQuestion / ExitPlanMode lives in the
    tool_use `input`, not in a text block, so _text_of misses it entirely.
    Render it as a plain prompt the orchestrator can read and answer as an
    ordinary "your turn" message — no new wire signal, same callback.
    """
    inp = block.get("input")
    if not isinstance(inp, dict):
        inp = {}
    if block.get("name") == "ExitPlanMode":
        plan = str(inp.get("plan", "")).strip()
        return f"[Plan ready for approval]\n{plan}".strip()
    # AskUserQuestion
    lines: list[str] = []
    questions = inp.get("questions")
    if isinstance(questions, list):
        for q in questions:
            if not isinstance(q, dict):
                continue
            qtext = str(q.get("question", "")).strip()
            if qtext:
                lines.append(f"[Question] {qtext}")
            opts = q.get("options")
            if isinstance(opts, list) and opts:
                lines.append("Options:")
                for o in opts:
                    if not isinstance(o, dict):
                        continue
                    label = str(o.get("label", "")).strip()
                    desc = str(o.get("description", "")).strip()
                    if label and desc:
                        lines.append(f"- {label}: {desc}")
                    elif label:
                        lines.append(f"- {label}")
    rendered = "\n".join(lines).strip()
    # Never return empty for a genuine interactive block: an empty render would
    # fall through to delivery_empty_turn and silently skip the turn — the very
    # deadlock this path exists to prevent. A malformed/empty payload still gets a
    # marker so the orchestrator is told the session is awaiting input.
    return rendered or "[Waiting for user input]"


def _uuid_of(obj: dict) -> str:
    """The line's uuid as a str, or '' if absent/non-str.

    An empty result means the line has no usable exactly-once anchor, so callers
    must NOT treat it as terminal. Gate on isinstance(str): a JSON `null` uuid
    returns None from .get(), and str(None) == "None" is truthy — it would slip a
    "can't anchor" guard that only checked truthiness.
    """
    u = obj.get("uuid")
    return u if isinstance(u, str) else ""


def _role(obj: dict) -> str:
    msg = obj.get("message")
    if isinstance(msg, dict) and msg.get("role"):
        return str(msg["role"])
    return str(obj.get("type", ""))


def _is_real_user_prompt(obj: dict) -> bool:
    """True for a genuine user prompt; False for tool-result lines.

    Tool results are written as role "user" with tool_result content blocks and
    no text — they continue the assistant's turn rather than starting a new one.
    Only a real prompt (carrying text) is a turn boundary.
    """
    raw_msg = obj.get("message")
    msg = raw_msg if isinstance(raw_msg, dict) else {}
    content = msg.get("content")
    if isinstance(content, str):
        return bool(content.strip())
    if isinstance(content, list):
        return any(isinstance(b, dict) and b.get("type") == "text" for b in content)
    return False


# A slash command typed at the terminal is transcribed as
# `<command-name>/x</command-name><command-message>x</command-message><command-args>...`.
_COMMAND_NAME_RE = re.compile(r"<command-name>(.*?)</command-name>", re.DOTALL)
_COMMAND_ARGS_RE = re.compile(r"<command-args>(.*?)</command-args>", re.DOTALL)
# A user line that OPENS with a tag is one Claude Code wrapped on the user's
# behalf — local-command output and its caveat, `!` bash-mode input and output
# (<bash-input>/<bash-stdout>, which can carry shell output such as an auth code),
# and any wrapper a later Claude Code adds. Most carry no provenance fields at
# all, so "no provenance means typed" would post them under "the user typed the
# following". The one wrapper a person does type is a slash command
# (<command-name>), rendered below; everything else tagged is never attributed.
_OPENS_WITH_TAG_RE = re.compile(r"^<[A-Za-z][\w-]*>")
# The interrupt marker is not always accompanied by interruptedMessageId (the
# tool-use variant "[Request interrupted by user for tool use]" is not).
_INTERRUPT_PREFIX = "[Request interrupted by user"
# Claude Code (2.1.277 on) transcribes some pasted input wrapped whole as
# `\n\n<pasted_content id="fab9">\n<the text>\n</pasted_content id="fab9">\n`, the
# id repeated on the closing tag; a queued paste's `queue-operation` content carries
# the same wrapper without the leading newlines. Only a wrapper around the WHOLE
# line is Claude Code's: a prompt that quotes a paste after typed words, or merely
# mentions the tag, is the person's text and stays as it is.
_PASTE_WRAPPER_RE = re.compile(
    r'\s*<pasted_content id="([^"\n]+)">\n?(.*?)\n?</pasted_content id="\1">\s*',
    re.DOTALL)


def unwrap_paste(text: str) -> str:
    """``text`` without Claude Code's paste wrapper, when one encloses all of it."""
    m = _PASTE_WRAPPER_RE.fullmatch(text)
    return m.group(2) if m else text


def human_prompt_text(obj: dict) -> str:
    """The text a PERSON typed at the terminal for this user line, or "".

    Verified against a live aidc transcript (2026-09-11): a prompt pasted by the
    MCP and one typed by a person are structurally identical — both carry
    ``origin.kind == "human"`` and ``promptSource == "typed"`` — so this cannot
    tell them apart (the watcher does that by matching the MCP's own send record).
    What it CAN exclude is everything Claude Code writes on the user's behalf and
    that no one typed:
      - ``isMeta`` lines: hook feedback, skill bodies, system reminders, the
        "Continue from where you left off." auto-continue;
      - ``promptSource`` other than "typed" / ``origin.kind`` other than "human":
        task notifications and other system-sourced prompts;
      - any line that opens with a wrapper tag: local-command output and its
        caveat, `!` bash-mode input/output, and the like (_OPENS_WITH_TAG_RE);
      - the "[Request interrupted by user ...]" markers, with or without an
        interruptedMessageId.
    A typed slash command is rendered compactly as ``/name args``.
    A paste Claude Code wrapped whole in ``<pasted_content>`` (unwrap_paste) is
    returned without the wrapper: it is what was sent or typed.

    Absent provenance fields are otherwise treated as "typed" so older
    transcripts (and fixtures) still attribute plain prompts to the person. The
    tag rule is deliberately broader than the wrappers seen so far: a plain prompt
    that happens to open with a tag loses its note (harmless), whereas a wrapper
    that slipped through would be posted as the person's words (the failure this
    mechanism must never produce).
    """
    if obj.get("isMeta") or obj.get("interruptedMessageId"):
        return ""
    source = obj.get("promptSource")
    if source is not None and source != "typed":
        return ""
    origin = obj.get("origin")
    if isinstance(origin, dict) and origin.get("kind") not in (None, "human"):
        return ""
    raw_msg = obj.get("message")
    msg = raw_msg if isinstance(raw_msg, dict) else {}
    text = _text_of(msg).strip()
    if not text or text.startswith(_INTERRUPT_PREFIX):
        return ""
    if _OPENS_WITH_TAG_RE.match(text):
        m = _COMMAND_NAME_RE.search(text)
        if not m:
            return ""
        args_m = _COMMAND_ARGS_RE.search(text)
        args = args_m.group(1).strip() if args_m else ""
        return f"{m.group(1).strip()} {args}".strip()
    return unwrap_paste(text).strip()


def queued_prompt_text(obj: dict) -> str:
    """The text of a prompt Claude Code held while a turn ran and then ran as a prompt
    line of its own (``promptSource`` "queued"), by human_prompt_text's other rules; ""
    for any other line. Whoever pasted or typed it, the line does not say: an MCP paste,
    a person typing while Claude worked, or something in the session itself (the git
    container's request watcher pastes its notices the same way)."""
    if obj.get("promptSource") != "queued":
        return ""
    return human_prompt_text({**obj, "promptSource": "typed"})


# The wrapper tags that open a slash command's own line. The command may be answered
# by Claude (a skill, a custom command) or run locally (/clear, /login, /model); either
# way a person typed it. The line alone does not say which: its neighbours do
# (is_local_command). Any other opening tag is output Claude Code wrote.
_COMMAND_TAGS = ("<command-name>", "<command-message>")


def _is_local_output(obj: dict) -> bool:
    """A user line carrying output Claude Code produced locally: a local slash
    command's stdout, `!` bash-mode input and output, and any wrapper a later Claude
    Code adds. Claude never replies to these, so they end whatever preceded them.

    A prompt Claude Code raised itself also opens with a tag (`<task-notification>`),
    but Claude runs a turn on it, so it is not local output. Read as one, a turn a
    background task opened looked idle until Claude wrote its first line, and a paste
    in that gap went into the new turn (the orchestrator, 2026-10-22 19:19:35-40)."""
    raw_msg = obj.get("message")
    msg = raw_msg if isinstance(raw_msg, dict) else {}
    text = _text_of(msg).strip()
    return (bool(_OPENS_WITH_TAG_RE.match(text)) and not text.startswith(_COMMAND_TAGS)
            and not _is_system_sourced_prompt(obj))


# Claude Code writes this isMeta line just before a slash command it runs itself (/clear,
# /model, /login): "the messages below were generated by the user while running local
# commands". A slash command Claude answers (a skill) has no caveat before it.
_LOCAL_COMMAND_CAVEAT = "<local-command-caveat>"
# The system line Claude Code writes after a local command that prints nothing to the
# conversation (/clear, /compact).
_LOCAL_COMMAND = "local_command"


def _is_local_command_caveat(obj: dict) -> bool:
    raw_msg = obj.get("message")
    msg = raw_msg if isinstance(raw_msg, dict) else {}
    return bool(obj.get("isMeta")) and _text_of(msg).lstrip().startswith(_LOCAL_COMMAND_CAVEAT)


def _neighbour(objs: list[dict], index: int, step: int) -> dict | None:
    """The nearest user, assistant or system line before (step -1) or after (step 1)
    objs[index]. Lines of other types (mode, attachment, file-history-snapshot) and
    sidechain lines are passed over."""
    i = index + step
    while 0 <= i < len(objs):
        obj = objs[i]
        if obj.get("type") in ("user", "assistant", "system") and not _is_skippable(obj):
            return obj
        i += step
    return None


def is_local_command(objs: list[dict], index: int) -> bool:
    """True when objs[index] is a slash command Claude Code ran itself (/clear, /model,
    /login): a prompt that arrives but that Claude never answers.

    The command's own line does not say; its neighbours do. Measured on Claude Code
    2.1.222 to 2.1.287: a local command's line comes right after the isMeta
    local-command caveat, and one that prints nothing to the conversation (/clear) is
    followed by a `system` / `local_command` line. Either marks it. A skill's command
    line has neither and stays a request to Claude.
    """
    obj = objs[index]
    if obj.get("type") != "user" or obj.get("isMeta"):
        return False
    raw_msg = obj.get("message")
    msg = raw_msg if isinstance(raw_msg, dict) else {}
    if not _text_of(msg).lstrip().startswith(_COMMAND_TAGS):
        return False
    before = _neighbour(objs, index, -1)
    if before is not None and _is_local_command_caveat(before):
        return True
    after = _neighbour(objs, index, 1)
    return (after is not None and after.get("type") == "system"
            and _system_subtype(after) == _LOCAL_COMMAND)


def _ends_without_reply(objs: list[dict], index: int) -> bool:
    """The one rule every reader uses for a user line Claude never replies to: a local
    command or its output. Such a line opens no turn and is no one's unanswered prompt.
    """
    return _is_local_output(objs[index]) or is_local_command(objs, index)


def _is_interrupt_marker(obj: dict) -> bool:
    raw_msg = obj.get("message")
    msg = raw_msg if isinstance(raw_msg, dict) else {}
    return _text_of(msg).lstrip().startswith(_INTERRUPT_PREFIX)


def _is_stop_hook_feedback(obj: dict) -> bool:
    raw_msg = obj.get("message")
    msg = raw_msg if isinstance(raw_msg, dict) else {}
    return _text_of(msg).lstrip().startswith(STOP_HOOK_FEEDBACK_PREFIX)


def _system_subtype(obj: dict) -> str:
    sub = obj.get("subtype")
    return sub if isinstance(sub, str) else ""


def _is_system_sourced_prompt(obj: dict) -> bool:
    """A prompt Claude Code raised itself (a background task's notification),
    as opposed to one a person or the MCP typed."""
    source = obj.get("promptSource")
    if isinstance(source, str) and source != "typed":
        return True
    origin = obj.get("origin")
    return isinstance(origin, dict) and origin.get("kind") not in (None, "human")


# origin.kind of a message another Claude session sent this one (a peer agent, the
# coordinator). Claude Code writes it as an isMeta user line and Claude runs a turn on it.
SESSION_MESSAGE_KINDS = frozenset({"peer", "coordinator"})


def is_session_message(obj: dict) -> bool:
    """An isMeta user line carrying another Claude session's message."""
    origin = obj.get("origin")
    return (bool(obj.get("isMeta")) and isinstance(origin, dict)
            and origin.get("kind") in SESSION_MESSAGE_KINDS)


def ends_on_turn_end(objs: list[dict]) -> bool:
    """True when the last line that can change a turn's state is Claude Code's
    end-of-turn record (`system` / `turn_duration`).

    The watcher uses this to deliver without waiting out its settle window. It is
    only a shortcut: the record is undocumented and not always written, so its
    absence changes nothing.
    """
    for obj in reversed(objs):
        otype = obj.get("type")
        if not isinstance(otype, str) or _is_skippable(obj):
            continue
        if otype == "system":
            sub = _system_subtype(obj)
            if sub == _TURN_DURATION:
                return True
            if sub == _STOP_HOOK_SUMMARY:
                return False
            continue
        if otype in _MESSAGE_TYPES:
            return False
    return False


def awaiting_stop_hooks(tail: list[dict], transcript: list[dict]) -> bool:
    """True when `tail` ends on a reply whose Stop hooks have not reported yet.

    A Stop hook's pushback is written only when the hook finishes, so until then
    the reply looks finished. A version of Claude Code that writes stop records
    (`transcript` shows at least one) writes one after every reply, so a reply with
    none after it still has hooks running. A transcript with no stop records at
    all says nothing, and this returns False.
    """
    if not any(obj.get("type") == "system"
               and _system_subtype(obj) in (_STOP_HOOK_SUMMARY, _TURN_DURATION)
               for obj in transcript):
        return False
    for obj in reversed(tail):
        otype = obj.get("type")
        if not isinstance(otype, str) or _is_skippable(obj):
            continue
        if otype == "system":
            if _system_subtype(obj) in (_STOP_HOOK_SUMMARY, _TURN_DURATION):
                return False
            continue
        if otype == "user":
            return False
        if otype == "assistant":
            if obj.get("isApiErrorMessage"):
                return False  # API failures run no Stop hooks
            raw_msg = obj.get("message")
            msg = raw_msg if isinstance(raw_msg, dict) else {}
            stop = msg.get("stop_reason")
            return isinstance(stop, str) and stop in TERMINAL_STOP
    return False


#: the assistant line Claude Code writes itself, not the model, for a turn that ended with
#: no reply (an interrupt, a rejected tool call), once the conversation goes on
NO_RESPONSE_FILLER = "No response requested."
SYNTHETIC_MODEL = "<synthetic>"


def _is_no_response_filler(message: dict) -> bool:
    return (message.get("model") == SYNTHETIC_MODEL
            and _text_of(message).strip() == NO_RESPONSE_FILLER)


def extract_completed_turns(objs: list[dict],
                            dropped: list[str] | None = None) -> list[Turn]:
    """Return completed assistant turns in file order, COALESCED by user-prompt
    boundary.

    A turn spans a real user prompt through the LAST assistant TERMINAL_STOP
    before the next real user prompt (or end of file). Claude can emit several
    end_turn segments under a single prompt with no user input between them — e.g.
    an empty end_turn (a thinking/tool phase that ended with no text) immediately
    followed by the real answer in a second end_turn. Delivering on each end_turn
    fragments one exchange into multiple turns and signals "done" prematurely on
    the empty one; coalescing MERGES the segments so the watcher delivers once per
    exchange, with the text of the whole group.

    Tool-result (user-role) lines and tool_use/thinking blocks do not break or
    contribute to the turn. Empty turns (tool-only, no text) are emitted with empty
    text so the caller can still advance past them.

    Each turn also carries the person-typed prompt lines that opened it
    (``Turn.prompts``). Consecutive real user prompts with no assistant line
    between them (a slash command followed by its hook feedback, an auto-continue
    followed by the person's actual ask) all belong to the turn that follows, so
    they accumulate until an assistant line starts the reply. A prompt Claude Code
    raised itself (a background task's notification) drops any earlier prompt that
    never got a reply: that one was interrupted before Claude wrote anything.

    Stop-hook pushback: when a Stop hook blocks, Claude Code writes an isMeta
    feedback line and Claude keeps working. The feedback line withdraws the group's
    terminal, so the reply before it is not a completed turn; the group completes at
    the terminal Claude reaches afterwards, with the text of every segment. isMeta
    lines never close a group. When a group whose terminal was withdrawn is closed
    without reaching another (Claude never resumed), the withdrawn terminal's uuid
    is appended to `dropped` so the caller can log it.

    Interrupts: a "[Request interrupted by user" line closes a group that has not
    reached a terminal as an interrupted turn anchored on the marker, carrying the
    text written so far (possibly none).
    """
    turns: list[Turn] = []
    pending: list[str] = []   # text accumulated in the current group (all lines)
    committed: str = ""       # snapshot of pending text AS OF the last terminal line
    terminal_uuid: str = ""   # uuid of the last TERMINAL_STOP seen in this group
    has_terminal = False      # has this group reached a TERMINAL_STOP yet?
    committed_ok = True        # False when the committed terminal is an API error
    prompts: list[str] = []   # person-typed prompt lines that opened this group
    queued: list[str] = []    # held prompt lines Claude Code ran as this group's opener
    saw_assistant = False     # has an assistant line been seen since the prompt(s)?
    interrupted = False       # was the group closed by an interrupt marker?
    superseded = 0            # replies followed by more work with no pushback between
    terminal_had_text = False  # did the terminal line itself carry reply text?
    withdrawn_uuid = ""       # the last terminal a pushback withdrew in this group
    late_pushback = False     # a pushback found no terminal to withdraw
    last_at: float | None = None        # when the group's newest line was written
    filler_after: float | None = None   # set when the terminal is Claude Code's filler

    def withdraw_terminal() -> None:
        nonlocal committed, terminal_uuid, has_terminal, committed_ok, terminal_had_text
        nonlocal withdrawn_uuid
        # Keep `pending`: the withdrawn reply's text is part of the turn that
        # eventually completes.
        withdrawn_uuid = terminal_uuid
        committed = ""
        terminal_uuid = ""
        has_terminal = False
        committed_ok = True
        terminal_had_text = False

    def flush(end_of_read: bool = False) -> None:
        nonlocal pending, committed, terminal_uuid, has_terminal, committed_ok
        nonlocal prompts, queued, saw_assistant, interrupted, superseded, terminal_had_text
        nonlocal withdrawn_uuid, late_pushback, last_at, filler_after
        # Only a group that reached a terminal is a completed (deliverable) turn.
        # Deliver the text COMMITTED at that terminal — never the trailing `pending`
        # text from non-terminal lines after it. Those lines sit past the turn's
        # terminal_uuid anchor, so including them here would re-deliver them when the
        # next poll resumes after that uuid (a double send). They are re-read and
        # delivered with their own terminal on a later poll.
        if has_terminal:
            turns.append(Turn(terminal_uuid=terminal_uuid, text=committed.strip(),
                              ok=committed_ok, prompts=tuple(prompts),
                              queued_prompts=tuple(queued),
                              interrupted=interrupted, superseded=superseded,
                              late_pushback=late_pushback, filler_after=filler_after))
        elif withdrawn_uuid and dropped is not None and not end_of_read:
            # Only a group something else closed was dropped. At the end of the read
            # a pushed-back group is still open: Claude is working on its next reply.
            dropped.append(withdrawn_uuid)
        pending = []
        committed = ""
        terminal_uuid = ""
        has_terminal = False
        committed_ok = True
        prompts = []
        queued = []
        saw_assistant = False
        interrupted = False
        superseded = 0
        terminal_had_text = False
        withdrawn_uuid = ""
        late_pushback = False
        last_at = None
        filler_after = None

    for index, obj in enumerate(objs):
        # `type` is attacker-influenced; an unhashable value would raise on the
        # `not in` membership test. A non-str type is not a message line anyway.
        otype = obj.get("type")
        if not isinstance(otype, str) or _is_skippable(obj):
            continue
        if otype == "system":
            continue
        if otype not in _MESSAGE_TYPES:
            continue
        role = _role(obj)
        if role == "user":
            if obj.get("isMeta"):
                # Written by Claude Code on the user's behalf (hook feedback, skill
                # bodies, reminders): never a prompt, never a boundary.
                if _is_stop_hook_feedback(obj):
                    if has_terminal:
                        withdraw_terminal()
                    elif not saw_assistant:
                        late_pushback = True
                continue
            if _is_interrupt_marker(obj):
                uid = _uuid_of(obj)
                if not has_terminal and (saw_assistant or prompts) and uid:
                    committed = "\n".join(pending)
                    terminal_uuid = uid
                    has_terminal = True
                    committed_ok = True
                    interrupted = True
                flush()
                continue
            if _is_real_user_prompt(obj):
                # A real prompt closes the previous group — but only once that
                # group has assistant content. Back-to-back prompts with nothing
                # between them (a command's hook feedback, an auto-continue and
                # then the person's ask) all open the SAME upcoming turn, so their
                # typed text accumulates rather than being dropped by a flush.
                if saw_assistant:
                    flush()
                elif _is_system_sourced_prompt(obj) and not queued_prompt_text(obj):
                    # A held prompt line is someone's prompt, not one Claude Code raised:
                    # it joins the prompts before it, as a typed line does.
                    prompts = []
                    queued = []
                # A local command or its output is nobody's request to Claude: it
                # closes a reply before it, and adds no prompt to the next turn.
                if _ends_without_reply(objs, index):
                    continue
                typed = human_prompt_text(obj)
                if typed:
                    prompts.append(typed)
                held = queued_prompt_text(obj)
                if held:
                    queued.append(held)
            last_at = wall_time(obj) or last_at
            continue

        # assistant line
        # Only a terminal that carried text is a reply; a thinking-only terminal
        # followed by the text is how Claude Code writes every reply.
        if has_terminal and committed_ok and terminal_had_text:
            superseded += 1
        saw_assistant = True
        raw_message = obj.get("message")
        message = raw_message if isinstance(raw_message, dict) else {}

        if obj.get("isApiErrorMessage"):
            # An API-error line means the API call failed. Claude Code may auto-retry
            # and CONTINUE the same turn afterwards, or give up and hand control back
            # to the user — and which it is cannot be known at the instant the error
            # is written. So DON'T eagerly deliver the error as its own completion
            # (the old flush()+emit here did, which both signalled "done" while a
            # retry was still in flight AND — because flush() drops a not-yet-terminal
            # group's `pending` — discarded the work done before the error, then
            # advanced the watermark past it so it never came back).
            #
            # Instead treat the error like any TERMINAL_STOP candidate: record it as
            # the group's committed terminal with ok=False. A later real terminal
            # under the same prompt (the retry succeeded) SUPERSEDES it — its text and
            # uuid overwrite these, so the successful answer is delivered ok=True and
            # the error never surfaces as a completion. Only when the error is the
            # LAST terminal before the next real prompt or EOF — the session is
            # genuinely sitting waiting for input — is it delivered, as a failure
            # result carrying the pre-error `pending` text plus the error message.
            uid = _uuid_of(obj)
            if uid:  # empty uuid can't anchor exactly-once resume (see end_turn note)
                err = _text_of(message) or str(obj.get("error") or "API error")
                committed = "\n".join(pending + [err]) if err else "\n".join(pending)
                terminal_uuid = uid
                has_terminal = True
                committed_ok = False
            continue

        text = _text_of(message)
        if text:
            pending.append(text)

        # An interactive-input tool (AskUserQuestion / ExitPlanMode) hands control
        # back to the user just like end_turn — its result is a human decision that
        # never arrives on its own. Render the question (it lives in the tool_use
        # input, not a text block) and treat the line as a turn completion so the
        # watcher delivers it instead of waiting forever for a tool_result.
        block = _blocking_tool_use_block(message)
        if block is not None:
            rendered = _render_interactive_prompt(block)
            if rendered:
                pending.append(rendered)
            uid = _uuid_of(obj)
            if uid:
                # The ask IS a turn boundary (control returned to the user). Commit
                # the text up to & including it and flush it as its own turn now, so a
                # later continuation's text is never folded in under the ask's anchor.
                # An empty uuid can't anchor resume, so a uuid-less ask is not treated
                # as terminal (see end_turn note below).
                committed = "\n".join(pending)
                terminal_uuid = uid
                has_terminal = True
                committed_ok = True
                flush()

        # str-gate the membership: an unhashable stop_reason would otherwise raise.
        stop_reason = message.get("stop_reason")
        if isinstance(stop_reason, str) and stop_reason in TERMINAL_STOP:
            # Record the terminal but DON'T emit yet — more end_turn segments may
            # follow under the same prompt; emit only at the next boundary / EOF.
            # Snapshot the text COMMITTED up to this terminal so a later non-terminal
            # line's text is not delivered under this anchor (double-send guard).
            # Require a uuid: an empty terminal_uuid can't anchor exactly-once resume
            # (objs_after_uuid treats "" as "no anchor" and returns the whole file,
            # so the drain loop would replay everything and flood the webhook).
            uid = _uuid_of(obj)
            if uid:
                committed = "\n".join(pending)
                terminal_uuid = uid
                has_terminal = True
                terminal_had_text = bool(text)
                # A real terminal SUPERSEDES a preceding API error in this group
                # (the retry succeeded): deliver the successful answer, not a failure.
                committed_ok = True
                filler_after = last_at if _is_no_response_filler(message) else None
        if not _is_no_response_filler(message):
            last_at = wall_time(obj) or last_at

    flush(end_of_read=True)  # emit the final open group if it reached a terminal
    return turns


def _has_stop_records(objs: list[dict]) -> bool:
    return any(obj.get("type") == "system"
               and _system_subtype(obj) in (_STOP_HOOK_SUMMARY, _TURN_DURATION)
               for obj in objs)


def log_shows_turn_in_progress(objs: list[dict]) -> bool:
    """True when the transcript's tail shows Claude still working on a turn.

    This is the send path's source of truth for "busy" (design-10 S1). Busy: a
    prompt with no reply yet (a background task's notification and another session's
    message included: Claude runs a turn on each), a tool call or tool result, a Stop-hook pushback
    Claude has not answered, or a reply whose Stop hooks have not reported yet (in a
    transcript that writes stop records). Not busy: a finished turn, an interrupt, an
    API error, a turn waiting on an interactive-input tool, a local command or its
    output (/clear, /login, `!` bash mode), or nothing at all.

    A transcript cannot show an Esc pressed before Claude wrote anything: it still
    reads as busy. The caller resolves that case from Claude's idle notice (a hook event,
    service/turns.py).
    """
    stop_records = None
    after_summary = False
    for index in range(len(objs) - 1, -1, -1):
        obj = objs[index]
        otype = obj.get("type")
        if not isinstance(otype, str) or _is_skippable(obj):
            continue
        if otype == "system":
            sub = _system_subtype(obj)
            if sub == _TURN_DURATION:
                return False
            if sub == _STOP_HOOK_SUMMARY:
                after_summary = True   # the line before it says whether it was a block
            continue
        raw_msg = obj.get("message")
        msg = raw_msg if isinstance(raw_msg, dict) else {}
        if otype == "user":
            if obj.get("isMeta"):
                if _is_stop_hook_feedback(obj) or is_session_message(obj):
                    return True
                continue
            if after_summary:
                return False
            if _is_interrupt_marker(obj) or _ends_without_reply(objs, index):
                return False
            return True   # a prompt awaiting a reply, or a tool result mid-turn
        if otype == "assistant":
            if after_summary or obj.get("isApiErrorMessage"):
                return False
            if _blocking_tool_use_block(msg) is not None:
                return False
            stop = msg.get("stop_reason")
            if isinstance(stop, str) and stop in TERMINAL_STOP:
                if stop_records is None:
                    stop_records = _has_stop_records(objs)
                return stop_records   # Stop hooks still running
            return True
    return False


def unanswered_prompt_turn(objs: list[dict]) -> Turn | None:
    """The prompt(s) at the transcript's tail that Claude never started on, as an
    interrupted turn anchored on the last of them, or None.

    Claude Code writes nothing when Esc is pressed before Claude has written anything,
    so this shape alone cannot say whether Claude was interrupted or simply has not
    started yet. The caller decides that (quiet transcript, and the screen's status
    row); this only builds the turn to deliver. A tail whose only prompt was raised
    by Claude Code itself (a background task's notification) returns None: nobody
    asked, so nobody is waiting to hear it was cut off. Neither does a local command
    or its output (/clear, /login, `!` bash mode), which Claude never replies to. A
    slash command with no local-command mark around it is a request to Claude (a
    skill), and counts.
    """
    collected: list[dict] = []
    for index in range(len(objs) - 1, -1, -1):
        obj = objs[index]
        otype = obj.get("type")
        if not isinstance(otype, str) or _is_skippable(obj):
            continue
        if otype not in _MESSAGE_TYPES:
            continue
        if otype == "assistant" or _role(obj) != "user":
            break
        if obj.get("isMeta"):
            continue
        if _is_interrupt_marker(obj) or not _is_real_user_prompt(obj):
            break
        if _ends_without_reply(objs, index):
            # A local command or its output (/clear, /login, `!` bash mode): Claude
            # never answers those, so nothing before it is waiting on Claude.
            break
        collected.append(obj)
        if _is_system_sourced_prompt(obj):
            break
    if not collected or _is_system_sourced_prompt(collected[0]):
        return None
    collected.reverse()
    anchor = _uuid_of(collected[-1])
    prompts = tuple(t for t in (human_prompt_text(o) for o in collected
                                if not _is_system_sourced_prompt(o)) if t)
    if not anchor or not prompts:
        return None
    return Turn(terminal_uuid=anchor, text="", prompts=prompts, interrupted=True)


#: An API-error line is a usage-limit refusal when Claude Code names its error so
#: (``"error": "rate_limit"``) or its words name a limit ("You've hit your weekly limit ·
#: resets …", measured on 2.1.332). Claude Code writes the line itself: it is never Claude's
#: reply, so its words cannot be a quote.
_LIMIT_ERRORS = frozenset({"rate_limit"})
_LIMIT_WORDS_RE = re.compile(r"\blimit\b", re.IGNORECASE)


@dataclass(frozen=True)
class LimitRefusal:
    """A prompt the account's usage limit refused: the API-error line's uuid (one per
    refusal), when it was written (epoch seconds, None when the line does not say), and the
    prompt as the transcript holds it (what was pasted or typed)."""

    error_uuid: str
    at: float | None
    prompt: str


def _is_limit_error(obj: dict) -> bool:
    if not obj.get("isApiErrorMessage"):
        return False
    if obj.get("error") in _LIMIT_ERRORS:
        return True
    raw = obj.get("message")
    return bool(_LIMIT_WORDS_RE.search(_text_of(raw if isinstance(raw, dict) else {})))


def limit_refusal(objs: list[dict]) -> LimitRefusal | None:
    """The refusal the transcript ends on, or None: its last message line is an API error
    that names a usage limit, and the prompt it refused is the last real prompt line before
    it (typed, pasted, or one Claude Code held and ran). Once that prompt is sent again, a
    prompt line follows the error and the refusal is no longer at the tail, so it is found
    only until it is answered. A turn opened by Claude Code itself (a background task's
    notice) or a local command has no prompt anyone sent: None."""
    error: dict | None = None
    for index in range(len(objs) - 1, -1, -1):
        obj = objs[index]
        otype = obj.get("type")
        if not isinstance(otype, str) or _is_skippable(obj) or otype not in _MESSAGE_TYPES:
            continue
        if error is None:
            if otype != "assistant" or not _is_limit_error(obj) or not _uuid_of(obj):
                return None
            error = obj
            continue
        if otype == "assistant" or _role(obj) != "user" or obj.get("isMeta"):
            continue
        if _is_interrupt_marker(obj) or not _is_real_user_prompt(obj):
            continue
        if _ends_without_reply(objs, index):
            return None
        text = queued_prompt_text(obj) or (
            "" if _is_system_sourced_prompt(obj) else human_prompt_text(obj))
        if not text:
            return None
        return LimitRefusal(error_uuid=_uuid_of(error), at=wall_time(error), prompt=text)
    return None


@dataclass(frozen=True)
class OpenTurn:
    """The turn the transcript shows open: the line that opened it (None when that line
    is not in the transcript), when it started, and the newest assistant line in it."""

    opener: dict | None
    started_at: float | None
    newest_assistant: dict | None


def _meta_opens_turn(obj: dict) -> bool:
    """An isMeta user line that can open a turn: a message Claude Code hands Claude on
    its own (another session's message, a notification, an auto-continue). Hook feedback
    continues a turn, and the local-command caveat precedes a command Claude never
    answers, so neither opens one."""
    text = line_text(obj).lstrip()
    return bool(text) and not text.startswith((STOP_HOOK_FEEDBACK_PREFIX,
                                               _LOCAL_COMMAND_CAVEAT))


def _ends_reply(obj: dict) -> bool:
    """Whether an assistant line ends a reply: end_turn, an interactive-input tool, or
    an API error. More may follow (a Stop-hook pushback, a retry); then it did not."""
    if obj.get("isApiErrorMessage"):
        return True
    raw = obj.get("message")
    msg = raw if isinstance(raw, dict) else {}
    stop = msg.get("stop_reason")
    if isinstance(stop, str) and stop in TERMINAL_STOP:
        return True
    content = msg.get("content")
    return isinstance(content, list) and any(
        isinstance(b, dict) and b.get("type") == "tool_use"
        and b.get("name") in INTERACTIVE_BLOCK_TOOLS for b in content)


def open_turn(objs: list[dict]) -> OpenTurn | None:
    """The turn the transcript shows open, or None when the last one has ended.

    Whether a turn is open is log_shows_turn_in_progress's answer, the one rule the
    send path, the watcher and session_status use; this only finds what opened it. So
    the two never disagree: a turn that ended on an API error or an interactive-input
    tool is over here too.

    One pass over the lines already read. A real prompt opens a turn (back-to-back
    prompts with no reply between them open the same one, and the newest names it). An
    isMeta message opens one only when no turn is open or the reply before it had ended:
    while a turn runs, Claude Code hands it such messages without opening another. A
    `turn_duration` record, an interrupt marker, or a local command and its output close
    the turn. A Stop-hook pushback, a tool result and a prompt Claude Code takes into the
    running turn (a queue-operation and its attachment) change nothing here. Assistant
    work with no opening line before it is a turn whose opener is not in the transcript.
    """
    if not log_shows_turn_in_progress(objs):
        return None
    opener: dict | None = None
    started_at: float | None = None
    newest: dict | None = None
    is_open = False
    saw_assistant = False
    after_reply = True   # the newest assistant line ended a reply (or there is none)
    for index, obj in enumerate(objs):
        otype = obj.get("type")
        if not isinstance(otype, str) or _is_skippable(obj):
            continue
        if otype == "system":
            if _system_subtype(obj) in (_TURN_DURATION, _LOCAL_COMMAND):
                is_open = False
            continue
        if otype == "assistant":
            if not is_open:
                opener, started_at, is_open = None, wall_time(obj), True
            newest = obj
            saw_assistant = True
            after_reply = _ends_reply(obj)
            continue
        if otype != "user":
            continue
        if obj.get("isMeta"):
            if _meta_opens_turn(obj) and (not is_open or (saw_assistant and after_reply)):
                opener, started_at, newest = obj, wall_time(obj), None
                is_open, saw_assistant, after_reply = True, False, False
            continue
        if _is_interrupt_marker(obj):
            is_open = False
            continue
        if not _is_real_user_prompt(obj):
            continue   # a tool result: the turn goes on
        if _ends_without_reply(objs, index):
            is_open = False
            continue
        if not (is_open and not saw_assistant):
            started_at, newest = wall_time(obj), None
        opener = obj
        is_open, saw_assistant, after_reply = True, False, False
    if not is_open:
        # In progress by the rule above, closed by this scan's reading of the lines:
        # what opened it cannot be told.
        return OpenTurn(None, None, None)
    return OpenTurn(opener, started_at, newest)


def line_text(obj: dict) -> str:
    """The text a transcript line's message carries (its text blocks, or its string
    content), "" for none. Public: turns_view reads the same lines."""
    raw_msg = obj.get("message")
    return _text_of(raw_msg if isinstance(raw_msg, dict) else {})


def wall_time(obj: dict) -> float | None:
    """The epoch seconds of a transcript line's timestamp, or None. Public:
    service/sending.py and turns_view.py read the same lines."""
    raw = obj.get("timestamp")
    if not isinstance(raw, str):
        return None
    try:
        return datetime.fromisoformat(raw.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def seen_until(objs: list[dict], mark: Watermark) -> float | None:
    """When the watcher last saw activity, as the point to resume a new transcript
    after: the newest line timestamp in `objs` (the transcript it is leaving), else the
    watermark's last save; never earlier than the watermark's last forward (re)anchor,
    so history from before a (re)connect is not replayed. None when nothing is known."""
    times = [t for t in (wall_time(o) for o in objs) if t is not None]
    seen = max(times) if times else wall_time({"timestamp": mark.updated_at})
    anchored = wall_time({"timestamp": mark.baselined_at})
    known = [t for t in (seen, anchored) if t is not None]
    return max(known) if known else None


def resume_anchor_on_new_transcript(objs: list[dict], seen: float | None) -> str:
    """Where to resume on a transcript the watcher moves onto (Claude restarted, or the
    pinned file died): after the last line written no later than `seen`, the moment the
    watcher last saw activity. Lines after it happened while the watcher was still on
    the old file, and are delivered; lines up to it are history, and are not replayed.
    With `seen` unknown, it anchors at the end, as a first baseline does.

    Joint test, 2026-09-17: anchoring at the end skipped the reply to a prompt that a
    restarted Claude answered in its new transcript before the watcher moved over.
    Returns a line uuid for objs_after_uuid ("" means from the start).
    """
    if seen is None:
        turns = extract_completed_turns(objs)
        return turns[-1].terminal_uuid if turns else ""
    anchor = ""
    for obj in objs:
        when = wall_time(obj)
        if when is not None and when > seen:
            break
        uid = obj.get("uuid")
        if isinstance(uid, str) and uid:
            anchor = uid
    return anchor


# Clock skew allowed between the MCP host and the dev container when deciding a
# transcript line was written after a send.
_ECHO_SKEW_S = 5.0


def prompt_index_since(objs: list[dict], text: str, sent_at: float) -> int | None:
    """Index of the latest line showing `text` arrived at or after `sent_at` (epoch s).

    A prompt reaches the transcript as a `user` line, or, when it was pasted while
    Claude was working, only as a `queue-operation` enqueue carrying its text (Claude
    Code then answers it inside the running turn). Matching is whitespace-insensitive.
    A matching line with no readable timestamp counts: it cannot be shown older.
    """
    want = normalize_prompt(text)
    for index in range(len(objs) - 1, -1, -1):
        obj = objs[index]
        otype = obj.get("type")
        if otype == "queue-operation":
            content = obj.get("content")
            seen = isinstance(content, str) and normalize_prompt(content) == want
        elif otype == "user" and not obj.get("isMeta"):
            raw_msg = obj.get("message")
            msg = raw_msg if isinstance(raw_msg, dict) else {}
            # A pasted slash command is transcribed as wrapper tags; compare its
            # rendered `/name args` form too.
            seen = want in (normalize_prompt(_text_of(msg)),
                            normalize_prompt(human_prompt_text(obj)))
        else:
            continue
        if seen:
            wall = wall_time(obj)
            if wall is None or wall >= sent_at - _ECHO_SKEW_S:
                return index
    return None


def objs_after_uuid(objs: list[dict], last_delivered_uuid: str | None) -> list[dict] | None:
    """Return the transcript objects strictly AFTER the line whose uuid matches.

    Resume is anchored on the last-delivered *line* uuid, not on a coalesced
    Turn's terminal uuid. That matters because coalescing is not stable across
    appends: an end_turn that was a group's terminal when delivered can later be
    absorbed into a larger group with a different terminal. A line uuid, by
    contrast, is append-only and always present, so it is a stable resume point.

    Returns:
      - all objs when last_delivered_uuid is falsy (no anchor yet);
      - objs after the matching line otherwise;
      - None when the anchor line is absent — a torn/partial mirror read (or a
        wrong file): the caller must NOT treat the whole file as new (that was
        the replay bug); skip this pass and retry.
    """
    if not last_delivered_uuid:
        return list(objs)
    for i, obj in enumerate(objs):
        if str(obj.get("uuid", "")) == last_delivered_uuid:
            return objs[i + 1:]
    return None


# --- retry schedule (MCP-18) -------------------------------------------------

def delay_for_attempt(attempt: int, *, cap: float = 60.0) -> float:
    """Bounded exponential backoff: 0, 2, 4, 8, 16, 32, 60, 60, ... seconds.

    attempt 0 is the immediate first try (no delay). Capped at `cap`.
    """
    if attempt <= 0:
        return 0.0
    return float(min(2 ** attempt, cap))


# --- durable high-water mark (MCP-17) ----------------------------------------

@dataclass
class Watermark:
    """Per-(session, conversation_id) delivery position. Persisted across restarts."""

    session: str
    conversation_id: str
    session_id: str = ""          # active transcript file stem (sessionId)
    # Diagnostic/informational only: the byte length observed at the last save.
    # Resume is anchored on last_delivered_uuid (line-stable under coalescing), so
    # this offset is written for debugging but never read to make a delivery decision.
    byte_offset: int = 0
    last_delivered_uuid: str = ""  # terminal assistant uuid last delivered
    # Loop-guard state (durable across MCP restart): the count of consecutive
    # deliveries and the wall-clock time of the last one. A genuinely IDLE gap
    # (the orchestrator stopped driving — far longer than any single turn) or a
    # person's prompt resets the count; a slow turn does NOT — those slow-turn gaps
    # are exactly what let the 019f1fde runaway dodge the old rate-based guard. See
    # the loop guard in service.delivery._drain_once_body.
    consecutive_deliveries: int = 0
    # Every delivery since the last idle gap, whatever its prompt's origin: the
    # backstop for a runaway whose prompts were misread as typed at the terminal.
    deliveries_since_idle: int = 0
    last_delivery_at: float = 0.0
    updated_at: str = ""
    # When a watcher last (re)anchored forward on this conversation (connect, restart,
    # re-watch). Moving onto a new transcript never resumes before it, so nothing
    # written before the orchestrator (re)connected is replayed (MCP-17).
    baselined_at: str = ""

    def to_json(self) -> str:
        return json.dumps(asdict(self), separators=(",", ":"))


def now_iso() -> str:
    """UTC timestamp in the form aidc's stored state documents carry. Public: the service
    modules (service/sending.py, service/delivery.py) stamp the same documents."""
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def slug(value: str) -> str:
    """Filesystem-safe token for a session name in a file name (the screen captures kept
    for debugging under watcher-state/screens/; state itself is rows of the store)."""
    return "".join(c if (c.isalnum() or c in "-_.") else "_" for c in value)


def _watermark_key(session: str, conversation_id: str) -> str:
    return state_store.key_of(session, conversation_id)


def watermark_exists(base_dir: Path, session: str, conversation_id: str) -> bool:
    """True once a mark has been persisted for this (session, conversation).

    Used to distinguish a first-ever watch (which must baseline forward-only, so
    pre-existing transcript history is not replayed) from a resume (which picks
    up where it left off — survives MCP restart)."""
    return state_store.for_dir(base_dir).get(
        "watermarks", _watermark_key(session, conversation_id)) is not None


def load_watermark(base_dir: Path, session: str, conversation_id: str) -> Watermark:
    """Load the persisted mark, or a fresh zero mark if none/corrupt."""
    try:
        stored = state_store.for_dir(base_dir).get(
            "watermarks", _watermark_key(session, conversation_id))
        if not isinstance(stored, dict):
            raise TypeError("no watermark")
        data: dict[str, Any] = stored
        return Watermark(
            session=session,
            conversation_id=conversation_id,
            session_id=str(data.get("session_id", "")),
            byte_offset=int(data.get("byte_offset", 0)),
            last_delivered_uuid=str(data.get("last_delivered_uuid", "")),
            consecutive_deliveries=int(
                # Back-compat: pre-rename watermarks stored this as
                # ``fast_consecutive``; honor it so a deploy mid-incident does not
                # silently reset a latched run and let another cap's worth through.
                data.get("consecutive_deliveries", data.get("fast_consecutive", 0))
            ),
            deliveries_since_idle=int(data.get("deliveries_since_idle", 0)),
            last_delivery_at=float(data.get("last_delivery_at", 0.0)),
            updated_at=str(data.get("updated_at", "")),
            baselined_at=str(data.get("baselined_at", "")),
        )
    except (ValueError, TypeError):
        return Watermark(session=session, conversation_id=conversation_id)


def save_watermark(base_dir: Path, mark: Watermark) -> None:
    """Persist the mark; returns once it is committed (store.py)."""
    mark.updated_at = now_iso()
    state_store.for_dir(base_dir).put(
        "watermarks", _watermark_key(mark.session, mark.conversation_id), asdict(mark),
        session=mark.session, conversation_id=mark.conversation_id)


# --- durable delivery ledger (structural exactly-once at the POST boundary) --
#
# The watermark answers "where do I resume reading"; it is best-effort and has
# a long history of subtle bugs (mtime-flap rotation, torn-read rewind, reconnect
# catch-up, retry storms) that each re-surfaced an already-delivered turn and
# replayed it to the orchestrator — the recurring meltdown. Fixing those causes
# one at a time is whack-a-mole: the delivery path trusts the watermark for
# SAFETY, and the watermark has many ways to be wrong.
#
# The ledger decouples safety from the watermark. It is the durable set of
# content fingerprints CONFIRMED delivered to a (session, conversation). The
# drain consults it right before every POST and refuses to send a fingerprint it
# already holds. So exactly-once becomes a property of the delivery boundary
# itself, independent of the watermark: even if a watermark bug re-surfaces a
# turn, the ledger drops it before it reaches the orchestrator. The watermark bugs
# degrade from "double-deliver and poison the agent" to "waste a disk read".
#
# Growth: one row of the store's `deliveries` table per delivered turn, bounded per
# conversation by its turn count; the table accumulates across conversations like the
# watermarks (neither is evicted). A conversation's ledger is read through its own index
# (store.LEDGER_INDEX), so a read costs that conversation's rows, not the table's. A
# future janitor sweep can drop ledgers for conversations no longer watched.

def content_fingerprint(text: str) -> str:
    """Stable idempotency key for a deliverable turn: sha256 of its exact text.

    Content — not uuid — is the key so a turn re-emitted under a DIFFERENT uuid
    (coalescing picking a new terminal, a re-extraction after a rewind) is still
    recognized as the same message. The same words said again in answer to another
    prompt are another reply: ledger_fingerprint tells the two apart.
    """
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def delivery_fingerprint(turn: Turn) -> str:
    """The delivery-ledger key for a turn.

    A reply is keyed on its text (content_fingerprint). An interrupt is keyed on its
    marker line too: two interrupts often carry the same text (frequently none), and
    each is a separate event the orchestrator must hear about. The marker's uuid is
    append-only, so a re-read of the same interrupt still dedups.
    """
    if turn.interrupted:
        return content_fingerprint(f"interrupted\n{turn.terminal_uuid}\n{turn.text}")
    return content_fingerprint(turn.text)


@dataclass(frozen=True)
class Opener:
    """The prompt a turn answers: `key` names it ("" when the transcript shows none), `at` is
    when it was written (epoch seconds, None when the line does not say)."""

    key: str = ""
    at: float | None = None


def opener_of(objs: list[dict], terminal_uuid: str) -> Opener:
    """The prompt the turn ending on line `terminal_uuid` answers: the last one written before
    that line, by a person or by the MCP. `objs` is the whole transcript, never the unread tail:
    a turn read again from another place, or with another last line, still has the same one. A
    background task's notification, hook feedback or a local command is not a prompt, so a turn
    one of them opened answers the prompt before it.

    The key is the line's time and words, which a copy of it in another transcript keeps; its
    uuid when it has no time."""
    end = next((i for i in range(len(objs) - 1, -1, -1)
                if _uuid_of(objs[i]) == terminal_uuid), None)
    for index in range(-1 if end is None else end, -1, -1):
        obj = objs[index]
        if obj.get("type") != "user" or _is_skippable(obj):
            continue
        words = human_prompt_text(obj) or queued_prompt_text(obj)
        if not words or _ends_without_reply(objs, index):
            continue
        at = wall_time(obj)
        named = str(obj["timestamp"]) if at is not None else _uuid_of(obj)
        return Opener(content_fingerprint(f"{named}\n{normalize_prompt(words)}"), at)
    return Opener()


#: how much later than a ledger entry of the old form (which names no prompt) a prompt must have
#: been written to be another one: the two times come from two clocks. Within it the reply counts
#: as delivered, as it did before.
_OLD_ENTRY_SLACK_S = 30.0


def ledger_fingerprint(base_dir: Path, session: str, conversation_id: str, turn: Turn,
                       opener: Opener, *, claim: bool = False) -> str:
    """The delivery ledger's key for `turn` in this conversation (MCP-50).

    The first reply with some words is keyed on the words alone (delivery_fingerprint), as
    every entry was before, and the prompt it answers is kept beside it (`reply_openers`). The
    same words in answer to another prompt are another reply, keyed on both; in answer to the
    same prompt they are the same reply, read again. An entry of the old form names no prompt:
    a reply is another one only when its prompt was written after the entry was.

    `claim` keeps the prompt for words nobody has used yet: set just before the first attempt
    to deliver, so the key, and the delivery_id made from it, stay this reply's own even when
    that attempt fails."""
    words = delivery_fingerprint(turn)
    if turn.interrupted or not opener.key:
        return words
    store = state_store.for_dir(base_dir)
    row = state_store.key_of(session, conversation_id, words)
    kept = store.get("reply_openers", row)
    if isinstance(kept, dict) and isinstance(kept.get("opener"), str):
        same = kept["opener"] == opener.key
    else:
        entered = store.ledger_entered_at(session, conversation_id, words)
        same = (entered is None or opener.at is None
                or opener.at <= entered + _OLD_ENTRY_SLACK_S)
        if entered is None and claim:
            store.put("reply_openers", row, {"opener": opener.key}, session=session,
                      conversation_id=conversation_id)
    return words if same else content_fingerprint(f"{words}\n{opener.key}")


def load_delivered(base_dir: Path, session: str, conversation_id: str) -> set[str]:
    """The set of confirmed-delivered content fingerprints for this conversation
    (empty when nothing was delivered yet)."""
    return state_store.for_dir(base_dir).ledger(session, conversation_id)


def record_delivered(base_dir: Path, session: str, conversation_id: str,
                     fingerprint: str) -> None:
    """Record one confirmed-delivered fingerprint in the durable ledger; returns once it
    is committed. Called ONLY after a 2xx ack, so a turn that failed delivery or was
    dead-lettered is never recorded and stays eligible for a later resend."""
    state_store.for_dir(base_dir).ledger_add(session, conversation_id, fingerprint)


# --- injected-prompt record (terminal-typed prompt attribution) ---------------
#
# A person attached to the session's tmux window can type a prompt straight into
# Claude, and the reply is delivered over the same webhook as a reply to a prompt
# the orchestrator sent. In the transcript the two are indistinguishable (see
# human_prompt_text), so the orchestrator received answers to questions it never
# asked and could not tell where they came from. The watcher therefore records
# every prompt the MCP itself injects, and at delivery time any prompt on the
# turn that is NOT in that record was typed at the terminal — its text is
# prepended to the delivered content so the reply reads in context.
#
# Keyed by normalized text (whitespace-collapsed), not by uuid: the MCP never
# learns the uuid of the line its paste produced. Verified 2026-09-11 against a
# live transcript that a pasted prompt is transcribed byte-for-byte. Durable on
# disk (sibling of the watermark) so an MCP restart between a send and its reply
# does not mislabel the orchestrator's own prompt as the person's. Bounded by
# count and age: an entry that never matched (a dead-lettered paste) must not
# linger forever and swallow a person later typing the same words.

_SENT_PROMPTS_MAX = 200
# The same age holds for a held entry (hold_sent_entry), on purpose. A held paste is taken
# only when the turn it was queued behind ends and Claude Code writes it as a "queued" prompt
# line, and a turn has no bound (hours of work), nor does the send queue give up on a prompt;
# a shorter age would drop the entry before its line comes and credit the MCP's own prompt to
# a person. What is left: one Claude Code answered inside the running turn is never taken, and
# until it ages out a person's queued line (typed while Claude works) with the very same words
# would take it, newest first. Typed lines at the prompt never take a held entry.
_SENT_PROMPTS_TTL_S = 24 * 3600.0


def normalize_prompt(text: str) -> str:
    """The form in which a transcribed prompt is compared with sent text. The paste
    path folds newlines to spaces and Claude Code trims, and it may wrap a paste in
    `<pasted_content>` tags (unwrap_paste); runs of whitespace and that wrapper are
    the expected differences between what was sent and what was transcribed. Every
    comparison of the two goes through here: the send record's fingerprint, the
    echo hold (prompt_index_since) and, via human_prompt_text, a turn's prompts."""
    return " ".join(unwrap_paste(text).split())


def prompt_fingerprint(text: str) -> str:
    return hashlib.sha256(normalize_prompt(text).encode("utf-8")).hexdigest()


def _load_sent_prompts(base_dir: Path, session: str, now: float) -> list[dict]:
    """Entries as ``[{"fp": <sha256>, "at": <epoch>, "by": <sent_by>}]``, expired
    ones dropped; "by" is "" for the caller's own prompt and for an entry written
    before it existed. The record is per session (not per conversation): a session has
    one tmux pane, and whichever conversation watches it needs the same answer. A
    missing or malformed record is empty (never raises)."""
    data = state_store.for_dir(base_dir).get("sent_prompts", session)
    if not isinstance(data, list):
        return []
    out: list[dict] = []
    for e in data:
        if not (isinstance(e, dict) and isinstance(e.get("fp"), str)):
            continue
        try:
            at = float(e.get("at", 0.0))
        except (TypeError, ValueError):
            continue
        if now - at <= _SENT_PROMPTS_TTL_S:
            by = e.get("by")
            entry = {"fp": e["fp"], "at": at, "by": by if isinstance(by, str) else ""}
            batch = _valid_batch(e.get("batch"))
            if batch:
                entry["batch"] = batch
            if e.get("held") is True:
                entry["held"] = True
            out.append(entry)
    return out


#: What a batch records about each prompt in it, and what the reply callback's
#: ``prompts`` carries.
BATCH_PROMPT_KEYS = ("prompt_id", "sent_by", "conversation_id")


def _valid_batch(raw: object) -> dict | None:
    """A send record's or origin record's ``batch`` as ``{"pasted_at": str,
    "prompts": [{"prompt_id", "sent_by", "conversation_id"}]}`` (and a prompt's
    "request_key" when its sender gave one), or None when it is missing or not that shape
    (an entry written before batches existed)."""
    if not isinstance(raw, dict) or not isinstance(raw.get("pasted_at"), str):
        return None
    prompts = raw.get("prompts")
    if not isinstance(prompts, list):
        return None
    clean = []
    for p in prompts:
        if not (isinstance(p, dict) and isinstance(p.get("prompt_id"), str)):
            return None
        entry = {k: p[k] if isinstance(p.get(k), str) else "" for k in BATCH_PROMPT_KEYS}
        if isinstance(p.get("request_key"), str) and p["request_key"]:
            entry["request_key"] = p["request_key"]
        clean.append(entry)
    return {"pasted_at": raw["pasted_at"], "prompts": clean}


def _save_sent_prompts(base_dir: Path, session: str, entries: list[dict]) -> None:
    state_store.for_dir(base_dir).put("sent_prompts", session, entries, session=session)


#: The origins a turn's prompt can have (``Turn.prompt_origin``), "" aside.
PROMPT_ORIGINS = ("terminal", "person", "orchestrator")


def record_prompt_origin(base_dir: Path, session: str, origin: str, *, sent_by: str = "",
                         batch: dict | None = None, now_fn=time.time) -> None:
    """Remember whose prompt ``session``'s latest prompted turn answered (one of
    PROMPT_ORIGINS, and for "person" who sent it), and the pasted batch it answered
    (see _valid_batch; None when no batch of the MCP's opened it), so a continuation
    of that turn can say so. Per session, like the send record."""
    record: dict = {"origin": origin, "sent_by": sent_by, "at": now_fn()}
    if batch:
        record["batch"] = batch
    state_store.for_dir(base_dir).put("prompt_origins", session, record, session=session)


def last_prompt_batch(base_dir: Path, session: str) -> dict | None:
    """The pasted batch ``session``'s latest prompted turn answered, or None (none on
    record, or a malformed one; never raises)."""
    data = state_store.for_dir(base_dir).get("prompt_origins", session)
    return _valid_batch(data.get("batch")) if isinstance(data, dict) else None


def last_prompt_origin(base_dir: Path, session: str) -> tuple[str, str]:
    """Whose prompt ``session``'s latest prompted turn answered, and who sent it
    when that was a person: ("", "") when none is on record, or a malformed one (never
    raises)."""
    data = state_store.for_dir(base_dir).get("prompt_origins", session)
    if not isinstance(data, dict) or data.get("origin") not in PROMPT_ORIGINS:
        return "", ""
    sent_by = data.get("sent_by") if data["origin"] == "person" else ""
    return data["origin"], sent_by if isinstance(sent_by, str) else ""


# --- provenance header (design-10 S8) ----------------------------------------------
#
# A pasted prompt and a typed one look the same to the session's Claude, which then
# reads an orchestrator's or a person's send as its own person typing at the terminal.
# So every prompt aidc pastes for a caller opens with one line saying who sent it.
# It is one line, joined to the text by a space: the paste is not bracketed, so a
# newline in it would submit the header alone.

SENDER_LABEL_MAX = 120
PROVENANCE_OPENER = "[Sent through aidc by "
_PROVENANCE_CLOSER = ". Not typed at this terminal.] "
# Text Claude Code reads as a command rather than a prompt (a slash command, a shell
# line). A header in front would turn it into a prompt, so it goes in as given.
_COMMAND_PREFIXES = ("/", "!")


def clean_sender_label(label: str | None) -> str:
    """A caller's sender label as the header carries it: one line, no brackets (which
    would let a label close the header early and write text after it), at most
    SENDER_LABEL_MAX characters."""
    text = " ".join((label or "").replace("[", " ").replace("]", " ").split())
    return text[:SENDER_LABEL_MAX].rstrip()


def provenance_header(sender_label: str, sent_by: str, conversation_id: str) -> str:
    """The line that opens a prompt aidc pastes: who sent it, from which conversation."""
    sender = (clean_sender_label(sender_label)
              or ("a person, through the orchestrator" if sent_by else "the orchestrator"))
    conversation = f", from conversation {conversation_id}" if conversation_id else ""
    return f"{PROVENANCE_OPENER}{sender}{conversation}{_PROVENANCE_CLOSER.rstrip()}"


def frame_prompt(text: str, *, sender_label: str = "", sent_by: str = "",
                 conversation_id: str = "") -> str:
    """`text` (already one line) as aidc pastes it: the provenance header, a space,
    then the text as given. A command (a leading "/" or "!") is not framed, and nor is
    an empty prompt, which would otherwise submit a turn holding only the header."""
    if not text.strip() or text.startswith(_COMMAND_PREFIXES):
        return text
    return f"{provenance_header(sender_label, sent_by, conversation_id)} {text}"


def unframed(text: str) -> str:
    """`text` without a provenance header in front, for showing what a turn is about
    (working_on). Text that does not open with one comes back as it is."""
    if text.startswith(PROVENANCE_OPENER):
        end = text.find(_PROVENANCE_CLOSER)
        if end != -1:
            return text[end + len(_PROVENANCE_CLOSER):]
    return text


# --- persisted send queue (design-10 S4, MCP-30) -----------------------------------
#
# Prompts accepted for a session and not yet pasted. A persisted format locks in a
# schema, so it answers only the questions its readers ask: the MCP on restart (which
# prompts to resume, for which session, in what order), session_status (since when
# each has waited, why, how many pastes failed), and a person reading
# watcher-state/ after an incident (the same, in plain JSON).

@dataclass
class QueuedPrompt:
    text: str
    enqueued_at: str
    paste_attempts: int = 0
    waiting_reason: str = ""
    # The conversation that sent it, so a prompt that can never be pasted is reported
    # back there instead of vanishing ("" when it came with no webhook).
    conversation_id: str = ""
    # The session's instance id when it was accepted (see service.turns.session_instance), so a
    # session killed and re-created under the same name is not handed the old
    # session's prompts, while one upgraded in place keeps them.
    session_instance: str = ""
    # True once its conversation has been told the prompt is still waiting, so it is
    # told once, across restarts too.
    waiting_notified: bool = False
    # session_send's ``sent_by``: the person the caller sent it for, "" for the
    # caller's own prompt. Recorded with the paste, so the reply says whose it is.
    sent_by: str = ""
    # session_send's ``sender_label``, cleaned: who the provenance header names.
    sender_label: str = ""
    # What is pasted: `text` with its provenance header (design-10 S8), made once when
    # the prompt is accepted. `text` stays the caller's prompt, for every preview,
    # notice and dead letter. "" pastes `text` as it is (a prompt made before the
    # header, or already in the input box unframed). Read it through paste().
    paste_text: str = ""
    # Stable id session_send returns, so the caller can cancel this prompt alone
    # (session_queue_cancel) and match it to the reply that answers it.
    prompt_id: str = field(default_factory=lambda: new_prompt_id())
    # True while this prompt is part of a batch pasted into Claude's input box and not
    # yet submitted (service.state.unsubmitted_paste). Persisted so that, after an aidc-mcp
    # restart, the batch is still the session's: the drainer submits it as it is, and a
    # cancel of it is "already pasted" rather than taking back text left in the box.
    in_box: bool = False
    # session_send's ``request_key``: the caller's own name for this send, so the same
    # one sent again runs nothing ("" when it gave none).
    request_key: str = ""

    def paste(self) -> str:
        """The text that goes into the pane, and that the send record, the echo hold
        and an unsubmitted paste are matched against."""
        return self.paste_text or self.text

    def batch_entry(self) -> dict[str, str]:
        """What a batch records about this prompt, and the reply callback's
        ``prompts`` carries (BATCH_PROMPT_KEYS, and its request_key when it has one)."""
        return {"prompt_id": self.prompt_id, "sent_by": self.sent_by,
                "conversation_id": self.conversation_id,
                **({"request_key": self.request_key} if self.request_key else {})}


def new_prompt_id() -> str:
    """A fresh prompt id: "p-" and 16 hex digits, unique for any practical queue."""
    return "p-" + os.urandom(8).hex()


def save_send_queue(base_dir: Path, session: str, prompts: Sequence[QueuedPrompt]) -> None:
    """Persist the session's queue (design 10 S4's object); returns once it is committed.
    An empty queue removes the row, so a stored queue always means prompts are waiting."""
    store = state_store.for_dir(base_dir)
    if not prompts:
        store.delete("send_queues", session)
        return
    store.put("send_queues", session,
              {"session": session, "updated_at": now_iso(),
               "prompts": [asdict(q) for q in prompts]}, session=session)


def has_send_queue(base_dir: Path, session: str) -> bool:
    """Whether a queue is stored for `session` (prompts are waiting)."""
    return state_store.for_dir(base_dir).get("send_queues", session) is not None


def _persisted_paste_text(entry: dict) -> str:
    """A persisted prompt's paste_text. An entry this version wrote has the key; one
    without it was queued before the provenance header existed and is framed now,
    unless it already sits in Claude's input box unframed (submitted as it stands)."""
    if "paste_text" in entry:
        return str(entry["paste_text"])
    if entry.get("in_box") is True:
        return ""
    return frame_prompt(str(entry["text"]), sent_by=str(entry.get("sent_by", "")),
                        conversation_id=str(entry.get("conversation_id", "")))


def load_send_queues(base_dir: Path) -> tuple[dict[str, list[QueuedPrompt]], list[str]]:
    """Every persisted queue as {session: prompts}, plus the sessions whose stored queue
    could not be read (left in place, for a person to look at)."""
    queues: dict[str, list[QueuedPrompt]] = {}
    unreadable: list[str] = []
    for row in state_store.for_dir(base_dir).rows("send_queues"):
        data = row.document
        try:
            session = data["session"]
            prompts = [QueuedPrompt(text=str(e["text"]),
                                    enqueued_at=str(e.get("enqueued_at", "")),
                                    paste_attempts=int(e.get("paste_attempts", 0)),
                                    waiting_reason=str(e.get("waiting_reason", "")),
                                    conversation_id=str(e.get("conversation_id", "")),
                                    session_instance=str(e.get("session_instance", "")),
                                    waiting_notified=e.get("waiting_notified") is True,
                                    sent_by=str(e.get("sent_by", "")),
                                    sender_label=str(e.get("sender_label", "")),
                                    paste_text=_persisted_paste_text(e),
                                    prompt_id=str(e.get("prompt_id") or new_prompt_id()),
                                    in_box=e.get("in_box") is True,
                                    request_key=str(e.get("request_key", "")))
                       for e in data["prompts"]]
            if not isinstance(session, str) or not session:
                raise ValueError("no session")
        except (ValueError, TypeError, KeyError, RecursionError):
            unreadable.append(row.key)
            continue
        if prompts:
            queues[session] = prompts
    return queues, unreadable

# --- persisted webhooks (MCP-34) ------------------------------------------------
#
# Which conversation a session's replies go to. The watcher that delivers them runs in
# memory, and a prompt that outlives an aidc-mcp restart may never be followed by the
# session_send that would re-open it, so its reply would be produced and dropped.
# Readers: the MCP on start (which watchers to resume), and a person inspecting
# watcher-state/. Written when a watcher opens, removed on session_unwatch.

def save_watch(base_dir: Path, session: str, conversation_id: str, callback_base: str, *,
               session_instance: str = "") -> None:
    state_store.for_dir(base_dir).put(
        "watches", session,
        {"session": session, "conversation_id": conversation_id,
         "callback_base": callback_base, "session_instance": session_instance,
         "updated_at": now_iso()}, session=session)


def has_watch(base_dir: Path, session: str) -> bool:
    """Whether a webhook is stored for `session`."""
    return state_store.for_dir(base_dir).get("watches", session) is not None


def remove_watch(base_dir: Path, session: str) -> None:
    state_store.for_dir(base_dir).delete("watches", session)


def load_watches(base_dir: Path) -> tuple[list[dict[str, str]], list[str]]:
    """Every persisted webhook as {session, conversation_id, callback_base,
    session_instance}, plus the sessions whose stored webhook could not be read (left in
    place). `session_instance` is "" when it could not be read when the watch was saved."""
    watches: list[dict[str, str]] = []
    unreadable: list[str] = []
    for row in state_store.for_dir(base_dir).rows("watches"):
        data = row.document
        try:
            entry = {k: data[k] for k in ("session", "conversation_id", "callback_base")}
            if not all(isinstance(v, str) and v for v in entry.values()):
                raise ValueError("incomplete watch")
            instance = data.get("session_instance", "")
            entry["session_instance"] = instance if isinstance(instance, str) else ""
        except (ValueError, TypeError, KeyError, RecursionError):
            unreadable.append(row.key)
            continue
        watches.append(entry)
    return watches, unreadable


def record_sent_prompt(base_dir: Path, session: str, text: str, *, sent_by: str = "",
                       batch: dict | None = None, now_fn=time.time) -> None:
    """Remember that the MCP injected ``text`` into ``session``'s pane, for the
    person ``sent_by`` names ("" when it is the caller's own), and the batch of
    prompts the paste carried (``{"pasted_at", "prompts"}``, see _valid_batch), which
    the reply is matched back to. Call only after the paste succeeded, so a prompt
    that never reached Claude is not on record to mis-claim a person's identical
    words later."""
    now = now_fn()
    entries = _load_sent_prompts(base_dir, session, now)
    entry: dict = {"fp": prompt_fingerprint(text), "at": now, "by": sent_by}
    if batch:
        entry["batch"] = batch
    entries.append(entry)
    del entries[:-_SENT_PROMPTS_MAX]
    _save_sent_prompts(base_dir, session, entries)


def sent_prompts_remaining(base_dir: Path, session: str, *, now_fn=time.time) -> int:
    """Live (unexpired) entries still waiting to be matched — the health signal
    for the record: a count that only grows while replies keep arriving means
    matching has drifted (every reply then goes out under the terminal note)."""
    return sum(1 for e in _load_sent_prompts(base_dir, session, now_fn()) if not e.get("held"))


def hold_sent_entry(base_dir: Path, session: str, text: str, *,
                    now_fn=time.time) -> dict | None:
    """The entry ``text`` matches, as take_sent_entry finds it, now marked held: Claude
    Code took the paste while a turn ran, so it reaches the transcript only as a
    queue-operation, or as a later prompt line marked promptSource "queued". Such a line
    then takes the entry (take_sent_entry ``held``), and no typed line can: the same
    words typed by a person later are not the MCP's. None when nothing matches."""
    now = now_fn()
    entries = _load_sent_prompts(base_dir, session, now)
    fp = prompt_fingerprint(text)
    for e in entries:
        if e["fp"] == fp and not e.get("held"):
            e["held"] = True
            _save_sent_prompts(base_dir, session, entries)
            return e
    return None


def take_sent_prompt(base_dir: Path, session: str, text: str, *,
                     now_fn=time.time) -> str | None:
    """Who sent ``text`` when it matches a prompt the MCP injected into
    ``session`` (its ``sent_by``, "" for the caller's own), the entry then
    removed; None when it matches none, so a person typed it at the terminal.
    Removes ONE entry per call so the orchestrator sending the same words twice
    ("continue") is matched twice, and a person typing those words a third time
    is not."""
    entry = take_sent_entry(base_dir, session, text, now_fn=now_fn)
    return None if entry is None else entry["by"]


def take_sent_entry(base_dir: Path, session: str, text: str, *, held: bool = False,
                    now_fn=time.time) -> dict | None:
    """take_sent_prompt, returning the whole entry: ``by``, and ``batch`` when the
    paste carried one. An entry Claude Code held (hold_sent_entry) is matched only for a
    held prompt line (``held``), and first then, the newest first: an older held entry may
    be one Claude Code answered inside a running turn, which no line ever takes; a typed
    prompt line never takes one."""
    now = now_fn()
    entries = _load_sent_prompts(base_dir, session, now)
    fp = prompt_fingerprint(text)
    order = ([i for i in reversed(range(len(entries))) if entries[i].get("held")]
             + [i for i, e in enumerate(entries) if not e.get("held")]) if held \
        else [i for i, e in enumerate(entries) if not e.get("held")]
    for i in order:
        e = entries[i]
        if e["fp"] == fp:
            del entries[i]
            _save_sent_prompts(base_dir, session, entries)
            return e
    return None


# --- joined batches ------------------------------------------------------------
#
# A prompt pasted into a running turn (session_send deliver="join") is answered inside
# that turn, which opened with prompts of its own. Its batch waits here, per session,
# until the watcher delivers the next reply, which names it after the turn's own.

def record_joined_batch(base_dir: Path, session: str, batch: dict) -> None:
    """Remember a joined prompt's batch for the next delivered reply."""
    valid = _valid_batch(batch)
    if not valid:
        return
    pending = take_joined_batches(base_dir, session, remove=False)
    pending.append(valid)
    state_store.for_dir(base_dir).put("joined_batches", session,
                                      pending[-_SENT_PROMPTS_MAX:], session=session)


def take_joined_batches(base_dir: Path, session: str, *, remove: bool = True) -> list[dict]:
    """The joined batches waiting for a reply, oldest first, removed unless
    ``remove`` is False. A missing or malformed record is none (never raises on read)."""
    store = state_store.for_dir(base_dir)
    data = store.get("joined_batches", session)
    out = [b for b in (_valid_batch(x) for x in data) if b] if isinstance(data, list) else []
    if remove and out:
        store.delete("joined_batches", session)
    return out


# --- pasted prompt ids ----------------------------------------------------------
#
# Which prompt ids have been pasted, and when, so session_queue_cancel answers a
# prompt that already went in "too late" rather than "unknown", across a restart too.
# Per session, newest last, capped.

_PASTED_IDS_MAX = 500


def _load_pasted_ids(base_dir: Path, session: str) -> list[dict]:
    data = state_store.for_dir(base_dir).get("pasted_ids", session)
    if not isinstance(data, list):
        return []
    return [e for e in data if isinstance(e, dict) and isinstance(e.get("id"), str)
            and isinstance(e.get("at"), str)]


def record_pasted_ids(base_dir: Path, session: str, prompt_ids: Sequence[str],
                      pasted_at: str) -> None:
    """Remember that these prompts were pasted at ``pasted_at``."""
    if not prompt_ids:
        return
    entries = _load_pasted_ids(base_dir, session)
    entries.extend({"id": i, "at": pasted_at} for i in prompt_ids)
    del entries[:-_PASTED_IDS_MAX]
    state_store.for_dir(base_dir).put("pasted_ids", session, entries, session=session)


def pasted_at_of(base_dir: Path, session: str, prompt_id: str) -> str:
    """When the prompt ``prompt_id`` was pasted into ``session``, or "" when it is
    not on record (never raises)."""
    for e in reversed(_load_pasted_ids(base_dir, session)):
        if e["id"] == prompt_id:
            return e["at"]
    return ""


# --- request keys (MCP-49) --------------------------------------------------------
#
# What became of each prompt sent with a request_key, so the same key sent again runs
# nothing and session_send_status can answer, across a restart too. A prompt still
# waiting is told by the queue, which holds its key; a row is written once the prompt
# leaves it. One row per key, kept like the delivery ledger; a row names its session's
# instance, so a session created again under the name starts with none.

def record_request(base_dir: Path, session: str, prompt: QueuedPrompt, fate: str,
                   at: str) -> None:
    """What became of ``prompt``, sent with a request_key: "pasted", "cancelled" or
    "dropped" at ``at``; "" when it is about to go in, so a server that stops there
    leaves "it may have gone in" on record rather than nothing."""
    state_store.for_dir(base_dir).put(
        "request_keys", state_store.key_of(session, prompt.request_key),
        {"prompt_id": prompt.prompt_id, "fp": prompt_fingerprint(prompt.text),
         "session_instance": prompt.session_instance, "sent_at": prompt.enqueued_at,
         "fate": fate, "at": at}, session=session)


def load_request(base_dir: Path, session: str, request_key: str) -> dict | None:
    """The row record_request wrote for this key, or None."""
    row = state_store.for_dir(base_dir).get("request_keys",
                                            state_store.key_of(session, request_key))
    return row if isinstance(row, dict) else None


def forget_request(base_dir: Path, session: str, request_key: str) -> None:
    """Take the key back: its prompt did nothing, and may be sent again under it."""
    state_store.for_dir(base_dir).delete("request_keys",
                                         state_store.key_of(session, request_key))


def consume_sent_prompt(base_dir: Path, session: str, text: str, *,
                        now_fn=time.time) -> bool:
    """True — and the entry is removed — when ``text`` matches a prompt the MCP
    injected into ``session`` (take_sent_prompt, whoever it was sent for)."""
    return take_sent_prompt(base_dir, session, text, now_fn=now_fn) is not None


# Delivered-content framing for a reply whose prompt was typed at the terminal.
# Addressed to the orchestrating LLM: it must learn, in the content it reads,
# that this prompt did not come from it — otherwise it reads the reply as an
# answer to whatever IT last sent and is "very confused about where the
# instructions came from".
TERMINAL_PROMPT_NOTE = (
    "[Note: the user typed the following prompt directly into the session's terminal. "
    "It was not sent by you. The reply below answers it.]"
)


INTERRUPTED_NOTE = (
    "[Interrupted: the person at the terminal pressed Esc and stopped this task before "
    "Claude finished. The text below is what Claude had written up to that point, and it "
    "is incomplete.]"
)
NOTHING_WRITTEN = "Claude had not written anything yet."


def render_delivery(reply: str, terminal_prompts: Sequence[str], *,
                    interrupted: bool = False) -> str:
    """The content to POST: the reply, opened by INTERRUPTED_NOTE when the turn was
    cut off, and preceded by the terminal-typed prompt(s) under TERMINAL_PROMPT_NOTE
    with a rule between them and the rest."""
    body = f"{INTERRUPTED_NOTE}\n\n{reply.strip() or NOTHING_WRITTEN}" if interrupted else reply
    if not terminal_prompts:
        return body
    quoted = "\n\n".join(p.strip() for p in terminal_prompts if p.strip())
    return f"{TERMINAL_PROMPT_NOTE}\n{quoted}\n\n---\n\n{body}"


# --- active transcript resolution --------------------------------------------

def newest_message_ts(objs: list[dict]) -> str:
    """The lexicographically-max ISO ``timestamp`` among message entries.

    ISO-8601 UTC timestamps sort correctly as strings, so ``max`` is the most
    recent. Used to decide which of two transcripts is the genuinely
    more-recently-active session — a CONTENT signal, immune to the copy-forward
    mirror's mtime churn (it rewrites every file's mtime but never rewrites a
    frozen session's content). A frozen sibling therefore can NEVER out-timestamp
    the session active after it, so this cannot false-fire on the mtime flap the
    session pin was added to stop. ``""`` when no timestamped message is present.
    """
    newest = ""
    for o in objs:
        if o.get("type") in _MESSAGE_TYPES:
            t = o.get("timestamp")
            if isinstance(t, str) and t > newest:
                newest = t
    return newest


# A headless run (`claude --print`: session_invoke, session_invoke_async) writes its own
# transcript into the same project directory as the session's interactive Claude, and
# the mirror copies it beside the session's. Its lines carry `entrypoint: "sdk-cli"`;
# the interactive Claude's carry "cli" (measured on Claude Code 2.1.30x, 2026-10-23). It
# is not the session's conversation: followed as one, the watcher delivered a
# session_invoke's answer to the orchestrator as the session's reply (live, 2026-10-23).
_HEADLESS_ENTRYPOINT = "sdk-cli"
_kind_cache: dict[Path, tuple[_Stamp, str]] = {}


def transcript_kind(path: Path) -> str:
    """"interactive", "headless", or "unknown" (no line says yet), from the first line
    that names its entrypoint. Read once per version of the file."""
    path = Path(path)
    try:
        with path.open("rb") as fh:
            stamp = _stamp_of(os.fstat(fh.fileno()))
            with _read_lock:
                kept = _kind_cache.get(path)
            if kept is not None and kept[0] == stamp:
                return kept[1]
            kind = "unknown"
            for raw in fh:
                if b'"entrypoint"' not in raw:
                    continue
                try:
                    obj = json.loads(raw)
                except ValueError:
                    continue
                entry = obj.get("entrypoint") if isinstance(obj, dict) else None
                if isinstance(entry, str):
                    kind = "headless" if entry == _HEADLESS_ENTRYPOINT else "interactive"
                    break
    except OSError:
        return "unknown"
    if kind != "unknown":
        with _read_lock:
            _kind_cache[path] = (stamp, kind)
    return kind


def conversation_files(transcript_dir: Path) -> list[Path]:
    """The session's own transcripts in the dir: regular top-level *.jsonl files (never
    symlinks: see resolve_active_transcript) that are not a headless run's. One no line
    of which names its entrypoint yet counts, as every transcript did before: Claude
    Code writes the entrypoint on its first message or attachment, so a headless file
    reads as unknown only in the first moment of the run."""
    try:
        candidates = [p for p in Path(transcript_dir).glob("*.jsonl")
                      if p.is_file() and not p.is_symlink()]
    except OSError:
        return []
    return [p for p in candidates if transcript_kind(p) != "headless"]


def session_transcripts(transcript_dir: Path,
                         prefer_session_id: str | None = None) -> list[Path]:
    """Every top-level *.jsonl for the session, the pinned one first and the rest by
    newest message content, newest first.

    A session keeps one file per Claude run: a restart starts a new one and leaves the
    old in place. The watcher only ever reads the current file, but a reply that never
    reached the orchestrator can be in an earlier one (a restart at the wrong moment),
    and session_resend exists to fetch exactly that.

    Regular files only, never symlinks: see resolve_active_transcript.
    """
    candidates = conversation_files(transcript_dir)
    pinned = [p for p in candidates if prefer_session_id and p.stem == prefer_session_id]
    rest = [p for p in candidates if p not in pinned]

    def newest(path: Path) -> str:
        try:
            return newest_message_ts_of(path)
        except OSError:
            return ""

    return pinned + sorted(rest, key=newest, reverse=True)


def resolve_active_transcript(transcript_dir: Path,
                              prefer_session_id: str | None = None) -> Path | None:
    """Newest top-level *.jsonl in the dir (excludes the subagents/ subdir).

    When prefer_session_id is given and a regular file `{prefer_session_id}.jsonl`
    exists, return it regardless of mtime. The copy-forward mirror rewrites whole
    files, so mtime is NOT a reliable "active session" signal — it can flap between
    files and make a still-active session look rotated (which would reset the
    watermark and replay the whole transcript). Pinning to the session we are
    already tracking prevents that false rotation; mtime is only the fallback for
    the first resolution (no prior session) or once the pinned file truly vanishes.

    Returns None when the dir is absent or empty (session not started / down), or holds
    only headless runs' transcripts.
    """
    d = Path(transcript_dir)
    if prefer_session_id:
        pinned = d / f"{prefer_session_id}.jsonl"
        try:
            if (pinned.is_file() and not pinned.is_symlink()
                    and transcript_kind(pinned) != "headless"):
                return pinned
        except OSError:
            pass
    # Regular files only — never follow symlinks. The dir is written by an in-container
    # mirror fed from the adversarial (yolo) dev container, so a planted symlink (e.g.
    # x.jsonl -> /etc/passwd) must not be read. This defense lives here, in MCP
    # (trustworthy), not in the mirror. A headless run's transcript is never the
    # session's (conversation_files).
    candidates = conversation_files(d)
    if not candidates:
        return None
    return max(candidates, key=lambda p: p.stat().st_mtime)
