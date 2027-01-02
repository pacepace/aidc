# Encrypted storage

`aidc storage check` says, for every place that holds a repo's content, whether its disk is
encrypted: the repo, Claude's folder (conversations), the audit records, Docker's storage, `/tmp`,
the sync database, the MCP server's copies of conversations, and on a cluster your disks and the nodes' own. It changes nothing. It knows
LUKS, ZFS, FileVault and an M-series Mac's own disk; what it cannot tell it says it cannot tell.

A repo that must not reach a plain disk says so in its `.aidc/config.yaml`:

```yaml
require_encryption: true
```

`aidc create` and `aidc repo add` then refuse it, before anything of it is written, until every one
of those places is encrypted, and name the ones that are not. In your own config the setting covers
every repo. A session made before the setting is not checked again, and other
machines your conversations sync to (`aidc sync`) are not checked from here: run the check on each.
With `share_scratchpad: false`, `/tmp` is not used.

**On this machine**, an encrypted disk you unlock yourself (LUKS, gocryptfs, an encrypted volume on a Mac) can hold
everything aidc and Claude keep. aidc does not make the disk; it uses a folder in it:

```bash
aidc storage setup ~/crypt/aidc   # makes the folder and names it in your config (storage.encrypted_dir)
aidc storage move                 # moves what is here already into it; asks first
aidc storage check
```

The folder must be *inside* the mounted disk, not the mount point. `move` leaves a link where each
thing was (`~/.claude`, `~/.claude.json`, `~/aidc-audit`, the MCP server's state, the sync database),
compares every copy with its original, and asks again before it removes the originals. Claude,
Syncthing and aidc's own Docker services have to be stopped for it; it names what still runs.
Some of the files belong to aidc's containers' users, so Docker itself has to run. Stopped halfway, run it again. What was once on a plain disk can be read from it until it is overwritten.

While the disk is locked, aidc commands that write here refuse, sessions, the MCP server and
Syncthing do not start, and nothing is written in the clear. After a restart of the machine: unlock
it, start Syncthing, and `docker start` the containers or restart Docker.

On Linux new Docker sessions keep their volumes, their own Docker's storage and `/tmp` in it too.
Sessions made before keep theirs where they are until you kill them. What a session writes elsewhere
in its container (a package it installs) and its containers' logs stay in Docker's storage, so
`require_encryption` still refuses there until Docker's own storage is on an encrypted disk. On a Mac, and with Docker
Desktop, volumes are in the VM's disk file: put that on an encrypted disk.

**On your own cluster, with ZFS** (the OpenEBS ZFS driver), each user can have encrypted storage under
a key only they have. An admin gives it, once this version's images are built (`aidc k8s build`):

```bash
aidc user add alice --encrypted      # the admin: storage of alice's own, and what opens it
aidc storage setup --cluster         # alice: makes the key under a passphrase, shows a recovery key once
aidc user move alice                 # the admin, when alice had data there already: copies and compares it
aidc user move alice --delete-old    # later, when all is well: deletes the unencrypted originals
```

`move` stops alice's sessions and services while it copies, and starts them again; Claude resumes each
conversation, but the images and volumes of a session's own Docker are deleted. Stopped halfway, run it again.

After a restart of the server the storage is locked and alice's sessions wait, nobody else's. It is
opened in one of three ways, and the sessions then start by themselves:

```bash
aidc storage unlock                  # alice types the passphrase, from any of their machines
aidc storage keys keep               # or: this machine keeps the key and sends it, each time it is needed
aidc storage keys hold               # or: aidc keeps it on the cluster, where an admin can read it
```

`aidc storage lock` stops the sessions (their own Docker's images and volumes go too) and closes it. `aidc storage keys` says who has the key;
`keys passphrase` changes the passphrase, and `keys replace` makes a new key when one may have been
seen, or a machine that kept it is lost. With the passphrase, the recovery key and every kept copy
gone, the data is gone.

This keeps the data from whoever has the disk or a copy of it, and, unless the key is held there,
from everyone while it is locked. While it is open, an admin of the cluster can read it. What a
session installs outside your folders, the addresses it asks for and what its containers print stay
on the server's own disk.

On any cluster, a storage class shows EBS's own encryption. For any other encrypted storage, and for the
nodes' own disks, an admin declares it, and aidc takes their word:

```bash
kubectl annotate storageclass <class> aidc/encrypted=true
kubectl annotate node <node> aidc/encrypted=true
```

`aidc repo add` asks GitHub for the setting through your git container before it fetches anything, so
the container must be this version's: `aidc upgrade git`. A session your orchestrator creates on a
cluster is held to the same: an admin runs `aidc user add <user>` again once, for the MCP server's
right to read what is declared, and the server itself must be this version's: `aidc upgrade mcp`,
which also gives it your own config's setting. On Docker the MCP server cannot see the machine's disks and refuses such a repo.
