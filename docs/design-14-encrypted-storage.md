# Design 14: encrypted storage

Status: **proposed, nothing built.** Owner rulings: `.prawduct/owner-rulings.md`, 2026-12-22
"Encrypted storage". Each point below is marked *ruled*, *proposed* or *to test*.

## What it is for

A repo can say it requires encryption, and aidc then stores nothing of it on an unencrypted disk.

- **A, now** (*ruled*): someone who has the disk, or a copy of it, reads nothing.
- **B, later** (*ruled*): nor do other users or admins, while the user's storage is locked.
- **Not a goal:** an admin of the cluster while the storage is unlocked. They can read a running
  session's memory and files whatever the disk does.

## The repo's setting

`.aidc/config.yaml` in the repo, or the user's own `~/.config/aidc/config.yaml` for all repos:

```yaml
require_encryption: true
```

- *Ruled:* the repo says it for itself; that someone can edit the file is accepted.
- *Proposed:* either file can turn it on and neither can turn off what the other asks for.
- *Proposed:* `aidc create` and `aidc repo add` refuse, before anything is written, naming each place
  that is not encrypted and what fixes it. On a cluster the setting is read from GitHub before the
  repo is cloned.

## What holds a repo's content

| | On a machine (Docker) | On a cluster |
|---|---|---|
| The code | the repo's folder | the user's disk |
| Conversations, memory | `~/.claude/projects` | the user's disk |
| Copies of edited files, prompts | `~/.claude` (`file-history`, `history.jsonl`, `backups`, ...) | the claude-config claim |
| A session's home and state | Docker volumes | the session's claims |
| Audit records | `audit_dir` | the audit claims |
| `/tmp`, a session's own Docker images | the container's layer, Docker volumes | the node's own disk |
| Names of files | the sync database | the same, on the user's disk |

Conversations are synced, so each machine that syncs them must be encrypted, not only the one the
session runs on. `aidc sync` carries no per-repo choice today: `check` reports each synced machine
it can ask, and names those it cannot.

## Keys: one per user, opened either way (*ruled*)

| | After a restart | Gives |
|---|---|---|
| The user unlocks | that user's sessions wait | B |
| aidc holds the key the user gave it | they start by themselves | A |

- One user's locked storage holds up nobody else's.
- *Ruled,* for a self-run cluster: a list of machines supplies the key; with no list, or none that
  answers, it waits for the passphrase.
- *Proposed:* a listed machine **sends** the key when it sees the storage locked; the server does not
  fetch it. So no machine opens a port, and the server holds nothing that could fetch the key.
- *Proposed:* the real key is random. The server keeps one copy of it, encrypted with the user's
  passphrase, so a passphrase can be changed without re-encrypting. A key aidc holds is kept off the
  server it opens: on the cluster's control-plane nodes, or in the cloud's secret store.
- A user who loses the passphrase and every other copy of the key loses the data. Setup says so and
  prints a recovery key once.

## A machine (Docker)

*Ruled:* opt-in; without the setting everything stays where it is and nothing is checked.

```yaml
storage:
  encrypted_dir: ~/crypt/aidc
```

- With it, new sessions' volumes and the audit records live there, and `aidc storage move` moves
  `~/.claude` and the sync database there and leaves links.
- aidc, and the sync, refuse to run while that folder is not the encrypted mount, so nothing is
  written in the clear under an empty mount point.
- **Mac** (*ruled*): an M-series Mac is accepted; FileVault is optional, and `check` says whether it
  is on.
- *To test,* on throwaway folders: that Syncthing stops, and deletes nothing elsewhere, when the
  linked folder is missing.
- aidc's status-line bridge refuses a linked `~/.claude` today and must learn this case.
- Swap is the machine's own to encrypt. `check` reports it.

## A self-run cluster (ZFS)

One encrypted dataset per user, and a storage class for each whose `poolname` is that dataset.
aidc already takes its storage classes from settings (`kubernetes.storage_class`,
`kubernetes.session_storage_class`).

Measured 2026-12-22 on ZFS 2.4.1 with the OpenEBS ZFS driver 2.11.2, on a throwaway dataset:

- the driver's volumes inherit the encryption with no driver setting;
- five alternating rounds against an unencrypted volume showed no slowdown beyond the noise (reads
  came from memory; reads from disk were not measured);
- a key in use cannot be unloaded; with it unloaded a pod waits; a wrong key is refused; 12 s after
  the right one the pod started by itself with its data intact.

*To test:* a real restart of the server; reads from disk; two users' datasets, one locked.

- **Loading a key needs root on the node.** *Proposed:* one small privileged pod, installed by the
  cluster's admin, that does only this: load or unload the key of the asking user's own dataset.
- **The node's own disk** holds `/tmp` and container layers, outside the user's dataset. *Proposed:*
  a session that requires encryption gets `/tmp` and `/var/tmp` on its own encrypted volume. What it
  writes elsewhere in the container is still on the node's disk: `check` says so unless the admin
  has encrypted that too.
- `zfs send` of encrypted datasets has had corruption bugs. Nothing is sent today; look again before
  any backup is built on it (*ruled*).

## A cloud cluster (AWS)

The owner's team can create keys and storage itself.

- **Every disk is encrypted by the cloud's key service** (EBS with a KMS key, `encrypted` and
  `kmsKeyId` in the storage class). That alone gives A, and starts by itself.
- **It cannot give "the user unlocks".** Whoever runs the account can use the key, and the disk opens
  with no passphrase. That needs a second layer whose key the user holds.

| Second layer | For | Against |
|---|---|---|
| **ZFS on the EBS disks, as above** | one design and one set of tools for both clusters; tested on ours | the nodes must run Ubuntu (below); storage is tied to its node |
| A LUKS storage driver over EBS | Amazon Linux nodes too | no driver found that is tested on EBS: the one that wraps other drivers has no release; a second design to keep |
| Encrypting files inside the session | no node changes | slow for git; needs extra privileges in the sandbox |

**Can the nodes load ZFS?** The owner's main concern (2026-12-23). It depends on the node's system.
From the packages and kernel settings themselves, 2026-12-23:

| Node system | ZFS | LUKS (dm-crypt) |
|---|---|---|
| Ubuntu 24.04, kernels for AWS, Google and Azure | **in the stock kernel package**; the tools are one ordinary package | yes |
| Amazon Linux 2023 | no: it would be built for each kernel, and again at each update | yes |
| Bottlerocket | not among its packages | not in the settings read |
| EKS Auto Mode | no: AWS picks the image (Bottlerocket) and nothing can be installed | the same |

- *Proposed:* the nodes that hold encrypted storage run Ubuntu, in a node group of their own; the
  cluster's other nodes stay as they are. aidc never builds a kernel module: `check` says a node
  cannot do this, and why.
- Canonical publishes Ubuntu images for EKS (Kubernetes 1.31 to 1.37 seen). AWS's guide for them
  describes nodes the team manages itself; whether AWS's managed node groups take them is not known.
- ZFS versions differ: Ubuntu 24.04's tools are 2.2, the self-run cluster's 2.4.1. A pool made on the
  newer may not open on the older.
- **Fallback,** if the team cannot run Ubuntu nodes: Amazon's encryption with one KMS key per user.
  That is "aidc holds the key" only; "the user unlocks" would need the LUKS row.

*Proposed:* ZFS on EBS, on Ubuntu nodes. *To test* on a real EKS cluster before it is promised: the
module loads on Canonical's EKS image, the storage driver works there, and a user's disk and key
survive their node being replaced.

## Commands (names proposed)

| | |
|---|---|
| `aidc storage check` | what is encrypted, what is not, and what aidc cannot tell; changes nothing |
| `aidc storage setup` | makes the encrypted folder or dataset and its keys |
| `aidc storage unlock`, `lock` | opens it from the list, else asks; locks it |
| `aidc storage move` | copies existing data in and compares; removes the original only on a yes |
| `aidc storage keys` | adds or removes a machine, holds or stops holding the key, changes the passphrase |

aidc never formats or partitions a disk. LUKS is an encrypted file it makes, or a mount that exists.

Existing data cannot be encrypted in place: `move` copies it. The old copy's blocks stay on the disk
until overwritten, so a disk that has held it in the clear is not A-safe on that alone; `move` says so.

## Order

1. `check`, and `require_encryption` refusing on what it finds.
2. The machine's encrypted folder.
3. ZFS per user: setup, both ways to unlock, move.
4. AWS, after its test.
