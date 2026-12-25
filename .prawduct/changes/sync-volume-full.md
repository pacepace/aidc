---
schema: 1
type: fix
scope: sync-volume-full
date: 2026-12-25
title: volumes that fill up, in sync and in a user's move
closes: []
---
**Why:** the first real `aidc user move` stopped after 27 minutes at the last of 31 volumes: Syncthing's, a
fixed 1Gi, was full. Sync itself had stopped two days before, and nothing had said so.

**What:** the claim is 10Gi (`kubernetes.sync_size`), and a claim smaller than what is configured grows at the
next start, for every claim aidc makes once (`k8s_ensure_claim`), so the MCP server's size setting works on one
already made too. `aidc sync status` shows how full it is. The move's copy checks every volume's room before it
copies any, and a new volume left by an earlier try takes the old one's size.

**Tried (2026-12-25):** by hand on the real cluster, a grown claim let sync start and the second move finish. The
code that now does it is covered by the stand-in cluster only.

## Consumer note
On a cluster: `aidc k8s build`, then `aidc sync start` once.
