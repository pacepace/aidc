---
schema: 1
type: fix
scope: push-settings-hooks
date: 2026-12-14
title: push-settings checks that each hook it pushes can run in a cluster session
---
`scripts/lib/claude-sync.sh`: `aidc_sync_settings_hooks` lists, for each hook of a machine's
settings.json that is not aidc's own, the synced files its command names or why it cannot run in
a session (a word under the Claude dir that is not one of `AIDC_SYNC_SHARED_NAMES` or is not
there; a word under any other home path, the machine's own home included wherever it is);
`aidc_sync_settings_template` builds the template (aidc's own hooks out, the hooks placed by
event, group and index out, the machine's Claude dir written as `~/.claude/`). A hook is left out
by where it is, never by its text: the review found a command that runs over lines was named as
left out and pushed all the same.
`scripts/k8s/sync.sh` `sync_push_settings`: a hook that cannot run stops the push before anything
is copied, each named; `--skip-hooks` leaves them out, each named; after the push the pod is asked
which of the hooks' scripts it does not hold yet. Found 2026-12-14: a pushed PreToolUse hook whose
script was not in the cluster stopped every Bash call of an upgraded session. Refusing rather than
dropping was the builder's choice, kept by the owner (ruling 2026-12-14): a dropped hook may be a
guard.

Checked live the same day: from a machine whose hook names `~/.claude/hooks/...`, the push went
through and the template in the cluster holds the hook.

## Consumer note
`aidc sync push-settings` may now stop where it used to push: it names the hook and what to do.
