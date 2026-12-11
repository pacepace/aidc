---
schema: 1
type: chore
scope: ci-skip-docs
date: 2026-12-11
title: CI skips a change to docs alone
---
`.github/workflows/ci.yml` ran lint, the shell unit tests and the MCP tests on every push and PR
to develop or main, so a PR that only fixed a line of CONTRIBUTING spent a full CI run. Both
triggers now carry the same `paths-ignore`: `docs/**`, every `README.md`, `CONTRIBUTING.md`,
`CHANGELOG.md`, `SECURITY.md`, `.prawduct/**` and `.claude/rules/**`. A change touching any other
file still runs everything. Checked by grepping the tests, lint and release scripts: none reads
those files (the README hits are fixtures of that name, and the docs/ hits are comments). The
root `CLAUDE.md` stays in, because `tests/unit/test-gitctl-rules.sh` reads it, and so does
`gitctl/CLAUDE.md`, which is built into an image. develop has no required status checks, so a
PR whose run is skipped is not left waiting on one.

## Consumer note
None: nothing in aidc changes for its users.
