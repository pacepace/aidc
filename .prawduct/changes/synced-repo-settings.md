---
schema: 1
type: feature
scope: synced-repo-settings
date: 2026-12-31
title: the git settings per repo and the status line's script are the same on all of a user's machines, and a refused merge says why
closes: []
---
**Why:** admin merge for a repo was set on one machine, nothing carried it to the others, and an `aidc git start` elsewhere would
have taken it away unsaid. The merge that needed it failed with gh's generic words, so a session guessed "out of date" and waited for CI again
for nothing. Every cluster session's status line was empty: the push did not recognise `bash $HOME/.claude/...` and said nothing.

**What:** `~/.config/aidc/synced/git.yaml`, in a Syncthing folder of the user's machines only; a warning for each repo setting
a start takes away; the unmet rule in a refused merge's result; `statusline-command.sh` in the shared Claude folder; a pushed branch
tracks its own on GitHub.

## Consumer note
On each machine: `aidc sync pair`. Then once `aidc sync start`, `aidc upgrade git`. The `--admin` hint, branch tracking and
a status line path under /home reach sessions made from the new image.
