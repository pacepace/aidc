---
schema: 1
type: fix
scope: upgrade-seed-command
date: 2026-12-10
title: aidc upgrade gives a session's proxy the commands a new session gets
---
`scripts/k8s/session-upgrade.sh` patches a session's proxy Deployment by moving each aidc
container to this version's image, and copied a container's command only for the ones its patch
named by hand (names). The `seed-squid-etc` init container was not one, so beta.16's seed fix
(proxy-restart-seed) reached new sessions only: after the beta.16 rollout on 2026-12-10 the
upgraded session's proxy still ran the old command, found by reading the Deployment back.
`k8s_proxy_commands <session>` in `scripts/k8s/manifests.sh` now holds the command of every
proxy container that has one (claude-dirs, claude-projects, seed-audit, seed-squid-etc, names);
the render takes each from it and the upgrade patch sets them all, so no hand-kept list decides
which commands an upgraded session gets. A failure to work them out stops the upgrade before
anything changes, with its own message. Tests: every proxy container the render gives a command
gets the same command from the upgrade (shown failing with the upgrade's command copy removed);
the stub proxy carries all four init steps with old commands; the patch is read from the log
after `--type=strategic -p`, as a command can now hold `mkdir -p`.

## Consumer note
After updating, run `aidc k8s build`, then `aidc upgrade <session>` for each cluster session.
