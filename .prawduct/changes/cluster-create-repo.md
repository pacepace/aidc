---
schema: 1
type: feature
scope: cluster-create-repo
date: 2026-12-02
title: aidc create --repo works on the cluster as on Docker; the git agent clones the repo if needed
---
Owner ruling 2026-12-02 (supersedes 2026-11-24's "no --repo on the cluster"): aidc must be usable,
not just at parity. `scripts/k8s/session-create.sh` takes `--repo <owner/name|GitHub URL|local
working copy>`, or the local working copy it is run in when its origin is on GitHub
(`k8s_repo_for` in lib.sh, sharing `k8s_github_slug` with repo-add.sh). It runs repo-add.sh first
(clone or adopt) and starts the session in the clone; a clone that fails stops the create before
anything is made. A create from a plain folder behaves as before. Also: k8s_images_check takes a list of images, and mcp start,
broker start and git setup run it for their own image before applying, so a failed build can no
longer roll a running service onto a missing image (a live outage on 2026-12-02); the cluster
create's attach hint is `aidc attach <name>`. `aidc list` (and `aidc status` with no name) with both Docker and a
cluster is one table, each row's WHERE `this machine` or `cluster`, one combined count. A bare session name on both backends is refused,
naming --backend (lib/git-common.sh, aidc_session_backend). The MCP server's session_create on the cluster passes an owner/name
repo as --repo; in the server the create requires it already on the disk (git-repos list).

## Consumer note
On the cluster, working on a repo is `aidc create <name> --repo <owner/name>` then `aidc attach
<name>`; no `aidc repo add` first and no local folders.
