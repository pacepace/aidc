# Work on aidc itself

```bash
git clone https://github.com/pacepace/aidc.git
cd aidc
make install      # links scripts/aidc into ~/.local/bin; there is nothing to compile
```

Changes to the commands take effect at once. Changes to an image need `aidc rebuild`, then `aidc upgrade <session>`.

Before you open a pull request, read [CONTRIBUTING.md](../../CONTRIBUTING.md): the branches, the commit messages and the checks.

## Test

```bash
make lint                     # shellcheck
tests/run-unit.sh             # the command line; no Docker needed. Name a test to run only that one
cd mcp && uv run pytest       # the MCP server
make smoke                    # a real session on Docker; a few minutes
make smoke-k8s                # the same on the cluster in your settings
```

CI runs all but the two smoke tests. Run `make smoke` yourself for any change to the commands, the proxy or the containers.

`make smoke` makes a session and checks that:

- it cannot reach your Docker, and has no ssh key and no GitHub login
- it can commit and cannot push
- its own Docker works
- the proxy lets through and blocks what it should, and a malware site taints the session
- the MCP server works, and the record is still there after `aidc kill`
- the git container takes a session's requests, denies and approves them, and tidies up

To test real pushes, pull requests and merges too, log the git container in and name a repo you can spare:

```bash
AIDC_SMOKE_GIT_REPO=<owner/name> make smoke
```

Its own files go in `tests/scratch/`, which git ignores, and it removes what it made. What each part needs is in
[tests/smoke/README.md](../../tests/smoke/README.md).

## How it fits together

On Docker:

```
your machine
├── aidc-mcp                    the server for orchestrators       (optional)
├── aidc-git-dev, -squid        the git container and its proxy    (optional)
├── aidc-claude-broker          holds your Claude logins           (optional)
└── for each session:
    ├── aidc-<name>-dev         Claude and your repo
    ├── aidc-<name>-squid       the proxy, its way out
    ├── aidc-<name>-refresher   keeps the malware lists current
    ├── aidc-<name>-policy      marks it tainted
    └── aidc-<name>-audit       keeps the record
```

Sessions are independent of each other. On a cluster the same parts are pods: see [design 12](../design-12-kubernetes.md).

## Where things are

| Folder | |
|---|---|
| `scripts/` | the `aidc` command. Each `cmd-<name>.sh` is a command; `lib/` is shared, `docker/`, `k8s/` and `git/` are the backends and git |
| `.devcontainer/` | the session's image |
| `proxy/` | the images around it: `squid`, `refresher`, `policy`, `audit` and `forwarder` (ports) |
| `gitctl/` | the git container |
| `broker/` | the Claude account broker |
| `storage/` | encrypted storage on a cluster |
| `mcp/` | the MCP server, in Python |
| `tests/` | `unit/` and `smoke/`; `scratch/` is for what tests write |
| `release/`, `Formula/` | releases and Homebrew |
| `docs/` | `guide/` is for users, the rest for developers |

## Docs

| | |
|---|---|
| [Requirements](../requirements.md) | everything aidc must do, each with an ID that stays the same |
| [Security model](../security-model.md) | what it protects against, and how |
| [Design 10](../design-10-turn-state-and-sending.md) | sending prompts and delivering replies |
| [Design 11](../design-11-sandboxed-orchestrator-testing.md) | testing with an orchestrator, safely |
| [Design 12](../design-12-kubernetes.md) | clusters, git and sync |
| [Design 13](../design-13-3tears-tools.md) | the MCP server's tools, and the 3tears mesh |
| [Design 14](../design-14-encrypted-storage.md) | encrypted storage |
| [`docs/done/`](../done/) | earlier designs and finished tasks, such as [the MCP server](../done/design-08-mcp-control.md) and [callbacks](../done/design-09-callback-delivery.md) |
| [`docs/tasks/`](../tasks/) | tasks still to do; empty when there are none. Start one from the [template](../TASK_TEMPLATE.md) |
| [Release process](../release-process.md) | how to make a release |

## Developed with EAD

AI generates code faster than humans can review it. Architectural drift compounds. Verification is the bottleneck.

aidc was built with [Enforcement-Accelerated Development](https://doi.org/10.5281/zenodo.17968797), a methodology that makes AI-assisted
development tractable.

**Three pillars:**

| Pillar | In aidc |
|---|---|
| Context Sharding | Task docs in [`docs/done/`](../done/), one for each unit of work |
| Enforcement Tests | The smoke test at [`tests/smoke/run.sh`](../../tests/smoke/run.sh): more than 130 checks, and the git container's on top |
| Evidence-Based Debugging | A record of every session in `~/aidc-audit/<session>-<time>/` |

Violations are caught before a release. Not in production.

- [EAD Whitepaper](https://doi.org/10.5281/zenodo.17968797) — Full methodology
- [aidc on pace.org](https://pace.org/projects/aidc/) — Project page
- [Mark Pace](https://pace.org) — Author
