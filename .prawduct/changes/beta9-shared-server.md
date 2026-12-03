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
server's Ingress present, is `keep` (left exactly as it is); a `session_create` it does not name
keeps the running Deployment's. mcp_shared_settings_check (the one list): the callback, the mesh
face's NATS and the Postgres state store, unset here while the running server holds their egress
policy, refuse the start naming each. Every read of the running server that the cluster does not
answer refuses the start. mcp_callback_guard (running server only, after k8s_images_check, just
before the apply; never when `mcp.kubernetes.callback_address` is set): when this start's callback
differs from the held policy's, both are let out and the running pod is asked; a new address that
times out where the held one opens is replaced by the held one, said with what sets it.
`_mcp_probe` is shared with mcp_callback_check. `scripts/k8s/git-setup.sh` and
`scripts/docker/git-setup.sh`: the closing line asks `gitctl status` and names `aidc git login`
only when GitHub does not accept the login. `scripts/k8s/images-prune.sh`: `auth can-i create
pods/exec` no in the system namespace ends with the admin's step, nothing removed. Released as
v2.0.0-beta.9.

## Consumer note
`aidc mcp start` from any of your machines keeps the shared server's address on your network and
session_create unless that machine's config sets them, and refuses (naming what to set) rather
than drop the callback, the mesh face or the Postgres state store.
