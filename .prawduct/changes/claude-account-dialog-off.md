---
schema: 1
type: fix
scope: claude-account-dialog-off
date: 2026-12-14
title: an account switch no longer stalls a session, sets off a second switch, or leaves /status on the old account
closes: [pacepace/aidc#104, pacepace/aidc#105]
---
`.devcontainer/Dockerfile` and `gitctl/Dockerfile` set `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`
(Claude Code's own switch, changelog 2.1.339 and 2.1.341). Found 2026-12-14: at a broker switch a
cluster session's next turn, started by a subagent's result, was refused with "This session
belongs to another account, so nothing was sent" (transcript `apiError: stored_login_refused`)
and the session waited for a typed message. The broker's own Claude calls keep no conversation
and need nothing. `tests/unit/test-claude-account-dialog.sh` holds both images to it.

Two more from the same switch. `.devcontainer/claude-usage.sh`: `last_call_times` reads when the
last call began (the user entry it answers) as well as when it answered; a reading whose call
began no later than `.aidc-account`'s time is stale, and only one that began after it is judged
`call_time` (it was "answered after", which credited an in-flight call's 95% to the account just
switched to, and the broker left that account a minute later); an assistant entry with
`apiError: stored_login_refused` is no call. `broker/claude-broker.sh`: `write_identity` puts the
account's own `.claude.json` `oauthAccount` into the session's when their `accountUuid` differ
(`/status` showed the old email), other keys and the file's mode kept, the git agent's file left
alone.

`scripts/lib/claude-sync.sh`: `hooks` joins `AIDC_SYNC_SHARED_NAMES` (owner ruling 2026-12-14), so
the shared folder's ignore list lets `~/.claude/hooks/` in and a cluster session links it into
its Claude config dir. Found the same day: the settings template pushed from a machine named a
PreToolUse hook at `~/.claude/hooks/...`, the script was not in the cluster, and every Bash call
in an upgraded session failed.

## Consumer note
`aidc sync setup` on each machine adds `hooks/` to what it syncs, and `aidc sync start` adds it
on the cluster (its Syncthing pod's ignore list is applied only then); both before the session
upgrades below.
`aidc rebuild` on each backend, then `aidc claude broker start`, `aidc upgrade <session>` for each
running session and `aidc git setup`, put all three into running containers.
