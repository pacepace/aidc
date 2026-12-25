---
schema: 1
type: fix
scope: mcp-image-devcontainer
date: 2026-12-24
title: session_create through a cluster's MCP server no longer stops on a missing file
closes: [pacepace/aidc#136]
---
**Why:** in the cluster the MCP server runs the CLI its image carries, which was `scripts/` and `VERSION`
only. `scripts/k8s/session-create.sh` sources `.devcontainer/claude-state-install.sh` on every create, and
reads `claude-lease.sh` beside it for `--conversation`, so every `session_create` there failed (issue 136).

**What:** `aidc_build_context` stages the two files into the mcp image at the same place
(`AIDC_MCP_SHARED`), as it does the git container's (`AIDC_GITCTL_SHARED`). `test-mcp-image-deps.sh` finds
every file outside `scripts/` that the CLI names on the cluster and fails for one the image lacks;
`test-k8s-session.sh` runs the server's four commands (create, status, list, kill) from the staged copy.

**Tried (2026-12-24):** the `aidc/mcp` image built from this tree, run as its pod runs it (root with only
DAC_OVERRIDE, a read-only root) with a stand-in for kubectl: `aidc create demo --repo owner/app --backend
kubernetes`, called by the server's own `run_cli`, ends with "session demo is ready". The beta.29 image
stops at line 37. A `session_create` on a real cluster is still to be run.

## Consumer note
`aidc k8s build`, then `aidc upgrade mcp`.
