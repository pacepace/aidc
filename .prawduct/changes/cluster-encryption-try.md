---
schema: 1
type: fix
scope: cluster-encryption-try
date: 2026-12-24
title: what a try of encrypted storage on a real cluster found
closes: []
---
**Why:** encrypted storage per user (SEC-12) was tried end to end on a real cluster with a throwaway user.
It worked; these came up beside it.

**What:** `aidc list` read a session with no ready pod as running, its columns shifted, and Docker's audit
list read a taint time as a kill time when there was none: `read` takes two tabs for one, so the fields are
now kept apart by a "|". An audit trail's start is read from its name, since `aidc user move` makes its
claim again. `aidc user move` and `aidc storage lock` warn that a session's own Docker is made anew.

**Tried (2026-12-24, 2.0.0-beta.31, ZFS 2.4.1, one node, a user made and removed for it, twice):**
- A plain user with a session given encrypted storage, and moved: contents, modes, times, links and names
  the same. A move stopped with TERM while copying put everything back; one killed (KILL) while swapping
  claims was finished by running it again, with a session made in between moved too.
- The second time with a git container (not logged in), an MCP server, an account broker (no accounts)
  and an exposed page: all ready after it, every claim on the user's own classes.
- Lock, unlock by passphrase and by recovery key, wrong ones refused, a new passphrase, a replaced key,
  the kept key sent by the crontab line (run by hand, cron stubbed) and not after a lock by hand, a held
  key opening the storage when the storage pod started and found it locked.
- The user's own login: no other namespace, no claim on another class.
- `--delete-old` and `aidc user remove` left no volume, dataset, class or binding.
- Not tried: a restart of the server, sync, and real accounts and logins.

## Consumer note
`aidc update`; nothing to rebuild.
