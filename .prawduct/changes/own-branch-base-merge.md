---
schema: 1
type: feature
scope: own-branch-base-merge
date: 2026-12-28
title: in own-branch mode a branch stays the session's when only its base was merged into it on GitHub
closes: []
---
**Why:** an orchestrator that keeps pull requests up to date merges the base into a session's branch on GitHub. aidc took
that for someone else's change, so the session's next push, and every one after, waited for a person.

**What:** gitrun checks the merge itself: two parents (the branch, then a commit on main, master, develop or the default
branch) and exactly the content git's own merge of the two gives. No setting and no trusted account: who made it does not
matter, because it holds nothing of theirs. Anything else still waits.

**Checked against real merges (2026-12-28, read-only, the git image's git):** of 52 base merges GitHub had made in four
repos, the 33 clean ones have exactly git's own content; the other 19 had conflicts a person resolved, and would wait.

## Consumer note
`aidc upgrade git`, then `aidc git start`. Nothing to set.
