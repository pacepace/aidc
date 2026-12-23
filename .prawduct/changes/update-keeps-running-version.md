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

Run for real 2026-12-23 against a Docker daemon on Linux, in a scratch home: the version folder a
container mounts is kept while it runs and while it is stopped, and removed once it is gone. Not
tried on Docker Desktop, which may report the mount's path in another form.

## Consumer note
The update that brings this in is still run by the older copy: with a Docker MCP server, run
`aidc upgrade mcp` after it, as after any update.
