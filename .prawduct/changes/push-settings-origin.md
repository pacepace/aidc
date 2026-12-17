---
schema: 1
type: fix
scope: push-settings-origin
date: 2026-12-16
title: push-settings asks before one machine's settings replace the template another pushed
closes: []
---
`scripts/k8s/sync.sh`: the template write (`SYNC_TEMPLATE_WRITE`) records the pushing
machine beside it, `/var/syncthing/shared/settings.template.from`, as an id made once and kept
in `~/.config/aidc/machine-id` (`sync_machine_id`) and its short host name as a label. Before a
push, `sync_template_origin_check` reads the cluster's template hash and origin
(`SYNC_TEMPLATE_READ`): a template with other content pushed from another machine, or before
the origin was recorded, is replaced only on a yes at a terminal or with `--replace-template`;
otherwise nothing is pushed, the sessions step included. An unreadable template refuses the
same way, as does an empty answer. The questions at a terminal are tested under util-linux
`script`, on Linux only.

Seen 2026-12-16: a push from a machine set up for another project replaced the template and,
with `--sessions`, a running session's copy (restored from its `settings.json.aidc-before`).

## Consumer note
Run `aidc sync push-settings` from the machine whose settings the cluster's sessions should
have. The first push after upgrading asks (or, with no terminal, refuses) if that machine's
settings differ from the cluster's template, whichever machine pushed it last, since no
origin was recorded before; after it, only a push from another machine with other settings
asks. `--replace-template` skips the question.
