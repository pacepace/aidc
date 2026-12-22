---
schema: 1
type: feature
scope: conversation-and-plugins
date: 2026-12-22
title: aidc create names the conversation a session takes up, and a session installs its enabled plugins
closes: []
---
`aidc create --conversation <id|latest>` (both backends): `aidc_conversation_spec`
(`scripts/lib/claude-state.sh`) resolves it on the user's machine to `<id>:<bytes>`, passed as
`AIDC_CLAUDE_CONVERSATION`; `aidc_take_named_conversation` (`.devcontainer/claude-state-install.sh`),
called by the aidc-claude wrapper, waits for the copy to be that long, checks the lease, and marks
it taken in the session's Claude config dir. `.devcontainer/claude-plugins.sh`, also run by the
wrapper before an interactive Claude, installs each plugin enabled in the session's or the repo's
settings and not installed, adding its marketplace first.

Seen 2026-12-22 moving a project from a machine to the cluster: the session started a new
conversation (by design it resumes only its own) and the owner's had to be taken up by hand; and
the repo's governance plugin was enabled there and not installed.

Also `scripts/k8s/repo-list.sh`: it searched six folders down and left out a repo added at its
path on the user's machine, seven down (found in the same move).

CLI-27 and CTR-15 added (owner ruling 2026-12-22).

## Consumer note
Both need this version's dev image: `aidc rebuild`, then `aidc upgrade <session>` for running ones.
The first start after that takes a few seconds longer per plugin to install.
