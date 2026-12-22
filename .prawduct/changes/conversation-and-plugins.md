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

`.devcontainer/pre-push-hook.sh` lets a push to a local path through (GIT-05 amended, owner ruling
2026-12-22).

CLI-27 and CTR-15 added (owner ruling 2026-12-22).

Found by the live Docker run and fixed here: a marketplace both the session's and the repo's
settings declare is added from the session's own source (Claude refuses the repo's); `aidc sync`'s
hooks are left out of a Docker session's copied settings (`aidc: not found` at every turn);
`aidc restart` waits 60 s, not 10. `test-squid-resolver.sh` takes ports the kernel says are free.

Found by the live cluster run: `aidc_claude_state_seed` copied Claude's caches, and the audit-seed
ConfigMap passed kubectl apply's 256 KiB annotation (one live session's was at 239 KB). Dropped by
name (`cache`): 230 KB to 18 KB here.

Live, Docker, 2026-12-22 (Claude Code 2.1.356): an interactive conversation begun elsewhere was
resumed by `create --conversation latest`, answered from its history, and was continued after
`aidc restart`; an id not here was refused; the repo's plugin was installed at the first start.
A conversation begun with `claude -p` is resumed by `--conversation` too, but Claude's own
`--continue` passes over it, so a Docker restart does not go back to it.

Live, Kubernetes, 2026-12-22 (same version): `create --conversation latest` was refused while the
conversation was open on the machine; after it was closed there, the new session resumed it,
answered from its history, had the enabled plugin installed at the first start, and resumed the
same conversation by itself after `aidc restart`. The pre-push hook was tried in the session image:
a push to a local bare repo went through, one to GitHub was refused.

## Consumer note
Both need this version's dev image: `aidc rebuild`, then `aidc upgrade <session>` for running ones.
The first start after that takes a few seconds longer per plugin to install.
