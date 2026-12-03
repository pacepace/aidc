---
schema: 1
type: fix
scope: cluster-callback-address
date: 2026-12-03
title: The cluster MCP server reaches an orchestrator callback on the user's own machine, and start checks it
---
`scripts/k8s/mcp.sh` mcp_callback: a callback host that resolves to one of this machine's own
addresses is given the address this machine sends from to reach the API server (`ip route get`, or
`route get` on macOS), since a machine on several networks resolved its own name to a LAN address
the cluster had no route to and replies timed out silently (found live 2026-12-03).
`mcp.kubernetes.callback_address` still wins. mcp_callback_check: after start, the running pod is
asked to open the callback through its own egress rule; unreached is said with what to set, an exec
that fails is said as that, and neither fails the start. Released as v2.0.0-beta.7.

## Consumer note
After `aidc update` to beta.7, run `aidc mcp start` once: the server is given the reachable address and
the start says whether the callback is reached.
