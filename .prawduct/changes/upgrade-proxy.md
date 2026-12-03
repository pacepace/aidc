---
schema: 1
type: feature
scope: upgrade-proxy
date: 2026-12-03
title: aidc upgrade moves the session's proxy too, on both backends, and refuses a tainted session
---
Owner ruling 2026-12-03: `aidc upgrade` makes a session current with one command (it used to move
only the dev container; the proxy stayed on the create-time version until kill and create).
`scripts/k8s/session-upgrade.sh`: the proxy Deployment's containers and init containers on aidc's
proxy images (squid, refresher, policy, audit, forwarder) are patched to this version's tag with
a restartedAt stamp, rolled and waited for before the dev StatefulSet is patched; a proxy that
does not come back leaves the dev pod as it is. `scripts/cmd-upgrade.sh`: the proxy sidecars on
another image than this version's are pinned in the compose file
(`aidc_set_compose_proxy_images`, lib/common.sh) and recreated with `--no-deps`, each checked on
the new image, before the dev container. The proxy's state is on volumes that outlive it (the
state claim on the cluster, the state volume on Docker), so the taint flag is kept. Both refuse a
tainted session or one whose taint cannot be read (on Docker a recreated dev container came back
out of its freeze). Tests: test-k8s-session (proxy patch, order, taint, read and roll failures),
the new test-docker-upgrade, test-upgrade-compose. Released as v2.0.0-beta.11.

## Consumer note
`aidc upgrade <session>` now replaces the session's proxy too (a few seconds without network). A
tainted session is refused: `aidc status <session>`, then `aidc kill` and `aidc create`.
