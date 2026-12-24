---
scope: cluster-encryption
branch: feat/cluster-encryption
partition: serial, each chunk stands on the one before
---
# Build plan: encrypted storage per user on a cluster

Design: `docs/design-14-encrypted-storage.md`, step 3 of its Order. Owner, 2026-12-24: "The most
important thing in encryption is that it is on the cluster because that opens up using it for work".

## Goals

- The owner's: work repos can be on the cluster.
- Success: a user's storage on a self-run cluster is encrypted under a key of their own;
  `aidc storage check` shows it; a repo with `require_encryption: true` is accepted there and its
  session leaves no code, conversation, temporary file or image on the server's bare disk except
  what it writes to the container's own system folders, which `check` names; after a restart of the
  server the user's work waits until the key is there and then starts by itself.
- Both ways to open it are built: the user unlocks, or aidc holds the key they gave it.
- One user's locked storage holds up nobody else's. Existing users keep working unencrypted.
- Out of scope: AWS (step 4, its own plan, which reuses `move` and the commands), backups by
  `zfs send`, encrypting a node's system disk.
- Building changes nothing on the live cluster. A try there, and moving real users, are asked for.

## Decisions (the builder's)

- **ZFS's own wrapping is the key scheme.** ZFS already encrypts with a random key wrapped by the
  one it is given, so aidc gives it a random 32-byte key and never re-encrypts to change a
  passphrase: only aidc's copy, encrypted with the passphrase, is written again.
- **A key travels sealed.** The node pod makes a key pair at start, keeps the private half in memory
  and publishes the public half. The user's machine seals the disk key to it and writes the result
  into the user's own namespace. What etcd keeps of that opens nothing once the pod is gone.
- **The namespace is the authority.** The pod acts on a request for the dataset of the user whose
  namespace the request is in, and takes no name from the request. Writing there is what the user's
  credentials already allow and nobody else's do.
- **The pod is small and does four things**: make a dataset, load a key, unload it, report. It runs
  privileged on the storage node, in aidc's own namespace, installed by the cluster's admin.
- **Two storage classes per user** (kept and per session), named from the user, on the user's
  dataset. An admission policy refuses any other class in an encrypted user's namespace, so a
  machine with an old config cannot put a volume in the clear.
- **What a held key costs is said**: it is a Secret in aidc's namespace, on the control-plane nodes,
  not on the server it opens. It gives A, not B.
- **`/tmp`, `/var/tmp` and the session's own Docker storage go on the user's dataset**, on a claim
  that goes with the session: images built from a repo hold its code.
- **`move` works through claims, not ZFS**: a new claim, a copy, a comparison, then the new volume
  under the old name. It serves AWS too, and an interruption at any step leaves the old volume.

## Measured 2026-12-24 on the real storage node, on throwaway users since removed

ZFS 2.4.1, the OpenEBS ZFS driver, Sysbox, with the pod and manifest of chunk 01 (a stock image
carrying the script, not the built one).

- Make, lock, open, a wrong key and a lock while in use answer as the unit tests say; each user's
  dataset is its own encryption root.
- A session's inner Docker (overlay2) builds and keeps images with `/var/lib/docker`, `/tmp` and
  `/var/tmp` as folders of an encrypted claim.
- One user locked: their pod waits in `FailedMount`, the other user's keeps working. It started by
  itself 13 s after the unlock, files and image there.
- A held key opened the dataset when a new pod found it locked.
- `move`'s steps: tar kept owners, modes, times and links (2 GB in 5.3 s), and the new volume came
  up under the old claim's name.
- 2 GB read back at the same speed as from an unencrypted volume, after a remount; at 4.1 GB/s
  memory may have served some of it.
- Not tried: a restart of the server (only when the owner says when).
- `kubectl apply` fetches the cluster's 8.7 MB schema first, which took 52 s on a slow link. `move`
  must not spend a user's downtime on that.

## Chunks

### Chunk 01: the node pod and the sealed request
Done when: tests drive the real pod script against a stub `zfs` with a real seal: another user's
namespace, a replayed, truncated or foreign request, and a wrong key are refused, and no key reaches
a log, an argument list or the cluster in the clear.

### Chunk 02: an encrypted user (`aidc user add --encrypted`, `aidc storage setup`)
Done when: a new user's claims all land on their dataset, another class is refused, the passphrase
copy and the recovery key both open it, and `aidc storage check` says encrypted.

### Chunk 03: `aidc storage unlock`, `lock`, `keys`, and the machines that send the key
Done when: both ways of opening are covered by tests, a changed passphrase refuses the old one, and a
locked user's commands say so instead of hanging.

### Chunk 04: what a session leaves on the node
Done when: a session's `/tmp`, `/var/tmp` and Docker storage are on its encrypted claim, `check`
names what remains, and `require_encryption` accepts the user.

### Chunk 05: `aidc user move`: a cluster user's data onto it
Done when: a move interrupted at each step loses nothing and can be run again; docs.
Critic mode: cumulative
