---
schema: 1
type: chore
scope: ci-skip-docs
date: 2026-12-11
title: CI skips a change to docs alone
---
`.github/workflows/ci.yml` ran lint, the shell unit tests and the MCP tests on every push and PR
to develop or main, so a PR that only fixed a line of CONTRIBUTING spent a full CI run. Both
triggers now carry the same `paths:` filter: every file, less `docs/**`, every `README.md`,
`CONTRIBUTING.md`, `CHANGELOG.md`, `SECURITY.md`, `.prawduct/**` and `.claude/rules/**`, with
`docs/design-10-turn-state-and-sending.md` taken back, because two tests in
`mcp/tests/test_tools.py` parse its D6 error-code table. GitHub reads the list in order: the last
pattern that matches a file decides. A change touching any file the filter keeps runs everything.
The root `CLAUDE.md` and `gitctl/CLAUDE.md` are not excluded (a test reads the first; the second is
built into an image).

The first version used `paths-ignore` with all of `docs/**`, checked by grepping for `docs/`. The
cumulative review found the design-10 read, which builds its path in pieces
(`parents[2] / "docs" / ...`), so the grep never saw it. `tests/unit/test-ci-paths.sh` now holds
the filter: it reads both lists from ci.yml, holds them equal, checks what a few files do, and fails
when a file the filter skips is named, in code rather than a comment, docstring or printed message,
by a shell unit test, an MCP test, a release script or the Makefile. Shown failing with the
design-10 line removed from either list. Its limit: a script a test runs that opened a doc is not
seen. develop and main have no required status checks, so a PR whose run is skipped is not left
waiting on one.

## Consumer note
None: nothing in aidc changes for its users.
