---
artifact: build-plan
version: 1
scope: sync-pairing
branch: feature/sync-machine-pairing
base: develop
lifecycle: active
last_validated: 2026-12-13
depends_on:
  - artifact: docs/requirements.md
  - artifact: docs/design-12-kubernetes.md
governed_by:
  - artifact: project-preferences
    dispositions:
      - "bash CLI, shellcheck, shell tests stub what reaches the host on PATH → conforms"
      - "no private names in the repo → conforms"
partition: serial — one small chunk in three files that all read lib/claude-sync.sh; a delegate's brief would cost more than the work
---

# Build Plan — a machine pairs itself, and the machines share with each other

**Work:** `sync-pairing` · **Branch:** `feature/sync-machine-pairing` (off `develop`) ·
**Started:** 2026-12-13 · **Critic mode:** one `cumulative` at the end (a single chunk)

## Goals

**Response taken:** proceed, citing it. K8S-18 and the owner rulings of 2026-12-13 ("Output
styles are synced", "The owner's machines sync with each other, and the shared folder goes both
ways between them", "A machine pairs itself") say what this is for: the owner is moving several
machines from a file-sync service to aidc sync and wants it scripted end to end, with nothing
lost where two machines hold history for the same repo.

**Product:**
- `aidc sync pair`: this machine's own Syncthing is configured by aidc: LAN/VPN only (no global
  or local discovery, no relays, no NAT traversal, no usage or crash reports), the two folders,
  the cluster's pod and every other machine under `sync.peers` as devices. Run again, it applies
  what changed.
- The shared folder (`aidc-claude-shared`) is two-way between machines and still Receive Only in
  the cluster, and carries `output-styles/` too.
- `aidc sync reconcile` on a Mac merges a history folder that exists under both names into the
  Linux-named one, losing nothing, instead of leaving both.
- `aidc sync prune --older-than <age>` removes old conversations with their subagent logs and
  saved tool output (owner ruling 2026-12-13, "aidc removes old conversations on request").

**Decisions** (inferred while building; the owner kept the four the first boundary review
listed, owner-rulings 2026-12-13 "Four choices of the sync-pairing build, kept"):
- `sync.peers` is one list, the same on every machine and for the pod: a machine skips the entry
  whose device ID is its own. Machines dial each other at the listed address; the pod has no way
  in, so a machine lists it with no address and the pod dials out, as now.
- The pod's device ID comes from the cluster when it answers; when it does not (or the pod is
  not running), `pair` pairs the machines only and says so. Running it again adds the pod.
- `pair` talks to Syncthing's REST API on its own GUI address with the API key from its config
  file (the same way `aidc sync status` asks the pod's), found in Syncthing's usual places or
  `AIDC_SYNCTHING_CONFIG`. It needs a running Syncthing and says so when there is none; aidc
  does not install or start it.
- The global options are set because the folders hold conversations: a Syncthing that also
  serves other folders through discovery or relays would lose those. `--keep-options` leaves
  them alone, and says the folders may then be offered through relays.
- Devices and folders aidc did not add are never touched; a peer removed from `sync.peers` is
  removed from the two folders, not deleted as a device.
- Merge rule, per file in the `/Users`-named folder: absent from the Linux-named one, moved;
  identical, dropped; one a prefix of the other (an append-only transcript seen at two times),
  the longer kept; `MEMORY.md`, the lines of both, each once, the Linux one's order first;
  anything else that differs, kept beside the other as `<name>.sync-conflict-<date>-<time>-aidc<.ext>`
  (Syncthing's own naming, so one sweep finds both kinds). The emptied folder becomes the alias.

- Prune: a conversation's age is its transcript's last write, and it is left when anything in
  its folder was written since or a machine holds its lease. `--project <text>` and `--logs-only`
  exist because the first use is one project's subagent logs, most of a history's size. The least
  age is one hour. It works on this machine's folder; Syncthing carries the removals, so there
  is no cluster-side verb. Memory is never listed.

**Late requirements:** LR-1 (reconcile merges), LR-2 (prune) and LR-3 (a cluster address), below
under `## Late requirements`.

## Chunk 01 — pairing, two-way shared folder, output styles, merging reconcile

**Delivers:** the product points above.
**Files:** `scripts/lib/claude-sync.sh`, `scripts/cmd-sync.sh`, `scripts/k8s/sync.sh`,
`scripts/k8s/manifests.sh` (the session's links to the shared folder, the folder's label),
`scripts/lib/syncthing-local.sh` (new: the machine's Syncthing over REST),
`tests/unit/test-claude-sync.sh`, `tests/unit/test-k8s-sync.sh`, `tests/unit/test-k8s-session.sh`,
`tests/unit/test-sync-pair.sh` (new), `README.md`, `docs/design-12-kubernetes.md`,
`docs/requirements.md`, `docs/security-model.md`, a change record.
**Acceptance:**
- `pair` against a stub Syncthing sends the options, both folders (Send & Receive, the right
  paths), the pod and each peer but itself; a second run with one peer removed drops it from the
  folders; no Syncthing answering is an error that names what to start.
- The test refuses to run unless `curl` and `syncthing` resolve to its stubs (learnings core:
  "put stubs first on PATH"), so a real Syncthing on the host is never reconfigured.
- Reconcile, both names present: every file of both is in the Linux-named folder afterwards
  under the merge rule, the `/Users` name is an alias, and a second run changes nothing.
- A cluster session links `output-styles` from the shared folder like the other shared names.
- Prune lists an old conversation whole and leaves a recent one, a leased one, one whose folder
  is still written to, and memory; `--dry-run` and any answer but yes remove nothing.
- Real path once (learnings core: "run the real path once"): `aidc sync pair` against a real
  Syncthing on a machine, then `aidc sync status` shows the peer connected.
**Done when:** unit suites green, shellcheck clean, cumulative Critic with no blocking finding.

## Chunk 02 — a peer's cluster address, and the review's fixes

**Delivers:** LR-3: `sync.peers[].cluster_address`, what the pod dials, beside `address`, what
the other machines dial. With it ride the fixes to chunk 01's cumulative review: tests for the
lease kept at its newer, for a merge that cannot finish, and for `pair` on a machine not under
`sync.peers`; blank lines kept in a merged `MEMORY.md`; a lease that cannot be read taken as held.
**Files:** `scripts/k8s/sync.sh`, `scripts/lib/claude-sync.sh`, `scripts/cmd-sync.sh`,
`tests/unit/test-k8s-sync.sh`, `tests/unit/test-claude-sync.sh`, `tests/unit/test-sync-pair.sh`,
`README.md`, `docs/design-12-kubernetes.md`, the change record.
**Acceptance:** the pod's config and NetworkPolicy name a peer's `cluster_address` when it has
one and its `address` when not; `aidc sync pair` dials the `address` either way; the three
branches the review named are each reached by a test.
**Done when:** the suites green on a Linux host, a cumulative Critic with no blocking finding.

## Late requirements

- **LR-1** (2026-12-13 · why: owner-change · surfaced: 01) — On a machine whose home is not the
  cluster's, a history folder present under both this home's name and the Linux name is merged
  into the Linux-named one with no file of either lost, and the other name becomes its alias.
  - `scripts/lib/claude-sync.sh` `aidc_sync_reconcile`: change.
  - `tests/unit/test-claude-sync.sh` (the "left as it is" case): change, to the merge.
  - `scripts/cmd-sync.sh` usage text, `README.md`, `docs/design-12-kubernetes.md` "One history
    per repo": change (they say a folder both names have is left alone, or say nothing).
  - `.devcontainer/claude-lease.sh`: checked, unaffected (it reads leases, never folder names).
  - `scripts/k8s/*`: checked, unaffected (the cluster's home is the Linux one; reconcile is a
    no-op there).
  - The walk greps for `reconcile`, `alias` and `-Users-`; a paraphrase elsewhere would be missed.
- **LR-2** (2026-12-13 · why: owner-change · surfaced: 01) — aidc removes, on request, a
  machine's conversations not written to for a given time, with their subagent logs and saved
  tool output, never memory and never a conversation open on some machine, listing them and
  asking first.
  - `scripts/lib/claude-sync.sh` (`aidc_sync_prune_list`), `scripts/cmd-sync.sh` (`prune`): change.
  - `tests/unit/test-claude-sync.sh`, `README.md`, `docs/design-12-kubernetes.md`: change.
  - `scripts/cmd-audit.sh`, `scripts/lib/audit.sh`: checked, unaffected (prune reads the age
    parser and the size formatter there, and changes neither).
  - `.devcontainer/claude-lease.sh`: checked, unaffected (prune reads a lease's `until_s`, the
    field that script writes; it writes none).
  - The walk greps for `cleanupPeriodDays`, `trim` and `older-than`; a paraphrase would be missed.
- **LR-3** (2026-12-13 · why: owner-change · surfaced: 02) — A peer under `sync.peers` may give
  the address the cluster's pod dials separately from the one the user's other machines dial.
  - `scripts/k8s/sync.sh` (`sync_peers`, `sync_live`, the `peers` verb): change.
  - `scripts/k8s/manifests.sh` (`k8s_sync_config_xml`, `k8s_render_sync`): checked, unaffected
    (they take the peer lines `sync_peers` gives, already the pod's).
  - `scripts/cmd-sync.sh` (`do_pair`, usage), `README.md`, `docs/design-12-kubernetes.md`: change.
  - The walk greps for `sync.peers`, `.address` and `sync_peers`; a paraphrase would be missed.
