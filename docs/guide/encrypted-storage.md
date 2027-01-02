# Encrypted storage

See what is encrypted now:

```bash
aidc storage check
```

| I want to… | |
|---|---|
| make aidc refuse a repo that would touch a plain disk | [Require it for a repo](#require-it-for-a-repo) |
| keep what aidc and Claude store here on an encrypted disk | [On your machine](#on-your-machine) |
| encrypt my storage on a cluster we run ourselves | [On your own cluster, with ZFS](#on-your-own-cluster-with-zfs) |
| use a cluster whose disks are encrypted some other way | [On any other cluster](#on-any-other-cluster) |

`check` looks at every place that holds a repo's content:

- **on your machine:** the repo, Claude's folder (your conversations), the audit records, Docker's storage, `/tmp`, the sync database and
  the MCP server's copies of conversations
- **on your cluster:** your disks and the machines' own. `--on local` leaves the cluster out

It changes nothing. It knows LUKS, ZFS, gocryptfs, FileVault and an M-series Mac's own disk, among others. What it cannot tell, it says it
cannot tell. It checks the repo you are in; to check another, name its folder.

## Require it for a repo

In the repo's `.aidc/config.yaml`:

```yaml
require_encryption: true
```

`aidc create` and `aidc repo add` then refuse the repo, before anything of it is written, until every one of those places is encrypted.
They name the ones that are not. "Cannot tell" counts as not encrypted.

- In your own `~/.config/aidc/config.yaml` it covers every repo.
- With `share_scratchpad: false`, `/tmp` is not used and does not count.
- **Sessions made before the setting are not checked again.**
- **Other machines your conversations sync to are checked only if they are [connections](connections.md#add-another-machine).** On any
  other, run `aidc storage check` there.
- On a cluster, aidc asks GitHub for the setting before it fetches the repo. Your git container must be this version's: `aidc upgrade git`.

**Sessions an orchestrator creates:**

- On a cluster they are held to the same. Once, an admin runs `aidc user add <user>` again and you run `aidc upgrade mcp`, which also
  gives the server your own config's setting.
- On Docker such a repo is refused: the MCP server cannot see your machine's disks. Create the session yourself.

## On your machine

You need an encrypted disk that you unlock yourself: LUKS, gocryptfs, or an encrypted volume on a Mac. aidc does not make the disk. It
uses a folder in it:

```bash
aidc storage setup ~/crypt/aidc   # makes the folder, and names it in your config (storage.encrypted_dir)
aidc storage move                 # moves what is already here into it; asks first
aidc storage check
```

The folder must be *inside* the encrypted disk, not the place where the disk is mounted.

**What `move` does:**

- It moves `~/.claude`, `~/.claude.json`, the audit records, the MCP server's state, the sync database and, on Linux, the Docker volumes
  your sessions share. It leaves a link where each was.
- **Stop Claude, Syncthing, your sessions and aidc's own Docker services first.** It names what still runs. A session that uses a shared
  volume has to be killed, and it says which.
- **Docker itself has to run,** as some files belong to aidc's containers.
- It compares every copy with its original, and asks again before it removes the originals. A Docker volume is replaced as soon as its copy
  matches.
- If it stops halfway, run it again.

What was once on a plain disk can be read from it until it is overwritten.

### When the disk is locked

Nothing is written in the clear: aidc commands that write here refuse, and sessions, the MCP server and Syncthing do not start.

After a restart of your machine: unlock the disk, start Syncthing, then `docker start` the containers or restart Docker.

### What Docker keeps outside it

- **On Linux,** new sessions keep their volumes, their own Docker's storage and `/tmp` in the folder. Older sessions keep theirs where
  they are until you kill them.
- What a session writes elsewhere in its container, such as a package it installs, and its containers' logs stay in Docker's storage. So
  `require_encryption` still refuses until that is on an encrypted disk too.
- **On a Mac, and with Docker Desktop,** volumes are in one large disk file. Put that file on an encrypted disk.

## On your own cluster, with ZFS

Each person can have storage under a key only they have. The cluster needs the OpenEBS ZFS driver, with a storage class whose `fstype` is
`zfs`. Once this version's images are built (`aidc k8s build`):

| Step | Who | |
|---|---|---|
| 1 | admin | `aidc user add alice --encrypted` |
| 2 | alice | `aidc storage setup --cluster` |
| 3 | admin, if alice had data there already | `aidc user move alice` |
| 4 | admin, later, when all is well | `aidc user move alice --delete-old` |

**Step 2 makes the key.** Alice chooses a passphrase of 12 characters or more, and is shown a recovery key once. **With the passphrase, the
recovery key and every kept copy gone, the data is gone.**

**Step 3 stops alice's sessions and services** while it copies and compares, and starts them again. Claude resumes each conversation, but
the images and volumes of a session's own Docker are deleted. If it stops halfway, run it again. Until step 4 the old, unencrypted volumes
are kept.

### After the server restarts

The storage is locked, and alice's sessions wait. Nobody else's do. Once it is opened, the sessions start by themselves. Alice chooses how:

| | How it opens | |
|---|---|---|
| `aidc storage unlock` | alice types the passphrase, from any of her machines | nobody else can open it |
| `aidc storage keys keep` | this machine keeps the key and sends it within a minute or two | the machine must be on, with `cron` running and a valid login to the cluster |
| `aidc storage keys hold` | by itself: aidc keeps the key on the cluster | an admin can read the key at any time |

`unlock --recovery` takes the recovery key instead of the passphrase. `keys forget` undoes `keep`, and `keys release` undoes `hold`.

### Lock it, and look after the key

```bash
aidc storage lock                # stops your sessions, git container and MCP server, and closes it
aidc storage keys                # who has the key
aidc storage keys passphrase     # change the passphrase
aidc storage keys replace        # a new key and recovery key
```

- `lock` deletes the images and volumes of the sessions' own Docker. It stays locked until you run `aidc storage unlock`, even if a
  machine keeps the key. If aidc holds the key, run `keys release` first.
- **Use `keys replace`** when someone may have seen the key, or a machine that kept it is lost. Then run `keys keep` again on your other
  machines that kept it.

### What it protects against

| | Locked | Open |
|---|---|---|
| someone with the disk, or a copy of it | cannot read it | cannot read it |
| an admin of the cluster | cannot read it, unless aidc holds the key | can read it |

What a session installs outside your folders, the addresses it asks for and what its containers print stay on the server's own disk.

## On any other cluster

Amazon's disk encryption (EBS) is recognised when the storage class turns it on. For any other encrypted storage, and for the machines' own
disks, an admin says so, and aidc takes their word:

```bash
kubectl annotate storageclass <class> aidc/encrypted=true
kubectl annotate node <node> aidc/encrypted=true
```

The design, and the reasons behind it: [Design 14](../design-14-encrypted-storage.md).
