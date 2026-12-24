---
schema: 1
type: fix
scope: repo-add-encryption-check
date: 2026-12-24
title: a repo's first add on a cluster not shown to be encrypted
closes: [pacepace/aidc#134]
---
**Why:** `aidc repo add` asks the git container whether a repo requires encryption before it clones, and
gitcred answered only for a repo gitrun already had a copy of. So every first add was refused (issue 134).

**What:** `requires-encryption` checks the user's list of added repos itself; every other verb still wants
the copy too. A git container from before this is named as the thing to upgrade.

## Consumer note
`aidc k8s build`, then `aidc upgrade git`.
