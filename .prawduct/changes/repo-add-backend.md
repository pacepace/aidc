---
schema: 1
type: fix
scope: repo-add-backend
date: 2026-12-26
title: repo_add names the cluster to the CLI it runs
closes: []
---
**Why:** through a running server every listed repo was refused with "no such folder". The server's pod has no config file,
so `aidc repo add` there took Docker, the default. The trial before the release ran on a machine whose config names the cluster.

**What:** `repo_add` passes `--backend kubernetes`, as the server's other commands do. A test runs the real CLI with no config.

**Tried:** on a real cluster 2026-12-26, this code in the server's own pod: a repo cloned in 10 seconds, added again, and one
not listed refused.

## Consumer note
`repo_add` works from this version; in 2.0.0-beta.36 it always fails.
