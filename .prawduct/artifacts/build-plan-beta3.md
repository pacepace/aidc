---
artifact: build-plan
version: 2
scope: beta3-parity
branch: feature/beta3
base: develop
working-branches: []
last_validated: 2026-12-01
depends_on:
  - artifact: docs/design-12-kubernetes.md
---

# Build plan: v2.0.0-beta.3, Docker and Kubernetes at parity

## Goals

Docker and Kubernetes features are at parity wherever possible (owner, 2026-12-01: "docker and
k8s features are supposed to be in parity whenever possible, what else got missed?"). A read-only
audit of develop at b119e72 listed fifteen gaps; using beta 2 found three more defects. All of
them ship in v2.0.0-beta.3 (owner: "get beta.3 done please"; rulings: finish, never file; fix
forward). Each difference that stays has a stated reason in the docs. Gap 12 of the audit, no
image cleanup on either backend, shipped in v2.0.0-beta.2 (`aidc images prune`); chunk 03
extends it to aidc's untagged Docker images.

Intentional differences that stay (each with its reason already in the docs): `--repo` and
`--workspace` (a cluster session sees the user's disk; repos come from `aidc repo add`),
`--egress direct` and `egress:` (NetworkPolicy lockdown is always on in a cluster),
`container_only_paths` and `clean-env --project`, `--expose`, `--login`, `proxy up`,
`network sync`, the `--network` and `--dns` semantics, the cluster's stricter session names,
the persistence differences, the cluster-only `user` and `k8s` commands, `mcp.bind_address` and
`mcp.port`, `audit_dir`, and where the git agent keeps repos.

## Build Chunks

### Chunk 01: Session creation at parity

- **Description:** The cluster create learns `--trust-repo-config`, `--resume` and
  `--no-resume`; it checks the images for this version are in the registry before it applies
  anything, and says to run `aidc k8s build` when they are not; it warns at create when
  `taint_response: freeze` is set and the user's MCP server is not running (the freeze needs it);
  it says when `share_plugins` or `share_scratchpad` is set and the cluster does not honour it.
  The Docker create learns `--cpu`, `--memory`, `--cpu-limit`, `--memory-limit` and `--gpu`, with
  the cluster's meaning, on the compose template.
- **Requirements:** parity gaps 1, 2, 3, 8, 9, 10 of the 2026-12-01 audit.
- **Deliverables:** `scripts/k8s/session-create.sh`, `scripts/cmd-create.sh`, the compose
  template and renderer, their unit tests.
- **Done when:** 1. each behaviour has a unit test through the CLI with docker and kubectl
  stubbed; 2. `/prawduct:critic` run and blocking findings resolved; committed.
- **Owner's hands:** none.

### Chunk 02: Commands and dispatch at parity

- **Description:** `aidc status` with no name lists both backends like `aidc list`; the
  dispatcher passes `--backend` through to `user`, `k8s`, `claude-token`, `config`, `update`,
  `images` and `help` instead of refusing it; `aidc rebuild --backend kubernetes` runs
  `aidc k8s build --force`, and `aidc update` and `aidc rebuild` advise the right builder for
  the backend; `aidc config <session>` reads a cluster session's snapshot; `aidc sync` refuses
  `--backend docker` with the reason; the git settings are read from `git.mode` and
  `git.storage_warn` on both backends, with `kubernetes.git_mode` and
  `kubernetes.git_storage_warn` kept as fallbacks; `aidc k8s teardown --yes` undoes
  `aidc k8s setup` and refuses while any user namespace exists.
- **Requirements:** parity gaps 4, 5, 6, 7, 13, 14, 15.
- **Deliverables:** `scripts/aidc`, `scripts/cmd-status.sh`, `scripts/cmd-rebuild.sh`,
  `scripts/cmd-update.sh` (advice only), `scripts/cmd-config.sh`, `scripts/cmd-sync.sh`,
  `scripts/k8s/lib.sh` (Docker already read `git.*`), new `scripts/k8s/k8s-teardown.sh` and
  `scripts/k8s/config-snapshot.sh`, tests.
- **Done when:** as chunk 01.
- **Owner's hands:** none.

### Chunk 03: One MCP token, aidc's own untagged images, the tap's older lines

- **Description:** The Docker and cluster MCP servers share one token: the token file is the
  source, and `aidc mcp start --backend kubernetes` writes it into the Secret (and restarts the
  server when the Secret differed), never the other way round, so starting one server never
  locks a caller out of the other. Every aidc image build carries an aidc label, and
  `aidc images prune` on Docker also removes aidc's own untagged images that no container uses.
  The release workflow re-renders every versioned formula already in the tap from the current
  template, each with its own tag and checksum, so an older line's `aidc@X.Y` also provides the
  `aidc` command. Also: the unused `PRERELEASE` env and output in release.yml go, and the
  cmd-update comment says the bin/aidc check is what protects the user.
- **Requirements:** beta 2 defects (token file shared by both servers; untagged Docker builds
  invisible to prune; old keg-only `aidc@1.9`).
- **Deliverables:** `scripts/cmd-mcp.sh` and `scripts/k8s/mcp.sh` (token), `scripts/lib/common.sh`
  (build label), `scripts/k8s/k8s-build.sh` (same label), `scripts/cmd-images.sh`,
  `.github/workflows/release.yml`, `release/release-lib.sh`, tests.
- **Done when:** as chunk 01.
- **Owner's hands:** none.

### Chunk 04: Docs, records and the beta

- **Description:** The README and design-12 say what is at parity and give the reason for each
  difference that stays (the README's commands table today lists Docker's create flags only and
  calls attach `docker exec`; design-12 says account switching and Syncthing are not built).
  The MCP server's `session_create` on a cluster gets no long-lived token and no git identity:
  documented with its reason. CHANGELOG, the change fragment, then v2.0.0-beta.3.
- **Requirements:** parity gap 11 and the audit's doc findings.
- **Done when:** 1. the full shell and Python suites pass; 2. `/prawduct:critic` cumulative
  clean; 3. merged, tagged, published as a prerelease, installed and rolled out here.
- **Owner's hands:** none.
