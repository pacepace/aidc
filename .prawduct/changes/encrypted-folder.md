---
schema: 1
type: feature
scope: encrypted-folder
date: 2026-12-23
title: a machine's encrypted folder (design-14, step 2)
---
**Why:** work repos can be on aidc only when their content never reaches an unencrypted disk (owner
rulings 2026-12-22 and 2026-12-23, "Encrypted storage").

**What:**
- Chunk 01: `storage.encrypted_dir` in the user's own config names a folder inside an encrypted
  mount. While it is not there (locked), or is not shown to be encrypted, or is the mount point
  itself, every command that writes on this machine refuses and says why; `aidc storage check` shows
  its state. Without the setting nothing is checked. A marker file, not the encryption of the path,
  says the folder is the real one. Run for real on a LUKS mount and on a plain disk.
- Chunk 02 (`scripts/docker/storage.sh`): with the setting, every folder of the machine is mounted in
  the form that fails when it is not there; a new session's volumes, and new ones for its own Docker,
  `/tmp` and `/var/tmp`, are folders in it (not on a Mac or Docker Desktop, whose volumes are in a
  VM's disk file, nor when Docker's storage is encrypted already); `aidc kill` removes their files.
  Run for real 2026-12-23 with a throwaway session: locked, none of its containers started and
  nothing was written; unlocked, all did, files intact.
- Chunk 03 (`scripts/lib/storage-move.sh`): `aidc storage setup` and `aidc storage move` (CLI-30). Run
  for real 2026-12-23 in a scratch home, from a plain disk to a LUKS one, a Docker volume included;
  the owner's own folders were not moved. `check` and `require_encryption` count Docker's storage as
  encrypted when every volume that holds a repo's content is in the folder.
- Found by that run: squid's PID file, left when it is killed, stopped it from ever starting again.

## Consumer note

Nothing changes unless you set `storage.encrypted_dir`.
