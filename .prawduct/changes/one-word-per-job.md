---
schema: 1
type: feature
scope: one-word-per-job
date: 2026-12-23
title: one word per job, upgrade moves anything that runs, start and stop turn it on and off
closes: []
---
`aidc upgrade` takes aidc's own parts (`scripts/part-upgrade.sh`) and `--all`
(`scripts/upgrade-all.sh`), each through the part's own start code (`scripts/docker/parts.sh`,
`scripts/k8s/parts.sh`); `aidc status` lists what runs with its version (`scripts/versions.sh`).
CLI-29. `aidc git setup` is an older name of `aidc git start`.

## Consumer note
After `aidc update` and `aidc rebuild`, `aidc upgrade --all` replaces upgrading each session and
starting each service again. No new session may be named `mcp`, `broker` or `sync`.
