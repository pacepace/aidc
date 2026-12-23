---
schema: 1
type: fix
scope: stale-marketplace
date: 2026-12-23
title: a plugin whose marketplace was recorded from another source is installed
closes: []
---
`.devcontainer/claude-plugins.sh`: when an install fails from a marketplace this start did not add,
the marketplace is added again from the settings' source and the install tried once more.

Seen 2026-12-23 upgrading a live cluster session to v2.0.0-beta.25: its marketplace had been
recorded with `ref: main` and its settings name none; Claude 2.1.356 then lists no such marketplace.

Run with the real Claude 2.1.356 in an isolated config dir set up the same way: the install failed,
the marketplace was added again and the plugin installed, in 5.5 s.

## Consumer note
Needs this version's dev image: `aidc rebuild`, then `aidc upgrade <session>`.
