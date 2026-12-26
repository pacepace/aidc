---
schema: 1
type: feature
scope: git-mode-per-repo
date: 2026-12-25
title: a git mode per repo, and own-branch
closes: []
---
**Why:** the owner lets an orchestrator's sessions push without an approval each, and wants that choice per repo;
`rules` would also let one session push another's branch, and merge.

**What:** `git.repo_modes`, and the mode `own-branch`. Order: session, repo, user. Whose a branch is follows from
whose push created it on GitHub, and on GitHub still having it as that session left it, kept by the session's token.

**Tried:** unit tests, the request holder and gitctl together against real git repos included. It runs on GitHub and
in real sessions on both backends right after the release, which is when the images have it.

## Consumer note
`aidc rebuild` (on a cluster `aidc k8s build`), then `aidc upgrade git`. Nothing changes until a mode is set.
