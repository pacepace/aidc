---
schema: 1
type: fix
scope: relay-through-proxy
date: 2026-12-04
title: a relayed host is reached through the session's proxy too; domain relays; each MCP server its own token
---
`proxy/forwarder/aidc-names.sh` (new, in the forwarder image): squid's resolver on 127.0.0.1 in
squid's network namespace, answering relayed names with their relays and passing other names on
(Quad9, or the session's resolvers); on Kubernetes also the dev pod's names responder, as before.
`proxy/squid/aidc-entrypoint.sh` takes AIDC_SQUID_RESOLVER and AIDC_SQUID_RELAYS (the latter an
allow ahead of the public-only rule, through `aidc-relay-helper`, live). Kubernetes: the names
container runs aidc-names, squid mounts the names folder, a relay gains a policy letting the
session's proxy pod reach it, `k8s_names_sync` writes hosts, relay/domains and relay/relays, and
`aidc upgrade` patches an existing proxy and re-renders its relays (`k8s_relays_refresh`). Docker:
`proxy/squid/aidc-squid-resolver.pl` runs inside the squid container (started by its entrypoint,
so it cannot be parted from squid; a separate container in squid's network namespace was the first
design, and a squid restarted on its own left it stranded), relays told to it on create, egress
add/rm/clear and upgrade (`aidc_egress_names_sync`), and `aidc upgrade` adds it to an older
compose file's squid service (`aidc_compose_add_resolver`, text edits; yq is optional). squid's
healthcheck asks the resolver for `aidc-health`, which both resolvers answer themselves.
`*.<domain>:<port>` relays (lib/egress.sh): resolved by the domain's own name, slug with a
leading hyphen. Found 2026-12-04: a cluster session's MCP client got squid's 503 for its
orchestrator, which was relayed. Also the MCP token split: `lib/mcp-token.sh` gives each backend
its file (`mcp-token`, `mcp-token-kubernetes`) and warns when they match; found the same day as
the orchestrator's 409 "ambiguous token" on every callback.

## Consumer note
Run `aidc upgrade <session>` to give a running session's proxy the resolver. Where an
orchestrator has both your Docker and cluster MCP servers, run
`aidc mcp token rotate --backend docker` and put the new token in its entry for the Docker server.
