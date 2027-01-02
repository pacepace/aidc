# Operational spec

Running aidc day to day is in the guides the README leads to, one per task: [installing and
updating](../../docs/guide/install.md), [sessions](../../docs/guide/sessions.md),
[every command](../../docs/guide/commands.md), [settings](../../docs/guide/config.md),
[connections](../../docs/guide/connections.md), [clusters](../../docs/guide/kubernetes.md) and
[the MCP server](../../docs/guide/orchestrators.md). Releasing aidc is `docs/release-process.md`. This file only points there.

## Direction

- **On 2.0, a problem is fixed forward, never answered by rolling back.** A defect found while
  using a 2.0 beta is fixed and shipped as the next beta; no machine is returned to 1.9.
  Why: owner ruling 2026-12-01. Going back and forth between versions costs the time the fix
  needs, and 2.0 has to be made to work.
- **An install moves to a beta only when asked.** `aidc update` on a release install never
  moves to a beta; `aidc update --beta` or `--version` does. A line pinned with `--version`
  stays pinned until its user moves it, and no move leaves an older version behind.
  Why: owner ruling 2026-12-01. A beta is for the people who chose it, and an install that
  changes line by itself, or keeps old copies around, is one its user can no longer reason
  about.
  Exception (owner ruling 2026-12-23): the version folder the Docker MCP server runs from is kept
  until `aidc upgrade mcp` moves the server and removes it, since removing it under the server
  breaks it. When Docker does not say what runs, every older version is kept until the next
  update or MCP upgrade.
