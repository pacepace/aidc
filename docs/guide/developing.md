# Work on aidc itself

## Architecture

```
host
├── docker daemon
├── aidc-mcp                  (control plane, optional, one per host)
└── per-session stacks
    └── aidc-<name>
        ├── -squid            (forward proxy)
        ├── -refresher        (blocklist updater)
        ├── -policy           (taint detector)
        ├── -audit            (forensics collector)
        └── -dev              (your dev container; claude lives here)
```

Each session is independent. Multiple sessions run side by side.

## Smoke tests

```bash
make smoke        # Docker
make smoke-k8s    # the cluster of your kubernetes: config
```

A few minutes each: a real session (dev + squid + refresher + policy + audit), checked for
isolation (no host docker.sock, no GitHub CLI, no SSH), git asymmetry (push fails, commit
works), DinD, proxy allow/deny, taint detection, the MCP server, and audit survival after kill;
then the git container (setup, a public repo added, a session's requests denied, approved and
run in rules mode, tidy, the git agent as a session). With the git container logged in and
`AIDC_SMOKE_GIT_REPO=<owner/name>` naming a scratch repo you own, also a real push, PR, merge
and tidy there. [tests/smoke/README.md](../../tests/smoke/README.md) says what each part needs. The
Docker harness writes to `tests/scratch/` (gitignored) and removes what it made.

## Docs

- [`docs/requirements.md`](../requirements.md) — authoritative requirement list with stable IDs
- [`docs/done/design-08-mcp-control.md`](../done/design-08-mcp-control.md) — MCP control plane spec
- [`docs/done/design-09-callback-delivery.md`](../done/design-09-callback-delivery.md) — reliable JSONL-sourced callback delivery (MCP-15..19)
- [`docs/done/`](../done/) — implemented design docs + completed task shards (kept for history)
- [`docs/tasks/`](../tasks/) — pending task shards (empty when no work queued)
- [`docs/TASK_TEMPLATE.md`](../TASK_TEMPLATE.md) — shard template

## Layout

```
.devcontainer/    dev container image (Dockerfile, entrypoint, tmux + claude wiring)
proxy/            proxy stack: squid + refresher + policy + audit (each in its own subdir)
mcp/              aidc-mcp source (Python, MCP SDK)
scripts/          aidc CLI + subcommands + lib
tests/smoke/      isolation test harness
tests/scratch/    gitignored; smoke + manual probes write here
docs/             active specs
docs/done/        implemented designs + finished task shards
```

## Developed with EAD

AI generates code faster than humans can review it. Architectural drift compounds. Verification is the bottleneck.

aidc was built with [Enforcement-Accelerated Development](https://doi.org/10.5281/zenodo.17968797), a methodology that makes AI-assisted development tractable.

**Three pillars:**

| Pillar | Implementation |
|---|---|
| Context Sharding | Task docs in [`docs/done/`](../done/) — one shard per work unit |
| Enforcement Tests | The smoke harness at [`tests/smoke/run.sh`](../../tests/smoke/run.sh) — 36 assertions per run |
| Evidence-Based Debugging | Structured audit log at `~/aidc-audit/<session>-<ts>/` for every session |

Violations caught at commit time. Not production.

- [EAD Whitepaper](https://doi.org/10.5281/zenodo.17968797) — Full methodology
- [aidc on pace.org](https://pace.org/projects/aidc/) — Project page
- [Mark Pace](https://pace.org) — Author
