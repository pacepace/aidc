---
schema: 1
type: fix
scope: interrupted-turn-rounding
date: 2026-12-25
title: a turn stopped before any output is always reported
closes: []
---

The MCP server compares the transcript's time with a hook event's, cut to the millisecond, plus one
millisecond. As floats the two can round to the same number when the write came at the very end of its
millisecond, and the write then counted as after Claude's idle notice: the turn read as running for good and
its interruption was never reported. A microsecond's slack settles it. Found as one failure of an existing
test in a full run (about 1 in 12,000 by simulation); a test now forces that moment.

## Consumer note

A turn stopped before Claude wrote anything is always reported to the orchestrator. `aidc rebuild`, then
`aidc upgrade mcp`.
