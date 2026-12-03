---
schema: 1
type: fix
scope: upgrade-compose-pins
date: 2026-12-03
title: aidc upgrade on Docker pins every compose image at this version's tag, recreating only what changed
---
`scripts/cmd-upgrade.sh`: pin_compose rewrites the dev and proxy image lines of the session's
compose file to this version's tag on every upgrade, the no-op one included; sidecars are recreated
only when their image differs (by id). Found in the beta.11 release check: the proxy images of
beta.10 and beta.11 were the same build, so nothing was recreated and the file kept the beta.10
tags, which a later recreate would need after `aidc images prune` removed them. The no-op path
moves only the lines the file has; the swap path still requires the dev line. Released as
v2.0.0-beta.12.

## Consumer note
Nothing to do: `aidc upgrade` keeps the session's compose file on the current tags.
