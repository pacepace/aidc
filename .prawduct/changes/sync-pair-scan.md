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

## Consumer note

Nothing to do.
