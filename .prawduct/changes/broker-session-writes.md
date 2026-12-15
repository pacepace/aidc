---
schema: 1
type: fix
scope: broker-session-writes
date: 2026-12-14
title: the broker opens no name in a session's folder for writing, and reads one by a single open
closes: [pacepace/aidc#106]
---
`broker/claude-broker.sh`: `write_file` makes the temp file of anything under `BROKER_ACCESS` in
`BROKER_ACCESS/.broker-staging` (`stage_dir`; the broker's own, 0700, on the sessions' volume, so
the rename stays one step; no session mounts it, and no session's name can start with a dot), and
renames it into the session's folder. Before, the temp name was inside the session's folder: a
session could swap it for a link to an account's `.credentials.json` between `mktemp` and the
write. `read_session_file` (one `dd iflag=nofollow,nonblock` of at most 4 MiB, under `timeout`) is now the one way
a file of a session's folder is read: `usage_reports`, `rate_limited_since`, `_write_if_changed`
and `write_identity` used a check by name and then an open, or their own copy of the read. A pass
removes staging files older than ten minutes (a killed pass's).

Raised by the review of `claude-account-dialog-off` (its observation O-1). The suite ran clean
inside the released broker image as well as on a Linux host; each part of the fix was disabled in
turn and a test failed for each.

The same branch carries governance housekeeping with no product effect: the learnings rules
compacted to one line each, a session file added to `.gitignore`, and the unloaded-plugin hook in
`.claude/settings.json` replaced by the plugin's current one.

## Consumer note
Nothing to do. The broker makes a `.broker-staging` folder beside the sessions' folders on the
`claude-config` volume.
