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

**Tried (2026-12-24):** the real git image in its cluster form (its own users, sudo rules and mounted
list; GitHub read logged out), a public repo on the list with no copy: beta.31 refuses, the fix answers
`no`; a repo off the list is refused by both. A whole `aidc repo add` on a cluster is still to be run.

## Consumer note
`aidc k8s build`, then `aidc upgrade git`.
