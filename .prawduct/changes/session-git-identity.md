---
schema: 1
type: feature
scope: session-git-identity
date: 2026-12-25
title: whom a session commits as, named by who creates it
closes: [pacepace/aidc#138]
---
**Why:** a session made through a cluster's MCP server had no git identity, and its Claude took a name from the
history and committed as that person (issue 138).

**What:** `session_create` takes `git_name` and `git_email`, `aidc create` takes `--git-name` and `--git-email`, on
both backends (MCP-51). One rule for both: scripts/lib/git-identity.sh. The notes a session's Claude reads say not to
take an identity from the history.

**Tried (2026-12-25):** a real Docker session committed as the name given. On a cluster it is still to be run.

## Consumer note
On a cluster: `aidc k8s build`, then `aidc upgrade mcp`. The published tool list changed (two optional arguments).
