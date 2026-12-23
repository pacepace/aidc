---
schema: 1
type: feature
scope: storage-check
date: 2026-12-23
title: aidc storage check, and require_encryption refuses a repo whose storage is not encrypted
closes: []
---
Design 14's first step. `scripts/lib/encryption.sh` judges what holds a path (yes, no, unknown);
`scripts/k8s/encryption.sh` what the cluster shows or an admin declared. `aidc create` and `aidc repo
add` refuse on both backends (SEC-10); on a cluster the repo's setting is read from GitHub by a new
gitctl verb, `requires-encryption`, before anything is fetched. Unknown refuses.

Run for real 2026-12-23: on a machine with one LUKS mount, plain LVM and ZFS without encryption,
each was named rightly; read-only on a live cluster, whose ZFS classes do not say.

## Consumer note
On a cluster run `aidc git setup` after updating: `aidc repo add` and `aidc create --repo` ask the
git container a question an older one cannot answer, and stop. For repos that require encryption an
admin also runs `aidc user add <user>` again (the MCP server's new read rights).
