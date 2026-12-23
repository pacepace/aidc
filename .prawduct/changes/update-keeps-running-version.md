---
schema: 1
type: fix
scope: update-keeps-running-version
date: 2026-12-23
title: aidc update prunes with its own installer, so a version still run from is kept
closes: []
---
Found by the real update to 2.0.0-beta.28: the installer downloaded is the latest release's, which on
a beta is older than the copy running and prunes everything. `scripts/cmd-update.sh` now prunes with a
copy of its own `install.sh` (CLI-26).

## Consumer note
The update that brings this in is still run by the older copy: with a Docker MCP server, run
`aidc upgrade mcp` after it, as after any update.
