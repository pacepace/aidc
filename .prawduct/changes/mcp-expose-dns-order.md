---
schema: 1
type: fix
scope: mcp-expose-dns-order
date: 2026-12-02
title: The cluster MCP server can be exposed where DNS answers for an Ingress only once it exists
---
`mcp_expose_check` refused a name that did not resolve before the Ingress was made, which can
never pass with a DNS server that serves Ingress hosts (k8s_gateway style). The check now refuses
only a name that already resolves to a public address; `mcp_expose_verify` runs after the Ingress
is applied, waits for the name (AIDC_K8S_EXPOSE_DNS_WAIT, default 90s) and keeps the Ingress only
at a private address, removing it and failing the start otherwise. Live-checked: the server is
reachable over https at its name on the cluster's network, 401 without the token.

## Consumer note
`mcp.kubernetes.expose: ingress` now works where your network's DNS answers for a name once its
Ingress exists. `aidc mcp start --backend kubernetes` prints the address it is reachable at.
