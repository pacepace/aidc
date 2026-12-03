---
schema: 1
type: fix
scope: user-rebuild
date: 2026-12-03
title: aidc rebuild from a cluster user's machine checks this version's images instead of failing on the registry
---
`scripts/k8s/k8s-build.sh`: when `kubectl auth can-i create pods -n <system ns>` answers no (a
cluster user's kubeconfig), the build does not look for the registry (a user cannot see it, so it
said "no ready registry" on a working cluster, found live 2026-12-03 on the owner's Mac). It says
building is the admin's, runs k8s_images_check in the user's own namespace for every role of the
build's inventory (k8s_all_image_roles in manifests.sh, dev-base last), and exits 0 when they pull,
1 naming the admin's step when one does not; no answer in time is said as not known yet
(K8S_IMAGES_CHECK_RESULT, set by k8s_images_check). Only the admin is told "rebuilding the
cluster's images" (AIDC_K8S_BUILD_VIA_REBUILD from cmd-rebuild.sh). `aidc update`'s advice
(lib/git-common.sh, aidc_rebuild_advice) names `aidc rebuild` for the cluster. Released as
v2.0.0-beta.8.

## Consumer note
A cluster user runs `aidc rebuild` after `aidc update` as before; it now answers whether the
admin has built this version's images rather than failing.
