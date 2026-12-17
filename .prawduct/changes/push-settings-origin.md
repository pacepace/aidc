---
schema: 1
type: fix
scope: push-settings-origin
date: 2026-12-16
title: push-settings asks before one machine's settings replace the template another pushed
closes: []
---
`scripts/k8s/sync.sh`: the template write (`SYNC_TEMPLATE_WRITE`) records the pushing
machine's short host name beside it, `/var/syncthing/shared/settings.template.from`. Before a
push, `sync_template_origin_check` reads the cluster's template hash and origin
(`SYNC_TEMPLATE_READ`): a template with other content pushed from another machine, or before
the origin was recorded, is replaced only on a yes at a terminal or with `--replace-template`;
otherwise nothing is pushed, the sessions step included. An unreadable template refuses the
same way.

Seen 2026-12-16: a push from a machine set up for another project replaced the template and,
with `--sessions`, a running session's copy (restored from its `settings.json.aidc-before`).

## Consumer note
Run `aidc sync push-settings` from the machine whose settings the cluster's sessions should
have. The first push after upgrading, from a machine other than the one that last pushed,
asks (or, with no terminal, refuses) once if the settings differ; `--replace-template` skips
the question.
