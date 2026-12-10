---
schema: 1
type: fix
scope: upgrade-seed-command
date: 2026-12-10
title: aidc upgrade gives a session's proxy the current squid seed command
---
`scripts/k8s/session-upgrade.sh` patches a session's proxy Deployment by moving each aidc
container to this version's image, with named exceptions that also get their current command or
settings (names, squid). The `seed-squid-etc` init container was not one, so beta.16's seed fix
(proxy-restart-seed) reached new sessions only: after the beta.16 rollout on 2026-12-10 the
upgraded session's proxy still ran the old command, found by reading the Deployment back. The
seed command is now `k8s_squid_seed_command` in `scripts/k8s/manifests.sh`, used by the render
and by the upgrade patch, as `k8s_names_command` is. Test: the upgrade patch's seed command
equals the render's (the stub proxy's seed step now carries an old command).

## Consumer note
After updating, run `aidc k8s build`, then `aidc upgrade <session>` for each cluster session.
