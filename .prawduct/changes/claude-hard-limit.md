---
schema: 1
type: feature
scope: claude-hard-limit
date: 2026-12-26
title: a hard limit per Claude account, which no session takes it past
closes: []
---
**Why:** people who give a Claude account to shared work keep part of its week for themselves (K8S-30).

**What:** `stop_at` in `claude_accounts`. At it the broker moves on, to an account past its own threshold when no other has
room; with none left it writes `.aidc-paused`, and a hook at each prompt and tool call waits on that. A usage report now
carries the time of its call, not of its drawing, so an idle session's old number cannot replace a newer one.

**Measured:** Claude Code 2.1.358 with a stand-in hook that waited on a file: headless and on a terminal a held prompt and a
held tool call waited and then went on by themselves, Esc gave the prompt back, and what was typed meanwhile was queued.

## Consumer note
A session made before this version is not paused at a hard limit (it is still moved to another account): `aidc upgrade` it,
the broker and the git container first. Nothing changes where no `stop_at` is set.
