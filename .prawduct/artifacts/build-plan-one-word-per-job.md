---
scope: one-word-per-job
branch: feat/one-word-per-job
---
# Build plan: one word per job (`update`, `upgrade`, `start`/`stop`, `setup`)

Owner ruling 2026-12-23, "One word per job: update, upgrade, start and stop, setup".

## Goals

- The owner's: the same job has the same name whatever part it is done to, and nothing runs an old
  version unseen.
- Success: after a release a user runs `aidc update`, builds the images, then `aidc upgrade --all`,
  and `aidc status` shows nothing behind. The same on Docker and on a cluster.
- Out of scope: building images from `upgrade`, and updating aidc from it (ruled out by the owner).

## Decisions (the builder's, unless marked)

- **The parts are `git`, `mcp`, `broker` and `sync`** (sync on a cluster only: on a machine Syncthing
  is the user's own program). `aidc upgrade <part>` runs the part's own start code on the default
  backend or the one `--backend` names; no second way to start a part is written.
- **`upgrade` never turns on what is off.** A part that does not run is refused, naming its `start`.
- **A named part is always rolled, even on the same version** (as a session is today: a forced rebuild
  keeps the tag). `--all` takes only what is behind.
- **Behind** means a container's image is not the one this aidc would start: the version tag for
  aidc's images, the pinned Syncthing image for sync. What cannot be read is "unknown", never current.
- **`--all`** covers both backends unless `--backend` names one. It lists each thing, its version and
  what the upgrade interrupts, then asks (`--yes` skips the question). A tainted session is listed
  and left. One failure does not stop the others, and the exit is then not 0. The parts go first,
  the sessions last. Missing images are said before anything is asked.
- **`mcp`, `broker` and `sync` become reserved session names, as `git` is.** A session that already
  has one keeps it, and `aidc upgrade <name>` means that session, saying so.
- **`aidc git start` and `aidc git stop`** join the others. `stop` keeps the login, repos and requests.
- **Old spellings keep working** (owner): `aidc git setup` is `aidc git start`; `start` on a running
  mcp, broker or sync does what it does today.

## Chunks

### Chunk 01: `aidc upgrade <part>`, `aidc git start|stop`
The dispatcher sends a part's name to one new script; Docker's `mcp start` returns early when it is
running, so its upgrade recreates the container. Reserved names in `aidc create` on both backends.
Done when: unit tests on both backends for each part running, not running, and named like a session;
each part upgraded for real on Docker and one on the cluster.

### Chunk 02: what is behind, and `--all`
One list of everything that runs with its version, read by `aidc status` and `aidc upgrade --all`.
Done when: tests for current, behind, unknown, tainted, a failure in the middle, "no" at the question,
and missing images; `aidc status` run for real on both backends.

### Chunk 03: one story in messages and docs
Every message, help text and document that names an old spelling; `aidc update` and `aidc rebuild` end
by naming the next command; requirements, CHANGELOG.
Done when: a test finds no old spelling outside its alias and history.
As built: that test reads what ships and runs (scripts, images, the MCP server); the documents were
searched once by hand, since CI does not run for a change to documents alone. Added, found by the real
upgrade on Docker: `aidc update` keeps a version's folder a container still runs from (CLI-26), and a
test suite that is stopped exits (it ran on without its stubs and remade a real git container).
Critic mode: cumulative
