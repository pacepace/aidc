---
schema: 1
type: fix
scope: broker-staging-in-cluster
date: 2026-12-15
title: the cluster's broker is given its staging folder at start, where it cannot make one
closes: []
---
`scripts/k8s/manifests.sh`: the broker Deployment's root init step (`accounts-dir`) now also mounts
the sessions' claim and makes `/claude-config/.broker-staging` there, owned by the broker's user,
0700, removing a link left under that name first. The top folder of that claim is root's, and the
broker runs as uid 1000, so the `mkdir` in `stage_dir` (change record `broker-session-writes`) was
refused: on a cluster every pass of v2.0.0-beta.21's broker failed and no session's login was
written. On Docker the top folder is the broker's own, which is why the unit suites, the run inside
the broker image and the smoke run all passed.

`broker/claude-broker.sh`: `stage_dir` logs what it could not make, and why, in place of a bare
`mkdir: Permission denied`.

Found by the first rollout to a cluster. `broker-session-writes` had said it was not checked on
one. The init step's command was run as written in the init image against a root-owned folder with
a link planted at the name: the folder came out the broker's, 0700, and uid 1000 could make a temp
file in it and nothing beside it. On the affected cluster the folder was made by hand the same
way, after which the broker wrote the session's login on its next pass.

## Consumer note
A cluster on v2.0.0-beta.21: its broker writes no session's login until this fix is in place.
After updating, `aidc rebuild` and `aidc claude broker start`. Docker is not affected.
