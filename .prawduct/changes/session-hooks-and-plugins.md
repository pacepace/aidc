---
schema: 1
type: fix
scope: session-hooks-and-plugins
date: 2026-12-23
title: a repo's own git hooks run in its sessions, and a plugin with a stale marketplace is installed
closes: []
---
`/etc/git-hooks` holds `repo-hook` under the name of each hook git runs (`install-git-hooks.sh`): it
runs the repository's own hook of that name, which the system `core.hooksPath` had hidden from git;
`pre-push` runs it after GIT-05's check. Seen 2026-12-22: a test's bare origin never ran its
`pre-receive`, so a refused push was accepted. Tried in the session image: the origin refuses, a
push to GitHub is still refused by aidc. git 2.54's hooks from config would replace this; the image
has 2.53. Owner ruling 2026-12-23.

`.devcontainer/claude-plugins.sh`: when an install fails from a marketplace this start did not add,
the marketplace is added again from the settings' source and the install tried once more.

Seen 2026-12-23 upgrading a live cluster session to v2.0.0-beta.25: its marketplace had been
recorded with `ref: main` and its settings name none; Claude 2.1.356 then lists no such marketplace.

Run with the real Claude 2.1.356 in an isolated config dir set up the same way: the install failed,
the marketplace was added again and the plugin installed, in 5.5 s.

## Consumer note
Needs this version's dev image: `aidc rebuild`, then `aidc upgrade <session>`.
