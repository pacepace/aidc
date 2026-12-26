---
schema: 1
type: feature
scope: repo-add-tool
date: 2026-12-26
title: a control-server tool that adds a repo the user listed, on a cluster
closes: [pacepace/aidc#131]
---
**Why:** a service that makes sessions through the control server needed a person at a machine for every new repo.

**What:** `repo_add(repo)` runs `aidc repo add` in the server, for repos in `mcp.repo_add` only (`owner/name`, `owner/*`);
none by default, and then the tool is not registered. Each refusal has a code. No new right in the cluster. Docker waits,
as the issue says.

**Tried:** on a real cluster 2026-12-26, the script run as the server's own service account (which may not create a pod or
update a ConfigMap): a repo added, added again, refused where another repo was, and refused for a repo GitHub does not have.
The tool itself, through a running server, is tried once the release's images are built.

## Consumer note
Nothing changes unless you list repos in `mcp.repo_add` and run `aidc mcp start`.
