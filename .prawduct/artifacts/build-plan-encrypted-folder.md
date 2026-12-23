---
scope: encrypted-folder
branch: feat/encrypted-folder
partition: serial, each chunk stands on the one before
---
# Build plan: a machine's encrypted folder

Design: `docs/design-14-encrypted-storage.md`, step 2 of its Order. Owner: "yes" on 2026-12-23 to
starting it, and the ruling of 2026-12-22 (opt-in, the folder is a setting, refuse while locked).

## Goals

- The owner's: work repos can be on aidc without their content reaching an unencrypted disk.
- Success: with `storage.encrypted_dir` set and `aidc storage move` run, `aidc storage check` shows
  every place aidc controls on the machine as encrypted, and nothing is written in the clear while
  the folder is locked, after a restart of the machine included.
- Without the setting nothing changes and nothing is checked.
- Out of scope: ZFS per user and unlocking a cluster (step 3), AWS (step 4), making a LUKS volume.
- Building moves nothing of the owner's. Moving their real folders is asked for separately.

## Measured 2026-12-23, on throwaway folders

- Claude Code 2.1.357 keeps `~/.claude` and `~/.claude.json` as links and writes through them.
- Locked, with the links pointing straight into the mount point, it wrote `claude.json` there in the
  clear. With them one folder further down (`<mount>/aidc/...`) it wrote nothing and its settings
  were whole after the unlock.
- Syncthing 2.0.0 with its folder reached through a link: locked, it stops (`folder path missing`),
  a restart included; with the folder made again empty it stops too (`folder marker missing`). It
  wrote nothing, deleted nothing on the other machine, and caught up after the unlock.
- Docker: a container made with `-v host:inside` (and Compose's short form) that starts while the
  folder is locked has Docker make the folder again, root's and in the clear. With `--mount
  type=bind`, or a volume of the `local` driver bound to the folder, it does not start and nothing
  is made.

## Decisions (the builder's)

- **The folder must be inside the encrypted mount, never the mount point itself** (measured above).
- **A marker file in the folder says it is the real one.** Encryption of the path alone cannot: on an
  M-series Mac the empty mount point is on an encrypted disk too, and would pass while locked.
- **The setting is read from the user's own config only**, never a repo's: it says where aidc writes.
- **Links carry everything; no default path changes.** `move` puts a link where each folder was
  (`~/.claude`, `~/.claude.json`, the audit folder, the MCP server's state, the sync database), so
  records made before it stay where `aidc audit` looks, and there is one mechanism to get right.
  Until `move` has run, `check` shows those places as not encrypted.
- **`move` copies, compares, then swaps in the link**; it removes the original only on a yes, and
  refuses while Claude, Syncthing or an aidc container is using what it moves.

## Chunks

### Chunk 01: the setting and the refusal
`storage.encrypted_dir`; every command that writes on this machine refuses while the folder is
locked; `check` says so.
Done when: tests cover unset, open, locked, the mount point itself, and an unencrypted folder.

### Chunk 02: Docker
New sessions' volumes in the folder; the status-line bridge accepts a linked `~/.claude`; every
folder of the machine is mounted in the form that never makes it, so a container that starts before the unlock does not make the folder in the clear.
Done when: a real session on a throwaway folder shows it, locked and restarted included.

### Chunk 03: `aidc storage setup` and `aidc storage move`
Done when: a move in a scratch home, interrupted at each step, loses nothing; docs.
Critic mode: cumulative
