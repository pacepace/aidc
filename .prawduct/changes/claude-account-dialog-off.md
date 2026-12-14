---
schema: 1
type: fix
scope: claude-account-dialog-off
date: 2026-12-14
title: a session's turn is no longer refused when the broker switches its Claude account
---
`.devcontainer/Dockerfile` and `gitctl/Dockerfile` set `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`
(Claude Code's own switch, changelog 2.1.339 and 2.1.341). Found 2026-12-14: at a broker switch a
cluster session's next turn, started by a subagent's result, was refused with "This session
belongs to another account, so nothing was sent" (transcript `apiError: stored_login_refused`)
and the session waited for a typed message. The broker's own Claude calls keep no conversation
and need nothing. `tests/unit/test-claude-account-dialog.sh` holds both images to it.

## Consumer note
`aidc rebuild` on each backend, then `aidc upgrade <session>` for each running session and
`aidc git setup`, put the setting into running containers.
