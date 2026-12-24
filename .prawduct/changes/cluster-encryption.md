---
schema: 1
type: feature
scope: cluster-encryption
date: 2026-12-24
title: encrypted storage per user on a self-run cluster
---
**Why:** a repo that requires encryption can then be worked on in the cluster (owner ruling 2026-12-24).

**What:**
- Chunk 01 (`storage/zfs-keys.sh`, image `aidc/storage`, SEC-12): a privileged pod on the storage
  node makes, opens and locks one encrypted ZFS dataset per user. A key reaches it sealed for one
  request of one namespace, to a key pair used once.
- Chunk 02 (`aidc user add --encrypted`, `scripts/k8s/storage.sh`, `k8s_settle_storage`): two storage
  classes per user on their dataset, an admission policy that refuses any other, and the user's key
  made on their machine.
- Chunk 03: `aidc storage unlock`, `lock` and `keys`; `keys keep` has a machine send the key from cron;
  commands that would wait for a locked session say so.
- Chunk 04 (`k8s_scratch`): their sessions' temporary files and inner Docker are on their storage, so
  `require_encryption` accepts them; `aidc storage check` names what stays on the node's disk.
- Chunk 05 (`scripts/k8s/user-move.sh`, `storage/copy-claims.sh`): `aidc user move` puts what a user
  has onto it; stopped at any step it loses nothing.
- Also (`result` in `gitctl/git-requests.sh`): an answer over 128 KiB was one argument to jq, which
  Linux refuses, so the session's `gh` waited for a result that was never written.
- Also: `printf '%s\n' "$lines" | head -n1` under `pipefail` fails now and then on a busy machine (bash
  writes line by line, and head has gone): `aidc mcp start` stopped without a word, and
  `requires_encryption` in `gitctl/gitctl-cred.sh` could answer "no". Gone from the scripts, with a
  guard in `test-lib-self-contained.sh`.
- `aidc k8s build` puts the storage pod on the version it built.

## Consumer note

`aidc user add <name> --encrypted`, then the user's `aidc storage setup --cluster`, give a cluster
user storage encrypted under a key of their own. It needs a self-run cluster with ZFS and the new
`aidc/storage` image (`aidc k8s build`). Users without it are unchanged.
