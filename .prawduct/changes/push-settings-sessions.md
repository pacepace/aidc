---
schema: 1
type: feature
scope: push-settings-sessions
date: 2026-12-16
title: push-settings lists the running sessions that keep an older settings.json, and offers to update them
closes: [pacepace/aidc#121]
---
`scripts/k8s/sync.sh`: after the template is pushed, `aidc sync push-settings` reads each
running session's own `settings.json` as the session user and lists each one that is not the
template: not changed in the session since aidc copied it, changed in the session, copied
before aidc kept the copy's hash, or none. It then asks whether to write the template into
them (`--sessions` writes without asking, `--no-sessions` only lists; not on a terminal it
does not ask). A write keeps the session's copy as `settings.json.aidc-before` and records the
new copy's hash; the session's Claude reads it at its next start.

`scripts/k8s/manifests.sh`: a new session's first copy of the template records its SHA-256 in
`.aidc-settings-from-template` (it was an empty marker), so a later push can tell the session's
own changes. A session made before this reads as "cannot be told".

Seen 2026-12-16: a setting removed on the laptop and pushed stayed in a running session until
its copy was edited by hand. Run against a cluster with `--no-sessions`: the running session
was listed as copied before the hash was kept; its copy differed from the template only in the
model its Claude had been switched to, the case the "changed in the session" warning is for.

## Consumer note
After updating, `aidc sync push-settings` lists running sessions whose settings differ and asks
whether to update them; `--sessions` or `--no-sessions` decides without asking. A session made
before this release cannot be told apart from one changed by hand, so look before saying yes:
a model chosen in a session lives in its settings.json.
