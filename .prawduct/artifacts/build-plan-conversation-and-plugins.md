---
artifact: build-plan
version: 1
scope: conversation-and-plugins
branch: feat/session-conversation-and-plugins
base: develop
lifecycle: active
depends_on: [docs/design-12-kubernetes.md]
governed_by: [.prawduct/artifacts/project-preferences.md, .claude/rules/learnings/core.md, .claude/rules/learnings/shell-libraries.md]
partition: serial, not delegated — two small chunks that both edit the aidc-claude wrapper
---

# Build Plan — moving a conversation into a session, and a repo's plugins

**Critic mode:** cumulative-final (one boundary review covers both chunks)

## Goals

- **Response taken:** proceed, citing it: owner ruling 2026-12-22 (both fixes).
- **Product:** a project worked on from a machine moves to a session with one command and carries
  on in the same conversation; a repo's plugins (its governance among them) run in its sessions.
- **Architecture:** a new cluster session still never takes up another session's conversation on
  its own (design-12): it takes one only when named. Both backends behave the same.
- **Constraints:** a conversation open elsewhere (its lease) is never taken. A copy that has not
  finished syncing is never resumed. A headless run resumes nothing. A repo's settings gain no
  authority they lacked: its hooks already run in the session, whose lockdown is outside the pod.
- **Tradeoffs accepted:** the install's network time (measured 2026-12-22: 6 s for one plugin) is
  spent before the first Claude start; later starts only read two JSON files.
- **Inferred:** listed as the builder's choices in the ruling.
- **Level:** High.

## Chunk 01 — `aidc create --conversation <id|latest>`

Type: feature. `latest` is this machine's newest conversation of the repo. Create resolves it to
an id and its size here, refuses one open anywhere (lease), one not here for `latest`, and
`--no-resume` beside it. The dev container gets `AIDC_CLAUDE_CONVERSATION=<id>:<bytes>`; the
aidc-claude wrapper waits until its copy holds that many bytes, then `--resume <id>`; a marker in
the session's Claude dir (gone with `aidc kill`) makes it once. Not synced in time, or open
elsewhere: said, with the `/resume` to type, and a new conversation starts.

Acceptance: unit tests on both creates and the wrapper; live: a conversation moved into a cluster
session by the flag alone, and resumed again by `aidc restart`.

## Chunk 02 — enabled plugins are installed

Type: feature. `.devcontainer/claude-plugins.sh`, run by the wrapper before an interactive Claude:
every plugin the session's or the repo's settings enable and that is not installed is installed,
its marketplace added first from those settings' `extraKnownMarketplaces`. On Docker with this
machine's plugins shared read-only, it says to install it on the machine.

Acceptance: unit tests with a stub claude; live: a cluster session on a repo enabling a plugin
starts with the plugin loaded.
