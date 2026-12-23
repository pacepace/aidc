---
scope: storage-check
branch: feat/storage-check
---
# Build plan: `aidc storage check` and `require_encryption`

Design: `docs/design-14-encrypted-storage.md`, step 1 of its Order. Owner ruling 2026-12-23
"Encrypted storage: the design is agreed, its first piece starts".

## Goals

- The owner's: work repos can be on aidc without their content reaching an unencrypted disk.
- Success: on a machine and on a cluster, `check` names every place that holds a repo's content and
  says encrypted, not encrypted, or cannot tell, and why; a repo that requires encryption is refused
  before anything of it is written, naming what fails.
- Out of scope: making, unlocking or moving anything (design steps 2 to 4).

## Decisions (the builder's; the owner has seen none of them one by one)

- **"Cannot tell" refuses**, as "not encrypted" does: a guess would be the silent failure this is for.
- **Either file turns it on, neither turns it off** (design): `false` in a repo does not undo the
  user's `true`. So it is a "tighten" key under SEC-09 and applies without `--trust-repo-config`.
- **A cluster's storage class is believed when its parameters say so (EBS `encrypted: "true"`) or an
  admin declared it** with the annotation `aidc.dev/encrypted: "true"`. A ZFS class cannot show it:
  the volumes inherit it from the dataset. Only an admin can write a class, so a session cannot forge it.
- **The nodes' own disk** is declared the same way, on the node. Undeclared, a cluster refuses.
- **In the aidc-mcp container** the host's disks cannot be examined: `session_create` of a repo that
  requires encryption is refused there, saying to create it with the CLI on the machine.
- **Swap** is reported and refuses nothing: the design leaves it to the machine.

## Chunks

### Chunk 01: `aidc storage check` on a machine
`scripts/lib/encryption.sh` (what a path's storage is: crypt layer, ZFS, Mac) and
`scripts/cmd-storage.sh`. Places: the repo, `~/.claude`, the audit dir, Docker's storage, `/tmp`,
the sync database, swap. Exit 0 all encrypted, 1 otherwise.
Done when: unit tests with stubbed tools cover each answer; run for real on this machine; docs.

### Chunk 02: `require_encryption` on Docker
The key in `config.sh`, the refusal in `cmd-create.sh` before anything is made.
Done when: tests show a refused create leaves nothing behind, and one on encrypted storage goes on.

### Chunk 03: the cluster
`check` on the Kubernetes backend, and the refusal in `aidc create` and in `aidc repo add`, the
latter reading the repo's setting from GitHub before the clone.
Done when: tests, and a run against the live cluster (read-only, and one refused create).
Critic mode: cumulative
