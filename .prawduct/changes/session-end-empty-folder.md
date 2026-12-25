---
schema: 1
type: fix
scope: session-end-empty-folder
date: 2026-12-25
title: an emptied Claude folder is no failure when a session ends
closes: []
---
**Why:** seen on a real cluster: `session_end` through the MCP server logged `pods is forbidden` and `could not
remove`. The broker had removed what the folder held, but the claim's top folder is root's, so the empty folder
stayed, and the fallback pod is one the server's account may not make.

**What:** `claude-broker forget` answers 3 when only the empty folder is left. A person's `aidc kill` still removes
it with a pod; where no pod may be made, nothing is said. Files left behind (1) are reported as before.

## Consumer note
On a cluster: `aidc k8s build`, then `aidc upgrade broker` and `aidc upgrade mcp`.
