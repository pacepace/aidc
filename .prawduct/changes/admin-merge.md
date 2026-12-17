---
schema: 1
type: feature
scope: admin-merge
date: 2026-12-17
title: a repo in admin merge mode merges past its protection on the user's own approval
closes: []
---
`git.admin_merge` (a list of owner/name, off by default) is read by both backends and written
into the git container's read-only settings (`admin_merge=`). `gitctl/git-requests.sh`: a merge
in a listed repo always waits for the user, whatever the git mode; `approve` takes `--by-user`,
which `aidc git approve` passes and the MCP server does not, and refuses an admin merge without
it, the request left waiting; the user's approval runs `gitctl pr-merge ... --admin-merge yes`.
The agent's prompt says when a merge is one. `gitctl`: pr-merge takes `--admin-merge yes`
(with `--expect-head`, the head approved) and gitcred adds GitHub's `--admin` only for a repo in
the settings' list, however it is reached; pr-merge already runs only for the holder.

Seen 2026-12-17: an approved merge was refused by GitHub because the base branch required an
approving review and the git container, acting as the user, authored the pull request.

GIT-08 added; the security model's "branch protection is GitHub's backstop" is amended for
listed repos (owner ruling 2026-12-17).

## Consumer note
To use it, list the repo under `git.admin_merge` in `~/.config/aidc/config.yaml`, run
`aidc git setup`, and approve its merges with `aidc git approve <id>`; the GitHub login needs
admin rights on the repo. An orchestrator can no longer approve merges in a listed repo.
