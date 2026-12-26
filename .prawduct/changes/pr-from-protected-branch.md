---
schema: 1
type: fix
scope: pr-from-protected-branch
date: 2026-12-26
title: a pull request from develop into main through the git container
closes: []
---
**Why:** a session could not open its release's pull request: opening one pushes the head first, and `develop` is never pushed.

**What:** a push of a branch that changes only by merges says `unchanged` when GitHub has that very commit, and is
refused otherwise. A request whose own copy of the branch is not origin's is refused before anybody is asked.

**Tried:** the request holder and gitctl together against real git repos. Found by a real release. A real pull request
from develop was opened through the git container on GitHub 2026-12-26 with v2.0.0-beta.35; a push to develop was refused.

## Consumer note
`aidc rebuild` (on a cluster `aidc k8s build`), then `aidc upgrade git`.
