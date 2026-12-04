---
schema: 1
type: fix
scope: prune-verify
date: 2026-12-04
title: the cluster's image prune checks every kept image is whole afterwards
---
`scripts/k8s/images-prune.sh`: after the collection and restart, each kept tag's manifest is
walked in the registry pod (an index's manifests by file and revision link, an image manifest's
config and layers by file, never reading a layer), and a kept image missing a part fails the prune
with `aidc k8s build --force --only <role>` for each. Found 2026-12-04: after the beta.14 release
prune, squid's and broker's beta.14 indexes each listed a platform manifest the registry no longer
held; the cause is not known (the prune's removal list protects a kept index's manifests, and a
garbage-collection dry run afterwards would delete none of them). Tests: a missing manifest file,
a missing revision link.

## Consumer note
Nothing to do. If a prune fails this way, run the build it names.
