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

## Consumer note

Nothing changes unless you set `storage.encrypted_dir`.
