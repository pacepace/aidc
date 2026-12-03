---
schema: 1
type: fix
scope: user-mcp-image-line
date: 2026-12-03
title: mcp start on a cluster user's machine says which image runs, not to build or restart
---
`scripts/k8s/mcp.sh` mcp_start: with no record of the mcp image's build on this machine and a
running server, a machine whose `kubectl auth can-i create pods` in the system namespace is no (a
cluster user's, which never builds) is told only the image the running server has; the admin's
machine keeps the advice to build or stop and start. Seen 2026-12-03 on the owner's second machine.
Released as v2.0.0-beta.10.

## Consumer note
Nothing to do: `aidc mcp start` from a cluster user's machine prints one plain image line.
