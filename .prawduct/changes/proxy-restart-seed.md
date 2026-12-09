---
schema: 1
type: fix
scope: proxy-restart-seed
date: 2026-12-09
title: a cluster session's proxy starts again after its node restarts
---
`scripts/k8s/manifests.sh`: the proxy pod's `seed-squid-etc` init container copies squid.conf,
blocklist.txt and state-actor-tlds.txt into the pod's emptyDir and makes conf.d. The emptyDir
lives as long as the pod, so a node reboot reruns the step over it; the refresher had replaced
blocklist.txt with a file the step may not overwrite, the copy died ("blocklist.txt: Permission
denied", exit 13) and the pod stayed in CrashLoopBackOff, so the session reached nothing. Found
2026-12-09 when the reference cluster's dev node was rebooted: every other aidc pod there came
back by itself. The step now copies the image's squid.conf and state-actor-tlds.txt every time
(a same-tag rebuild then restart gets the new image's), keeps blocklist.txt when there (only the
refresher writes it, and its copy is the fresher one) and keeps conf.d. The Docker backend does
not have the step (its named volume is filled once, by Docker). Test: the rendered command run
twice against a scratch folder, the second time over a read-only, refreshed blocklist and a
changed image squid.conf.

## Consumer note
After updating, run `aidc k8s build`, then `aidc upgrade <session>` for each cluster session.
Until a session is upgraded, a node reboot can leave its proxy stuck; deleting the proxy pod
(the deployment makes a fresh one) brings it back.
