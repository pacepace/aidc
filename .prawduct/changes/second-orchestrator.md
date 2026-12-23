---
schema: 1
type: feature
scope: second-orchestrator
date: 2026-12-23
title: a second orchestrator, and the people who share its aidc user
---
**Why:** another product drives aidc as an aidc user of its own, and two people work in that user's
sessions (owner rulings 2026-12-23).

**What:**
- Chunk 01 (`scripts/lib/attach.sh`, CLI-31): `aidc attach` and `aidc git attach` no longer
  disconnect whoever is connected. They refuse, say how long ago the other terminal was used, and
  offer `--share`, `--watch` and `--take-over`; the same program runs in the container on both
  backends.

## Consumer note

`aidc attach` used to disconnect other terminals. Now it stops when someone is connected: add
`--take-over` for what it did before, `--share` to join them or `--watch` to look.
