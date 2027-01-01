---
schema: 1
type: fix
scope: sync-pair-scan
date: 2027-01-01
title: aidc sync pair has Syncthing scan the shared Claude folder, so a changed ignore list counts at once
closes: []
---
**Why:** rolling out beta.41 to two machines paired long before, `statusline-command.sh` did not sync: Syncthing reads a changed
`.stignore` when it scans, once an hour. The trial before the release used new folders, which are scanned when they are added.

**What:** pair asks for a scan of `aidc-claude-shared` after sharing it. One that fails or takes too long is said, and pairing goes on.

**Run for real (2027-01-01):** two throwaway machines, each a real Syncthing 2.2.0, their folders shared earlier under a list without the
script, then paired again: with beta.41 it had not arrived after 25 s; with this it was there at once.

## Consumer note

Nothing to do.
