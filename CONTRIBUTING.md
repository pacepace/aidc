# Contributing to aidc

Thanks for helping improve aidc. This is a small, security-sensitive project — a sandbox for
running an autonomous coding agent — so changes are reviewed with the isolation guarantees in
mind. Keep contributions focused and verifiable.

## Development setup

You need the same runtime prerequisites as a user (see [What you need](docs/guide/install.md#what-you-need)): Docker,
`bash`, `jq`, `docker compose`, and `yq`. For the MCP control plane and its tests you also
need [`uv`](https://docs.astral.sh/uv/).

```bash
git clone git@github.com:pacepace/aidc.git
cd aidc
make install        # symlink scripts/aidc into ~/.local/bin
```

## Branching workflow (gitflow)

The repo follows gitflow:

- **`main`** — released, tagged code only. Protected; merges require admin.
- **`develop`** — integration branch; everything lands here first.
- **`feature/<name>`** (or `fix/<name>`) — branch off `develop`, do the work, open a PR back
  into `develop`.

Releases flow `feature/* → develop → main`. Never commit directly to `main` or `develop`;
open a pull request. Every PR gets an independent review before merge.

## Build, lint, and test

Run these before opening a PR — they are the project's enforcement gates:

```bash
# Shell scripts (the aidc CLI + proxy sidecars)
make lint            # shellcheck over scripts/ and proxy/

# Shell unit tests (no Docker): every suite, or the ones named. On macOS this puts Homebrew's
# GNU tools and bash first on PATH and names any that are missing.
tests/run-unit.sh    # tests/run-unit.sh test-k8s-sync.sh

# MCP control-plane unit tests (Python)
cd mcp && uv run pytest      # pytest + pytest-asyncio; add --extra dev if pytest is missing

# End-to-end isolation smoke test (spins a real multi-container session)
make smoke           # bash tests/smoke/run.sh — about 165 assertions, ~5 minutes
```

`make smoke` is the primary enforcement harness: it brings up a real session and asserts the
isolation, git-asymmetry, DinD, proxy allow/deny, taint, and audit guarantees end-to-end. It runs
on the Docker backend whatever your config says, and needs Docker and the internet. Its own files
go under `tests/scratch/` (gitignored), but like any aidc command it also uses your real aidc
state: the session's compose file under `~/.local/state/aidc/sessions/`, aidc-mcp's transcripts
and move marks under `~/.local/state/aidc-mcp/`, and the git container's lists under
`~/.config/aidc/`. On every exit path it tears the session down and removes what it made, and
keeps what was there before. One thing it leaves changed: a git container already running is
made again on this tree's images (its volumes, with the GitHub login, are kept), so run
`aidc upgrade git` from your installed aidc afterwards. CI does not run it (see *Releases* below),
so run it locally for any change that touches the CLI, proxy, or container wiring.

If you change behavior, add or update a test (a shell assertion in `tests/smoke/run.sh` or a
unit test under `mcp/tests/`) that pins it. Design docs and finished task shards live under
`docs/`; move a design doc into `docs/done/` once it ships.

## Commit conventions

Use [Conventional Commits](https://www.conventionalcommits.org/):

```
type(scope): imperative summary
```

- **types** seen in history: `feat`, `fix`, `chore`, `docs`.
- **scope** is the area touched, e.g. `mcp`, `dev`, `proxy`, `release`.
- append `!` for a breaking change: `feat(mcp)!: make session_send non-blocking`.

Keep the summary short and imperative. Explain the *why* in the body when it isn't obvious.

### No private names

aidc is public: code, docs, tests and records name none of a maintainer's own infrastructure,
projects or people. `scripts/hooks/pre-commit` refuses a commit whose added lines (or file names)
match a pattern in your own list, kept outside the repo and never committed:

```bash
git config core.hooksPath scripts/hooks      # once per clone
$EDITOR ~/.config/aidc/private-names         # one extended regex a line; # comments
```

Without the list the hook says names were not checked and lets the commit through.

### Releases

A release is a `chore(release):` commit that bumps every version reference together (the
`VERSION` file, `mcp/pyproject.toml`, and the image tags) so no built image is left at an
uncommitted version, followed by a tag on `main` and a GitHub release. Pushing the tag
triggers nothing on its own; **publishing the GitHub Release** (with hand-written notes) is
what fires the release workflow, which validates the tag — including that its commit is on
`main` — and updates the Homebrew tap. Update `CHANGELOG.md` in the same change. Full
operator checklist: `docs/release-process.md`.

**Run `make smoke` locally before tagging.** CI does not run it. The smoke harness builds
the full dev-base image and stands up a real session, which on a 2-core GitHub-hosted runner
meant ~15 minutes of image build to execute ~53 seconds of assertions — and failed twice on
runner disk limits rather than on real defects. The same run takes a couple of minutes on a
developer machine where the image is already cached, so it belongs there. `.github/workflows/
smoke.yml` is retained for `workflow_call` only, in case a self-hosted runner is ever added.

CI still gates every push and PR that changes more than docs (the `paths:` filter in
`.github/workflows/ci.yml`; `tests/unit/test-ci-paths.sh` keeps it off any file a test reads) on the cheap checks: shellcheck, the Homebrew formula-template
lint, the shell unit tests, and the MCP suite (pytest + ruff + mypy on Python 3.14, the version the server ships on).

## Governance

This repository is governed by **[Prawduct](https://github.com/brookstalley/prawduct)** — its
build cycle, planning method, and independent Critic/PR review shape how work is scoped and
merged.

**The plugin, and what the repo commits about it.** `.claude/settings.json` is committed and
names the marketplace the plugin is installed from:
`github:brookstalley/prawduct` (`autoUpdate: true`), with `prawduct@prawduct` enabled. Your
client adds that marketplace on first trusted open; it installs nothing until you run
`claude plugin install prawduct@prawduct` yourself, and until you do, this checkout runs with no
hooks and no gates. It is a dev-time dependency that runs hooks in your checkout, so check that
source before you install it. Without the plugin the practical rules above are what matter:
branch off `develop`, keep changes verifiable, run the gates, and open a PR.

Governance state lives under `.prawduct/`: the product-owned files (project state, backlog,
change log, learnings, and the artifacts) are committed; per-session scratch is gitignored.
