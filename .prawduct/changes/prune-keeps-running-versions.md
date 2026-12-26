---
schema: 1
type: fix
scope: prune-keeps-running-versions
date: 2026-12-25
title: images prune keeps every image of a version that runs
closes: []
---
**Why:** a user's control server starts sessions of its own version. While none ran, `aidc images prune` removed
the images they start from.

**What:** both backends keep every aidc image of a version any container, pod or workload runs a part of.

## Consumer note
Nothing to do. Old images go once nothing of their version runs.
