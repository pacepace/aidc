---
schema: 1
type: fix
scope: beta9-shared-server
date: 2026-12-03
title: mcp start from any of the user's machines keeps the running server's setup; git setup and a user's images prune say what is true
---
`scripts/k8s/mcp.sh`: the cluster MCP server is one per user, started from any of their machines,
and each start applied that machine's config whole. Found 2026-12-03: the owner's second machine
had no `mcp.kubernetes.expose` or `mcp.session_create` and resolved the callback to an address the
cluster cannot reach, so a start from it would have removed the server's Ingress, turned
session_create off and stopped replies. mcp_start: an `expose` the config does not name, with the
server's Ingress present, is `keep` (left exactly as it is, never re-made from this machine's
settings, never removed); a `session_create` it does not name keeps the running Deployment's.
mcp_callback_guard (running server only): when this start's callback differs from the held
policy's, both are let out, and the running pod is asked; a new address that times out where the
held one opens is replaced by the held one, said with what sets it. `_mcp_probe` is shared with
mcp_callback_check. `scripts/k8s/git-setup.sh`: the closing line asks `gitctl status` and names
`aidc git login` only on no. `scripts/k8s/images-prune.sh`: `auth can-i create pods/exec` no in the
system namespace ends with the admin's step, nothing removed. Released as v2.0.0-beta.9.

## Consumer note
`aidc mcp start` is safe from any of your machines: what a machine's config does not name is kept.
To change a setting of the shared server, name it in the config of the machine you start it from.
