---
schema: 1
type: feature
scope: beta3-parity
date: 2026-12-01
title: Docker and Kubernetes at parity; one MCP token for both servers; aidc's own untagged images pruned; every tap line gets the aidc command
---
Build plan `beta3-parity`. The cluster create gained `--trust-repo-config`, `--resume`/`--no-resume`,
an image check before anything is applied (a short-lived Deployment the node pulls each image
for, deleted after; a leftover one is deleted first), a freeze warning and a `share_*` note; the
Docker create gained the cluster's size and GPU flags (the CPU request as `cpu_shares`, a
shared quantity grammar in `scripts/lib/quantity.sh`). `aidc status` without a name covers both
backends; `--backend` passes through to every command that serves one; `aidc rebuild --backend
kubernetes` is `aidc k8s build --force`; `aidc config <session>` reads a cluster session's
snapshot; `aidc sync` refuses Docker; `git.*` keys on both backends; new `aidc k8s teardown`.
The token file is the single source of the MCP token for both servers; aidc's image builds carry
an `org.aidc.image` label and prune removes aidc's untagged ones; the release re-renders every
older `aidc@X.Y` formula. Live-checked on the cluster: a create's image check (present and
missing version), `aidc config <cluster session>`, `aidc k8s teardown --dry-run`, `aidc status`.

## Consumer note
The first cluster MCP start after upgrading puts `~/.config/aidc/mcp-token` into the cluster's
Secret (and restarts the server if it differed); callers that read the file are unaffected.
`git.mode`/`git.storage_warn` now apply on both backends. `aidc images prune` finds aidc's
untagged images from this version on; run `docker image prune` once for older ones.
