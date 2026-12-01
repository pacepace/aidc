---
schema: 1
type: feature
scope: images-prune
date: 2026-12-01
title: aidc images prune removes old aidc images on Docker and in the cluster's registry
---
`aidc images prune [--dry-run] [--backend docker|kubernetes]` (scripts/cmd-images.sh, with the
cluster half in scripts/k8s/images-prune.sh) removes every aidc image of an older version (or of no
version), keeping this version's, any newer version's, and any a container, pod or workload
template uses. In the cluster it also removes
untagged builds left by rebuilding under one tag, never a manifest a kept image's index lists,
then runs the registry's garbage collection and restarts the registry, because its in-memory
layer cache could otherwise tell a later push that a deleted layer is still there. It refuses
while a build's builder pod is running (or when it cannot tell), and drops from this machine's
record of pushed digests the images it removed from that cluster.

## Consumer note
`aidc images prune` frees the space old versions' images take: on Docker with no flag (or your
default backend), in the cluster with `--backend kubernetes`. `--dry-run` shows what would go.
