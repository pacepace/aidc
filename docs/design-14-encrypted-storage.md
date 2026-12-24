# Design 14: encrypted storage

Status: **agreed 2026-12-23; the first two steps (see Order) are built, the third is being built, AWS waits for its test.** Owner rulings: `.prawduct/owner-rulings.md`, 2026-12-22
"Encrypted storage" and 2026-12-23. Each point below is marked *ruled*, *proposed* or *to test*.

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
- *Built:* either file can turn it on and neither can turn off what the other asks for.
- *Built* (SEC-10, CLI-28): `aidc create` and `aidc repo add` refuse, before anything is written, naming each place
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
| Names of files | the sync database | the sync pod's own claim |
| Copies of conversations | the MCP server's state folder | the transcripts claim |

Conversations are synced, so each machine that syncs them must be encrypted, not only the one the
session runs on. `aidc sync` carries no per-repo choice today: `check` names each synced
machine and says to run it there: one machine cannot see another's disks.

## Keys: one per user, opened either way (*ruled*)

| | After a restart | Gives |
|---|---|---|
| The user unlocks | that user's sessions wait | B |
| aidc holds the key the user gave it | they start by themselves | A |

- One user's locked storage holds up nobody else's.
- *Ruled,* for a self-run cluster: a list of machines supplies the key; with no list, or none that
  answers, it waits for the passphrase.
- *Built:* a listed machine (`aidc storage keys keep` on it) **sends** the key when it sees the
  storage locked, looking each minute from the user's crontab; the server does not fetch it. Storage
  its user locked by hand is left locked. So no machine opens a port, and the server holds nothing that could fetch the key.
- *Proposed:* the real key is random. The server keeps one copy of it, encrypted with the user's
  passphrase, so a passphrase can be changed without re-encrypting (on AWS this copy stays with the
  user, and the secret goes to KMS). A key aidc holds is kept off the
  server it opens: on the cluster's control-plane nodes, or in the cloud's secret store.
- A user who loses the passphrase and every other copy of the key loses the data. Setup says so and
  prints a recovery key once.

## A machine (Docker)

*Ruled:* opt-in; without the setting everything stays where it is and nothing is checked.

```yaml
storage:
  encrypted_dir: ~/crypt/aidc
```

- *Built* (CLI-30): with it, new sessions' volumes live there, and `aidc storage move` moves
  `~/.claude`, `~/.claude.json`, the audit records, the MCP server's state, the sync database and
  Docker's shared volumes there and leaves links.
- The folder is one inside the mount, not the mount point: Claude writes through a link into an
  empty mount point, and through one a level deeper it cannot (measured). A marker file in it says
  it is the real one.
- *Built:* aidc, and the sync, refuse to run while that folder is not the encrypted mount, so nothing is
  written in the clear under an empty mount point.
- **Mac** (*ruled*): an M-series Mac is accepted; FileVault is optional, and `check` says whether it
  is on.
- *Measured* on throwaway folders: with the linked folder missing Syncthing stops, deletes nothing
  elsewhere, writes nothing, and catches up once it is back; with its own database missing it does
  not start.
- Docker's short mount form makes a missing folder, in the clear, when a container starts: with the
  setting aidc uses the form that fails.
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

Measured 2026-12-24 with aidc's own storage pod: a session's inner Docker works with its storage on
an encrypted volume; with two users, one locked, the other's sessions went on; a held key opened a
dataset the pod found locked. *To test:* a real restart of the server.

- **Loading a key needs root on the node.** *Built* (SEC-12): one small privileged pod
  (`storage/zfs-keys.sh`), installed by `aidc user add --encrypted`, that makes, opens and locks the
  asking user's own dataset. A user asks with a ConfigMap in their namespace, and the namespace says
  whose dataset it is. A key in it is sealed to the pod's public key for that namespace, request and
  verb; the pod's key pair is replaced after each, and its private half is only in its memory, so
  what the cluster keeps of a request opens nothing.
- *Built:* the user's own key is made on their machine. The cluster keeps it encrypted with their
  passphrase, and they are shown it once, as the recovery key.
- *Built:* a user is an encrypted one when their disk is on their own storage class. aidc then puts
  every claim of theirs on it, whatever a machine's config says, and the cluster refuses any other.
- **The node's own disk** holds `/tmp` and container layers, outside the user's dataset. *Built:*
  every session of a user with encrypted storage has `/tmp`, `/var/tmp` and its inner Docker on an
  encrypted volume made and deleted with its pod (`kubernetes.scratch_size`), and the git container
  its `/tmp`. What a session writes elsewhere in the container, the addresses it asked for and what
  its containers print are still on the node's disk: `check` says so unless the admin has encrypted
  that too.
- `zfs send` of encrypted datasets has had corruption bugs. Nothing is sent today; look again before
  any backup is built on it (*ruled*).

## A cloud cluster (AWS)

The owner's team can create keys and storage itself. *Ruled* 2026-12-23: it must not need Ubuntu
nodes, which rules ZFS out there: Amazon Linux 2023 and Bottlerocket do not ship it.

*Proposed:* Amazon's own disk encryption (EBS), with **one KMS key per user** and a storage class for
each user naming that key (`encrypted`, `kmsKeyId`). It needs nothing installed on the nodes, so it
does not depend on their system. aidc already takes its storage classes from settings.

| | The user's KMS key | After its disks are detached |
|---|---|---|
| aidc holds the key | an ordinary one, always usable | they attach by themselves |
| The user unlocks | one whose secret the user supplies ("imported key material") | they cannot attach until the user supplies it again |

How the user's unlock works, from AWS's documentation:

- `unlock` hands the secret to KMS with an expiry a few minutes ahead, long enough for the disks to
  attach. AWS then deletes it. A disk already attached keeps working.
- With the secret gone the key is unusable, attaching a disk fails, and the pod waits. The same
  secret, supplied again, makes the key usable. AWS says it cannot recover a deleted one.
- `lock` stops the user's sessions so that their disks detach, and deletes the secret if it is there.
- Who may supply or delete the secret is set in the key's own policy.
- KMS costs $1 a month for each key.

What it does not do:

- **A lock takes effect when the disks detach.** Until then they are open. A node that restarts
  without its disks detaching probably comes back by itself (*to test*); one that is replaced waits.
- An account admin can copy the data while it is unlocked, as on any cluster.
- The nodes' own disks (`/tmp`, container layers) need encryption turned on too, in the node group's
  settings; one key for all users there.

*To test* on a real EKS cluster before it is promised, since AWS's pages do not say it outright: that
EBS takes a key with a supplied secret; that old disks open once it is supplied again; what a node's
restart, stop and replacement each do; that a waiting pod starts by itself after the unlock.

Looked at and not proposed: ZFS on EBS (Ubuntu nodes: one command on a cluster made with eksctl,
otherwise the team keeps the image and its start-up script itself; not possible in EKS Auto Mode);
a LUKS storage driver (none found that is tested on EBS); encrypting files inside the session (slow for
git, and needs extra privileges in the sandbox).

## Commands (names proposed)

| | |
|---|---|
| `aidc storage check` | what is encrypted, what is not, and what aidc cannot tell; changes nothing |
| `aidc storage setup` | makes the encrypted folder or, with `--cluster`, the dataset and its key |
| `aidc storage unlock`, `lock` | opens it from the list, else asks; locks it |
| `aidc storage move`; on a cluster `aidc user move <name>`, by an admin, since only an admin may give a volume to another claim | copies existing data in and compares; removes the original only on a yes |
| `aidc storage keys` | adds or removes a machine, holds or stops holding the key, changes the passphrase, replaces the key |

aidc never formats or partitions a disk. LUKS is an encrypted file it makes, or a mount that exists.

Existing data cannot be encrypted in place: `move` copies it. The old copy's blocks stay on the disk
until overwritten, so a disk that has held it in the clear is not A-safe on that alone; `move` says so.

## Order

1. `check`, and `require_encryption` refusing on what it finds.
2. The machine's encrypted folder.
3. ZFS per user: setup, both ways to unlock, move.
4. AWS, after its test.
