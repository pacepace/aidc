# Owner rulings

Decisions the owner made in conversation, dated, so later sessions build on them.

## 2026-11-23: Kubernetes support is a second target for the same aidc

aidc gains a Kubernetes backend (first target: the owner's own cluster) as a new place
for sessions to run, not a separate tool. The existing commands, the MCP server and the
orchestrator keep working against it, and the Docker backend stays. Why: aidc's value is the
session workflow, orchestration, egress policy and audit trail, not Docker itself; a second tool
would duplicate all of it.

## 2026-11-23: Code lives on a per-user disk; a trusted git container talks to GitHub

No copying code in and out of sessions. Each user's code (all their repos, since projects need
each other) lives on a persistent volume in the cluster. Sandboxed sessions work on it. A
separate trusted aidc git container holds the SSH key and `gh`, and is the only thing that
pushes, pulls or opens PRs. It carries the git rules: merge commits only, never force-push, no
AI attribution in commits, PRs, code or docs. Several users each get their own setup on the same
cluster.

Who triggers git operations is a mode, ranging from "always ask the human" to "the agent
decides by the rules". Agent's addition (accepted as design direction, not yet ruled): the git
container never runs hooks or repo-level config from the shared disk, and enforces the hard rules
in code, not only in instructions.

## 2026-11-23: Each session gets its own git worktree

Two sessions on the same repo never share a working folder: each session works in its own git
worktree of that repo on the user's disk.

## 2026-11-23: The git container owns cleanup of branches and worktrees

The trusted git container is responsible for keeping branches and worktrees tidy: it actively
cleans up the stale branches and worktrees agents leave behind.
Refined: merged branches and their worktrees are deleted. Anything else left behind (unmerged,
unpushed, orphaned) is flagged for investigation right away, not left to sit, because the
longer it rots the harder it is to sort out.

## 2026-11-23: The user edits through VS Code, attached to a pod

The user views and edits their cluster-side code with VS Code attached to a pod that mounts
their disk, the same way aidc's dev containers are used from VS Code today.

## 2026-11-23: Users are trusted peers

The other users (first: a colleague who also administers the cluster) are trusted. Separation
between users is about not tripping over each other and each acting under their own GitHub
identity, not about walling them off from each other.
Confirmed: each user has their own code volume; users never share one.

## 2026-11-23: One aidc MCP server per user, in the cluster

Each user's aidc MCP server runs in the cluster in that user's area, so sessions keep running
and replies keep arriving while the user's laptop sleeps.

## 2026-11-23: Claude login is set up once per user, not per session (preferred)

Preferred: each user's Claude login is set up once, in their area, and every session they start
uses it. Fallback if that breaks (earlier trouble came from sharing one login inside and outside
aidc at once): each session logs in on its own. Users have several Claude accounts each, so
managing accounts must be easy; look at Jean-Claude (github.com/MikeVeerman/jean-claude, account
profiles) and similar tools before designing this.
Refined: a running session must be able to switch Claude accounts mid-work, because accounts run
out of usage quota during the work.

## 2026-11-23: Conversations and memory survive account switches and sync to other workstations

Switching a session's Claude account must never lose its conversation, memory or other Claude
state. That state also syncs between the cluster and the user's other workstations, the way the
owner syncs it today with iCloud. iCloud is preferred for ease but not required.
Refined: use Syncthing (works on Mac, Linux and Windows; Windows users work inside WSL). Folder
layout below the home directory is the same on every machine; only the home directory itself
differs (`/Users/<name>` on Mac, `/home/<name>` on Linux and WSL).

## 2026-11-23: One conversation history per repo across every machine

A repo's Claude conversations, memory and related state are one shared history across the
cluster, Mac, Linux and WSL; native Windows (no WSL) is a bonus. The differing home directories
must be handled so the same repo maps to the same history everywhere. Using Jean-Claude is not
required: building our own equivalent is acceptable if that is simpler than fitting around it.
A Jean-Claude user confirmed (2026-11-23) that it switches accounts by quitting and relaunching under
another profile, and `--continue` does not follow across profiles.

## 2026-11-23: Account switching is configurable and ordered

Whether a session switches Claude accounts automatically when one runs out, or waits for the
user, is a setting. Each user sets the order their accounts are used in, and that order matters.

## 2026-11-23: GPU only on request

A session gets the shared GPU only when asked for at create (for example `--gpu`); sessions have
no GPU by default.

## 2026-11-23: Cluster sessions are driven from any of the user's machines

A user starts and drives their cluster sessions from any of their machines (Mac, Linux, WSL) with
the same `aidc` commands as today; a session created from one machine can be attached to from
another.

## 2026-11-23: Sessions come back after a node reboot

When the node running sessions reboots, aidc brings each session back on its own, with its files,
branches and conversation intact, and Claude picks up where it left off.

## 2026-11-23: Session ports reach the user by tunnel, and optionally the home network

A session's published port is reached through a tunnel aidc opens to the machine the user is on.
On request it can also be exposed on the home network at a stable address, so it can be tested
from other devices such as a phone.

## 2026-11-23: Expected load is 4-8 sessions per user at once

Each user runs about 4-8 sessions at the same time, so with two users, sizing plans for up to
about 16 concurrent sessions on the session node (64 threads, about 500 GB RAM).

## 2026-11-23: Session size defaults to 2 CPUs and 8 GB, settable per session

Each cluster session is guaranteed 2 CPUs and 8 GB of memory by default and may use more (up to
16 CPUs and 32 GB) when the node has room. Both are settable at create.

## 2026-11-23: New users are added by one admin command, and bring their own secrets

An admin creates a new user's area with one command (for example `aidc user add alice`). The
new user then adds their own SSH key, GitHub login and Claude accounts, so the admin never
handles another user's secrets.

## 2026-11-23: Git mode defaults to "ask", and each user can change their default

New sessions start in the mode where the git container asks the user before each push or PR.
Each user can set a different default for their own sessions, and change it per session.

## 2026-11-23: The git container runs Claude Code, and approvals happen in its terminal

The trusted git container runs Claude Code with the git rules. In "ask" mode it waits in its aidc
terminal for the user to approve, the same way Claude Code asks for permission today. Agent's
design note (direction, not yet ruled): that Claude reads text written by sandboxed sessions
(commit messages, diffs, requests), which could try to talk it into breaking a rule, so the hard
rules (no force-push, merge commits only, no attribution) are also blocked by code it cannot
override, not only by its instructions.
Refined: an orchestrator the user drives can give that approval through the
aidc MCP server, by sending it to the git container's Claude. Sandboxed sessions must never be
able to do this, which rests on them never reaching the MCP server.

## 2026-11-23: One git container (and its Claude) per user

Each user has one trusted git container, whose Claude handles git for all of that user's
sessions and repos: one place to approve, and one view of every branch and worktree to clean up.

## 2026-11-23: The git container checks GitHub repo protections and offers to turn them on

The first time the git container's Claude works with a repo, it checks the GitHub settings (no
force pushes, merge commits only) and offers to turn on any that are missing, applying them only
with the user's OK.

## 2026-11-23: No VMs for sessions; Docker inside sessions stays, without privileged mode if possible

Sessions do not run in VMs (Kata rejected: VMs inside Kubernetes are trouble, slow, and cannot
share the GPU). Docker inside sessions is a core need: bringing up a real program needs
databases, NATS and other services in containers, and testing leans on testcontainers. Explore
Sysbox and rootless Docker/Podman as ways to give sessions Docker without privileged mode.
Also: the owner's phone is on the same VPN as the cluster, so it can reach it for testing.

## 2026-11-23: Sessions run under Sysbox; GPUs reach pods through CDI

Sessions run under Sysbox (0.7.2 on the session node; owner approved the cooldown exception for its
GPU passthrough and security fixes). Measured 2026-11-23 on the session node: in an unprivileged
Sysbox pod (`hostUsers: false`, root mapped to an unprivileged host uid) `docker run`, compose
with postgres and NATS, and a testcontainers test all pass, and the node's GPU is visible
(`nvidia-smi -L`). The node needed an AppArmor local rule letting fusermount3 mount under
/var/lib/sysboxfs. The cluster's NVIDIA device plugin now hands GPUs to pods through CDI
so any runtime gets the GPU. Rootless Docker was tried and dropped: it needed
the AppArmor userns restriction lifted, a smaller ID range and a tun device plugin, and still
did not run.

## 2026-11-24: The git container shares the repo, with its settings and hooks locked

The git container works in the same repo on the user's disk as the sessions, not in a private
copy. The repo's settings file and hooks folder (and the rest of `.git/` except objects, refs and
each session's own worktree folder) belong to the git container and are read-only to sessions;
repos use reftable ref storage; the git container never runs git inside a session's worktree and
always runs with hooks off. Measured 2026-11-24 (design-12). The owner noted that
shared volumes for other pods already use NFS from the session node; that is the expected storage,
pending a test that Sysbox sessions see correct file owners on it.

## 2026-11-24: Each user's code lives on the session node's local ZFS, one dataset per user

Sessions run only on the session node, so each user's code volume is a dataset on that node's local
ZFS, mounted into the git container and the user's sessions as a local volume. Not NFS: measured
2026-11-24, NFS cannot carry the user-ID remapping Sysbox sessions need, so files written by a
session showed as `nobody` in every other pod (design-12, "Storage").

## 2026-11-24: Claude history syncs under the Linux folder names, with Mac aliases

A repo's Claude history folder is synced under its Linux name (`-home-<name>-…`), the name Linux,
WSL and the cluster already use. On each Mac a small script creates an alias (symlink) with the
Mac name (`-Users-<name>-…`) pointing at it inside `~/.claude/projects/`; aliases are not synced.
Measured: Claude follows such an alias, appends to the same conversation and finds its memory.

## 2026-11-24: aidc sessions come with testament installed

aidc installs testament (a distributed test runner the owner's team uses) in its sessions, so work in a session
can run tests through it. How it is installed (release binary, pinned version, cooldown) is a
technical decision for the build.

## 2026-11-24: What Syncthing syncs

Synced: Claude conversations and memory (`projects/`), `CLAUDE.md`, rules, skills, agents,
commands, keybindings, and the status bar (the `statusLine` setting and its script). Settings and
the status bar go laptop to cluster only, because they can run code on the machine that receives
them; on the cluster aidc wraps the status bar script to read usage for account switching, and
fixes its path. Never synced: logins (`.credentials.json`), `.claude.json`, and the files of
running Claude processes. One machine at a time continues a given conversation (aidc holds a
lock). Also: there is no 5-hour usage window any more; only the weekly one counts.

## 2026-11-24: Session ports reach the phone at a stable name under the cluster's domain

On request at create, a session's web port gets a stable name `<session>-<user>.<domain>` through
the cluster's ingress, removed at kill, covered by a wildcard certificate for that domain. The
owner asked that the names be added to the router DNS and the VPN DNS; checked 2026-11-24 on the
owner's cluster, its existing wildcard DNS entry already answers them, so only the certificate
is new there.

## 2026-11-24: A session's test page needs no login by default

Exposing a session port on the home network does not require a login in front of it. The user
adds protection to a page when they need it (an option at create), so a test page can come up
open.

## 2026-11-24: Cluster images are built in the cluster and kept in a private in-cluster registry

aidc builds its images for the Kubernetes backend inside the cluster (a Sysbox pod on
the session node, which runs Docker) and keeps them in a small private registry inside the cluster.
Nothing is pushed to a public registry. REL-08 is amended accordingly: images are built locally
and never pushed to a public registry (the Docker backend still builds on the user's machine).
Rejected: building on the node over SSH and importing into k3s (couples aidc to node logins), and
GitHub's registry (a public registry, against REL-08).

## 2026-11-24: The Kubernetes backend is generic and driven by configuration

aidc is public (MIT), so nothing in the Kubernetes backend is specific to the owner's cluster. Everything
cluster-specific is configuration: the cluster context, the node selector and tolerations, the
Sysbox runtime class, the storage class, the in-cluster registry and the like. Building aidc's
images for a cluster is an aidc command that reads that configuration ("there should be an aidc
command that has config that builds this repo"). The owner's cluster is one configuration, kept
outside aidc's repo, in the owner's own private repos and config.

## 2026-11-24: The in-cluster image builder may run privileged, during builds only

aidc's squid image builds on Canonical's ubuntu/squid Rock, which owns its files as UID 584792;
a builder in a Kubernetes user namespace (Sysbox) has only IDs 0-65535 and cannot build it. The
owner chose a privileged builder pod: it runs only during `aidc k8s build`, only aidc's own
Dockerfiles, in aidc's system namespace, and is deleted when the build ends. Sessions stay
unprivileged. "Remember the rules": it must work on anyone's cluster, so it needs no node changes
and no Sysbox, uses the session nodes' selector and tolerations (same CPU architecture), and the
system namespace carries the Pod Security label that allows privileged pods there only.
Rejected: a node-level change to the per-pod ID range (a burden on every cluster), building on the
user's machine (cross-architecture), and changing the Docker backend's squid base.

## 2026-11-24: No private infrastructure names in aidc's repo

aidc is public. Its code, docs, tests and records name no private infrastructure, project or
person of the owner's: not the owner's cluster or its nodes, addresses, domains, routers or
repos, and not the names of the owner's other projects (for example the orchestrator aidc was
built alongside) or colleagues. Generic terms instead ("the reference cluster", "an
orchestrator", "a second user"); the specifics go in the owner's private repos. "This isn't a
security breach that needs repo rewrite, just something to stop doing": what is already in
history stays, and current files are cleaned with ordinary commits.

## 2026-11-24: The external orchestrator's config section is `orchestrator:`

The config section once named after the owner's private orchestrator project is `orchestrator:`,
and docs call that role "the orchestrator", the name aidc already used for it. Not
"coordinator": Claude Code already uses that word for a message from another Claude session
(transcript SESSION_MESSAGE_KINDS), and one word for two roles would let an orchestrator read
such a message as its own prompt. Owner: "yes" (2026-11-24) to `orchestrator:`.

## 2026-11-24: The account order wraps around, and each account has its own switch threshold

The user's ordered list of Claude accounts is a cycle: after the last account, switching goes
back to the first. Each account has its own setting for the weekly usage at which aidc switches
away from it (for example one account switched at 90 %, another at 70 %).

## 2026-11-24: aidc gets an audit trim command

Kept audit trails accumulate (one per session on both backends: folders under the audit dir on
Docker, kept claims on Kubernetes), so aidc needs a command that lists them and removes old ones
("we need an audit trim command if they grow to GB that rapidly"). Audit is evidence, so trimming
is explicit and never touches a running session's trail.
Refined (2026-11-24): any aidc command warns when the kept audit trails are larger than 100 MB
("something should warn you when you run any aidc command if it is larger than 100MB").
Refined (2026-11-24): on Kubernetes the size check runs only during cluster commands, and its
answer may be cached for about a day ("only during a cluster command, caching the answer is fine
if we make it check once a day or something").

## 2026-11-24: aidc's MCP server becomes a 3tears tools server (after the Kubernetes work)

aidc's control plane is to be rebuilt on 3tears tools ("convert the mcp to being a tears tools
mcp and use all the things that gets used, then we don't need two"): each aidc tool a 3tears
tool, so one implementation is reachable on the 3tears mesh, as MCP and as an HTTP API. Not a
separate bridge. Investigate properly now; build after the Kubernetes backend work is finished.
Python 3.12 is not a constraint (the MCP server already requires 3.14).
Refined (2026-11-24): the converted server runs either way: it serves itself locally the way it
is used now (its own MCP endpoint, no 3tears infrastructure needed), or it joins a 3tears mesh
("then it can serve itself locally the way it is used now or it can join a 3tears mesh").
Refined (2026-11-24): the rebuilt server uses 3tears-observe for its observability ("we should use
3tears observe then while we're at it").

## 2026-11-24: aidc 2.0 is 3tears adoption, improving 3tears where it falls short

aidc 2.0 rebuilds the control plane on 3tears and uses the family properly, not only for tools
("2.0 is 3tears adoption"). Where 3tears lacks what aidc needs, 3tears is enhanced rather than
worked around: `3tears-mcp` gains progress, resources, tools/list_changed, cancellation and a
richer error model ("enhance 3tears mcp to support these things properly and give it more error
codes"), taken as the chance to really improve the MCP server. Plan the adoption across the
other 3tears packages before building. Still after the Kubernetes work.

## 2026-11-24: Finish the Kubernetes work before the 3tears move

The Kubernetes backend work is finished before aidc 2.0 (3tears adoption) starts: "we have to
finish it before 3tears, so do the 3tears plan, but finish the k8s work". The 2.0 plan is written
now; the build waits. Next Kubernetes wave: the git container.

## 2026-11-24: The git container logs in to GitHub once, as the user; the agent cannot reach the token

GitHub access for the git container is one `gh` login (device code approved in the user's
browser), on the condition that the agent cannot get around the hardened commands ("are we
hardening the gh commands so that the agent couldn't circumvent this? If so then I think we do
this"). So the token is readable only by a separate credential user; the real `git`/`gh` run as
that user through one fixed sudo rule that allows only the wrappers; the agent's own user cannot
read the token. Commits, pushes and PRs show as the user ("commits have to show up as me"): the
author name and email come from the user's GitHub account; no signing. Rejected: per-repo
manual tokens or keys (too much ceremony), a GitHub App (acts as a bot), SSH agent forwarding
(only works while connected).

## 2026-11-24: The git container does not do prawduct's work

"I don't want it doing double duty." Sessions run prawduct's whole cycle, `/prawduct:pr`
included (gate, hygiene, template, body); the git container knows nothing of prawduct and runs
no prawduct check. Since sessions cannot reach GitHub, a session's `gh` (PR create, and the push
before it) becomes a request handed to the git container, which applies only its own rules
(gitctl's hard rules; ask or rules mode) and then pushes and opens the PR.

## 2026-11-24: Sessions make their own worktrees on Kubernetes

A session agent that wants to work on a repo makes its own worktree and branch (`git worktree
add`, under a name it chooses) in a repo the git container added to the user's disk; when done
it asks the git container to push and open the PR, and later to merge. aidc does not hand a
session a repo on Kubernetes (no `aidc create --repo` worktree step): "isn't that something the
dev container agents do on their own when they want to work on a repo?" The lock leaves
`.git/worktrees/` writable by sessions (sticky, so one cannot remove another's).

## 2026-11-24: The git agent is an aidc session

"we need to make sure the git agent is just like any other aidc session that we can talk to via
orchestrators and via the aidc attach." The git container's Claude is reachable the way every
session is: listed by `aidc list`/`status` (marked as the user's git session, a reserved name),
`aidc attach`, `aidc logs`, `aidc send`, and an orchestrator's aidc MCP tools (approval in ask
mode per K8S-06). It stays trusted (no proxy sandbox, holds the gitctl route to the login), is
managed by `aidc git setup`, and `aidc kill` refuses it. Sandboxed sessions still reach it only
through request files.

## 2026-11-24: The git container works on Docker too

"this should work on docker as well as on k8s." The git container, gitctl, session requests,
the git agent's instructions and its being an aidc session all apply on the Docker backend as
well. Open design question for that work: on Docker the user also uses the repos directly on
their machine, so a repo lock owned by the gitrun uid would get in their way; settle whose repos
the Docker git container works on before building it.

## 2026-11-24: On Docker the git container works on the user's own working copies

"my own working copies on my laptop." The Docker git container pushes and opens PRs for the
repos the user works in on their machine; it does not keep its own clones, and those repos are
not locked or re-owned. Consequence (proposed for Chunk 07): gitrun never runs git in the user's
repo; the agent (no login) writes the commits to push into a `git bundle`, and gitrun fetches
the bundle into a private bare copy, scans and pushes from there, so no repo config the user or a
session wrote can run as gitrun.

## 2026-11-24: One git design on both backends: bundles, no repo lock

"shouldn't we make them both the same?" Yes: Kubernetes uses the bundle approach too. gitrun
never runs git in a repo anyone else can write: on push the git agent (no login) bundles the
branch from the working copy and gitrun imports the bundle into its private bare copy, scans and
pushes; on fetch/clone gitrun fetches into its private copy and writes a bundle the agent
imports. Repos on the user's Kubernetes disk are ordinary repos owned by the user's sessions, not
locked; this supersedes the repo-lock proposal (design-12) and gitctl's lock checks.

## 2026-11-24: Ask-mode git approvals bubble up through the orchestrator

In ask mode a session's `gh pr create` waits up to about a minute for the answer, then returns
"requested; waiting for approval" (owner agreed). Approvals use the approval path the
orchestrator already has, "so these get bubbled up": the git agent asks with Claude Code's
question tool, which aidc already delivers to the orchestrator as a session's question; the
answer comes back by session_send, or from the user in the git agent's terminal, whichever is
first. No separate approval system.

## 2026-11-24 — One extra review round for the git container wave

The owner approved one cumulative Critic round beyond the branch's review round budget (6/6 used) so Chunk 06 and the whole wave are reviewed before the live GitHub test.

## 2026-11-24 — aidc 2.0 is the Kubernetes work and the 3tears adoption, released together

On Kubernetes the git agent's ask-mode question reaches no orchestrator until the per-user MCP server, which is part of the 3tears adoption. So the owner ruled that the Kubernetes backend and the 3tears adoption ship as one release, 2.0: the Kubernetes work rolls straight into the 3tears work rather than releasing on its own. Until then, Kubernetes approvals are answered with `aidc attach git` or `aidc git approve|deny`; 2.0 must route them through the orchestrator before it ships.

## 2026-11-24 — Everything ships in 2.0; nothing is left behind

Every piece of the Kubernetes program goes into 2.0 with the 3tears adoption: the per-user MCP server, account switching, Syncthing, ports/tunnel/LAN Ingress, GPU, `--egress-tcp`, the taint freeze, restart/upgrade, the audit trim (#77) and the git container's live GitHub test. None of it is deferred to a backlog item or a later release. Work is done all the way, not filed.

## 2026-11-24 — Where the orchestrator reaches the per-user MCP from (Q-M1)

The orchestrator runs somewhere inside the owner's VPN: maybe in the cluster, maybe not. So the per-user MCP server is always reachable in the cluster by its Service name, and can also be exposed to the VPN/LAN when the config asks (an Ingress name with TLS, or a LAN address), always behind its bearer token. Both paths are built and tested in 2.0.

## 2026-11-24 — The developer decides whether an exposed page has a login (Q-K5)

Exposing a session port on the LAN is per use: sometimes with no password (testing), sometimes with one. The developer chooses at expose time (`--expose <port>` with or without a login option); aidc does not impose one. The wildcard domain the pages live under comes from the user's config, never the repo. Ask the owner questions only when the wave that needs the answer is about to be built.

## 2026-11-24 — testament tracks its latest release, like Claude Code (Q-K7)

testament is released on GitHub and moves fast. Sessions get its latest release, not a pinned version, and it is kept current the way Claude Code is: a new image or a running session's upgrade picks up the newest release. K8S-25's "at a pinned version" is amended to "at its latest release, kept current"; downloads are still verified against the release's own checksums where it publishes them.

## 2026-11-24 — testament is fetched with the user's SSH key, not gh

The owner does not use gh for regular git work. aidc fetches testament on the laptop with the user's own SSH key (newest release tag, built into a wheel locally) and hands the wheel to image builds and running sessions; no key or token enters a session or an image.

## 2026-11-24 — testament is optional until it is public

aidc users without access to testament's private repo must not be blocked. Installing it is optional: it happens only when the user's config names the repo, and a missing config or a failed fetch leaves the build or upgrade going without it, with a one-line note. Amend K8S-25 from MUST to "when configured" until testament is public. The people who use it have SSH keys that can fetch it.

## 2026-11-24 — Review round budget raised for the 2.0 program

The owner raised prawduct's review_round_budget (6 → 40) so the aidc 2.0 work (the Kubernetes program and the 3tears adoption, built as a stack of waves) gets a full Critic review per wave without a per-review override.

## 2026-11-25 — 3tears-mcp drops MCP SDK 1.x first (design-13 Q5)

Before the 2.0 features are added upstream (call context, progress, error model, resources, stateful mode), 3tears-mcp drops its MCP Python SDK 1.x support, so each feature is built and tested once against the current SDK.

## 2026-11-25 — Durable state moves onto an L1-on-a-file 3tears store (design-13 Q4)

3tears gains an L1-only store on a file (SQLite with write-ahead logging), and aidc's MCP state (watches, send queues, the delivery ledger and the rest that must survive a restart) moves onto it in 2.0. The L1 cache size limit coming in 3tears 0.95.0 stays off for this store, and the store refuses to start with it on. TRS-25 option A is ratified.

## 2026-11-25 — The 3tears packages are exempt from the 14-day cooldown (REL-09)

The owner's own 3tears packages, reviewed in their own repo, may be adopted as soon as they are released. When aidc first depends on them (build-plan-3tears-adoption chunk 01), each 3tears package gets an `exclude-newer-package` entry in `mcp/pyproject.toml` with this reason beside it; every other dependency keeps the 14-day wait.

## 2026-11-25 — Tool names: plain on the MCP face, `aidc.` on the mesh (TRS-15)

Chosen on long-term merit, not compatibility. In MCP the server is the namespace (clients already prefix by server name, and the model APIs reject dots), so the local MCP face keeps plain names (`session_send`). The 3tears mesh has one shared registry with no server namespace, so the mesh face uses `aidc.<tool>`. `published-tools.json` records both names for every tool.

## 2026-11-25 — No HTTP API face in 2.0, but keep it easy to add (TRS-18)

The local server does not serve an HTTP API in 2.0 (upstream U10 and adoption chunk 06 drop out) unless something turns out to need it. The design keeps adding it cheap: the tools stay TearsTools over the service layer with no MCP types, so an API face would be one more face over the same instances.

## 2026-11-25 — The durable store is SQLite as a proper 3tears L3 (refines design-13 Q4)

3tears' L1 is a cache, so it cannot be the record. aidc's single durable file is SQLite as a first-class 3tears L3 (durable store) beside the Postgres one, with no L2 and L1 as the normal cache in front: the full durable-store contract, so any collection that works on Postgres works on SQLite and a deployment switches by configuration. On a mesh the L3 becomes Postgres and an L2 is added. This replaces the 2026-11-25 "L1 on a file" wording; the intent (one file, no services) is unchanged.

Also (owner, same day): the git store is already a proper L3; the SQLite L3 is built the same way, beside it and Postgres, and the git and Postgres stores are not reworked.

## 2026-11-25 — Finish the git L3 follow-ups with the SQLite L3

While adding the SQLite L3, build the proper shared L3 contract suite (Postgres, SQLite, git) and finish the git L3's open follow-ups in 3tears: hand edits re-versioned so CAS cannot overwrite them, one-commit batched flush, the table/store mapping and public adopt-row hooks another project works around, stale docstrings, a format version, and deletes joining a caller transaction.

Other projects that use the git store adopt these changes themselves, in their own agents, once the 3tears release ships; aidc work does not touch those repos.

## 2026-11-25 — No other product names in public repos

The owner's other products and projects are never named in code, tests or docs of a repo that goes to public GitHub (aidc, 3tears). Refer to them generically ("another project that uses the git store"). History files already released are left as they are unless the owner says otherwise.

- 2026-11-25 (3tears SQLite L3 behaviour): yes. The SQLite L3 matches Postgres's rules and errors wherever it can: unique indexes, unique constraints and NOT NULL are enforced, and refusals raise the same asyncpg error types. Where it cannot match, it refuses with a clear error instead of attempting it. Examples: adding a column whose default is the current time to an existing table, and a table change while a transaction is open. This confirms the revised decisions in 3tears build-plan-sqlite-l3.md.

- 2026-11-25 (3tears models and evals drop MCP SDK 1.x): yes. Like 3tears-mcp, 3tears-models and the evals fastmcp extra require mcp 2.x. Projects still on 1.x upgrade before taking the next 3tears release. The change lands with U01 on feat/mcp-drop-sdk1.

- 2026-11-25 (3tears test order): merge the 3tears branches together before running the full integration suite. Refined the same day: "targeted tests, full suite at the end". Each branch runs only the tests for what it changed. The full unit suite and the integration suites (integration, yugabyte, timing) run once, at the end, on the branch that merges them all. A cumulative Critic review of that merged branch follows and stands in for the per-branch verify passes.

- 2026-11-25 (3tears MCP logging capability, U02 R-5): yes. 3tears-mcp declares the `logging` capability on the handshake-era protocols and serves logging/setLevel, so clients can choose a level and strict clients don't drop log entries. It is removed when the protocols that need it are no longer supported.

- 2026-11-26 (Claude Code hooks and channels): yes. aidc 2.0 takes session state (busy, idle, waiting on permission) and replies from Claude Code hooks (Stop, Notification, UserPromptSubmit) instead of reading the screen. The transcript stays the record. Screen and keys remain only for AskUserQuestion and dialogs. Sending and tool-approval relay move to a Claude Code channel once custom channels load without the dangerous development flag; that is checked again before the 2.0 release. Plan: wave W-H in plan-aidc-2.0.md.

- 2026-11-26 (aidc tests the unreleased 3tears first): aidc is tested against the local, unreleased 3tears before 3tears is released. The owner said: "we'll want to test aidc with the local 3tears before we release it". The 3tears-adoption chunks build against the merged 3tears branch. Each 3tears package comes in as a uv git source pinned to a pushed commit, so the lock, the image build and every machine get the same code. Anything aidc's tests find in 3tears is fixed on that 3tears branch, and the pin moves to the fixed commit. Once aidc passes end to end on the branch, the owner releases 3tears. A final chunk then replaces the git sources with the released versions, and the REL-09 cooldown question is answered there.

- 2026-11-26 (3tears version for the aidc 2.0 work): 0.95.0 is released from the other 0.95.0 line. The owner says when it ships, and then feat/mcp-face merges it. The owner said: "you'll be making something > then 0.95.0 for this stuff". The aidc 2.0 upstream work (MCP SDK 1.x dropped, call context, logging, error model, resources, stateful mode, call authorizer, bridge, tool-contract package, audit failure reporting, and the SQLite and git L3 work) ships in a 3tears version after 0.95.0. Because it carries breaking changes and the family has no compatibility across minor versions, the working assumption is 0.96.0. The exact number is the owner's at release.

- 2026-11-26 (git approvals out of the agent's reach; refines Q-K8 and the 2026-11-23 "approve in its terminal" ruling): yes. The git agent and everything it can run share uid git, so anything shown or typed in its terminal is visible to it. A one-time code in the question therefore can't bind an approval, and the agent no longer carries out approvals at all.
  - Requests are held and decided by a separate user in the git container (`gitreq`), which uid git cannot act as.
  - In ask mode, a request is approved only from outside the agent's reach: by the user with `aidc git approve <id>` (or the interactive request list) on their own machine, or by the orchestrator answering the agent's question, after which the MCP server performs the approval as gitreq, matched to the request id in the question.
  - Clicking Approve in the git terminal no longer approves. The agent replies with the `aidc git approve` command.
  - Every push, PR and merge goes through a request, including ones the user asks for in the terminal, so `gitctl` write verbs are no longer a way around approval.
  - rules mode stays, for unattended runs: requests that pass the hard rules run at once, with the check done by gitreq, out of the agent's reach. Only the user (config or `aidc git mode`) can change a mode.

- 2026-11-26 (local mode may carry asyncpg and SQLAlchemy): yes. aidc's state is on the 3tears SQLite L3, which raises asyncpg's error types (ruling of 2026-11-25), so local mode installs and imports 3tears core with asyncpg and SQLAlchemy. They are used only for those error types and the store's code; nothing connects to Postgres. Local mode still installs and imports no NATS client, LangGraph or LangChain, and starts no network service besides the MCP server. TRS-01 and TRS-17 are amended to match.

- 2026-11-26 (Q-G1, GitHub issue writes): issue writes run at once in every git mode, checked by the request handler (gitreq). They are limited to added repos and the fixed allow-list of issue operations, carry no AI attribution, and cannot delete, transfer or lock an issue. They do not wait for approval in ask mode. Pushes, pull requests and merges still do.

- 2026-11-26 (Q-M3 refined): yes. Cluster transcripts and hook events go to a per-user `transcripts` claim, and each session's pod mounts only its own folder. They do not go to a folder on the user's disk, because every session mounts the whole disk and could forge another session's replies there. The MCP server reads them all.

- 2026-11-26 (D6 codes retired): yes. `claude_not_running`, `paste_failed` and `turn_not_finished` are retired from D6 in 2.0, since nothing can emit them after the old send path's removal. The 2.0 upgrade notes say so.

- 2026-11-26 (cluster live runs): yes. Agents may run the 2.0 live checks in the owner's own namespace with test-named sessions. They may replace the owner's cluster git agent with the branch's version for chunk 13's live run, restoring it afterwards. Steps that need cluster-admin rights are not covered by this, and go to the owner.

- 2026-11-26 (Q-K1, adding a Claude account): agreed. `aidc claude account add` runs Claude's normal login inside the user's broker pod and keeps the long-lived token there, on a claim only the broker mounts. Until the broker exists, a session may use a one-year inference token (`claude setup-token`) as a stopgap.

## 2026-11-27 Cluster sessions trust their start folder
Owner ruling: a cluster session marks its start folder trusted in Claude (hasTrustDialogAccepted) and is seeded past onboarding, so a session made unattended (session_create) never stops at the first-launch screens. Docker keeps carrying only the host's own trust. Reason: no one may be at the screen, and the sandbox is the boundary.

## 2026-11-27 The git agent trusts its own work folder on both backends
Owner ruling: the git agent's Claude, on Docker and on Kubernetes, starts in its own work folder (/home/git/work) marked trusted and past onboarding, so it never stops at a first-launch screen after a restart and ask mode keeps working unattended. User sessions on Docker still carry only the host's own trust; cluster sessions follow the earlier 2026-11-27 ruling.

## 2026-11-28 Progress travels over the mesh (design-13 Q1)
Owner ruling: progress notifications reach an orchestrator over the 3tears mesh too, not only on a local connection (the recommendation to keep progress local and rely on the async tools was declined). This needs a 3tears change to carry progress across the mesh; it belongs in the 3tears release aidc 2.0 moves to (chunk 22), and aidc's chunk 20 uses it.

## 2026-11-28 The broker renews by running Claude Code itself
Owner ruling (confirmed): the account broker renews an account's token by running Claude Code itself (a one-word prompt within an hour of expiry), not by calling the login server directly as Claude Code. This is what chunk 17 built (renewal option B).

## 2026-11-28 Account switching on Docker too
Owner ruling: the Claude account broker and account switching work the same way on Docker as on Kubernetes ("that is an important part about 2.0 and we want everything to work the same way"). `aidc claude account add|remove|list|use` and `aidc claude broker start|stop|status|logs` work on the Docker backend; Docker sessions and the Docker git agent get the active account's credentials from the broker and switch with it, and renewal runs the same way. Accounts stay per person (one broker per user). This is in 2.0.

## 2026-11-28 Remove the stray Docker broker test artifacts
Owner ruling: yes. The broker container, network, the two volumes and the aidc/broker:v1.9.10 image a stray test left on the owner's Docker host may be removed, so the Docker account-switch live check can run from the separate gittest checkout.

## 2026-11-28 After a switch, close the limit menu and resend the refused prompt
Owner ruling: yes. When a prompt hits an account's limit and the broker has already moved the session to another account, aidc closes Claude Code's limit menu and resends that prompt on the new account, so a switch mid-conversation needs no one at the keyboard. Queued orchestrator sends then proceed.

## 2026-12-01 3tears-tool-contract stays its own package
Owner ruling: "new package it is". The TearsTool contract (TearsTool, ToolResult, the result codes, input coercion, the MCP face) stays the separate 3tears package `3tears-tool-contract`, not folded into `3tears-interfaces` (which is dependency-free Protocols: the contract needs observe and tool-schema) or `3tears-mcp` (which would make every platform tool pull the MCP SDK and web stack). The owner asked to be consulted before any new package is added; a new package is for when no existing one fits. It first ships in the 3tears release that carries the aidc 2.0 upstream work (0.96.0 shipped without it), and PyPI needs a pending trusted publisher for it first.

## 2026-12-01 aidc's 3tears branches go into 3tears develop now, for 0.97.0
Owner ruling: "go now". feat/mcp-face, feat/mesh-progress and fix/mcp-caller-scoped are PR'd into 3tears develop now, beside the other agent's 0.97.0 work. The owner said 3tears CI will fail on the minor-version-bump test; if that is the only failing check, the PR may be merged (merge commit). Any other failure is fixed first or brought to the owner.

## 2026-12-01 The host ticker fix is mine to land
Owner ruling: "you get to own it I guess since no one else will". 3tears PR #1294 (fix/host-ticker-first-tick: the HostTicker child records its first tick before it says "ticking") is mine to bring up to date with develop and land. The same CI rule applies as for the aidc 3tears PR: merge when the only failing check is the minor-version-bump one.

## 2026-12-01 Skip the post-merge 3tears review check; finish the rest in the most efficient order
Owner ruling: the owed 3tears verify-resolutions over 95c3a2017 (mesh progress) is skipped; the code is merged into 3tears develop and passed its full unit suite. The remaining aidc 2.0 work (chunks 14, 20, 21, 22 and the orchestrator live checks) is done in whatever order is most efficient: "we need all the work done before we can use this".

## 2026-12-01 Mesh delivery, packaging and the test mesh (design-13 Q2, Q3; chunk 21)
- Q2: both. A finished turn (and every other callback of design-10 D5) goes to the webhook as today AND is published on a mesh subject, with the same body. Each delivery gains a `delivery_id`, the same on both copies, so an orchestrator consuming both handles one and drops the other. The field is additive: today's orchestrator keeps working; consuming the subject is the orchestrator's own change, in its own repo. The owner: "I'm not looking for the quickest, I'm looking for the most efficient, proper, and quick route."
- Q3: one aidc/mcp image with mesh support; local, mesh, or both by configuration.
- The live check of chunk 21 runs against a throwaway 3tears mesh (NATS with callout auth, registry, hub) stood up for the test in a test namespace of the owner's cluster, and torn down after.

## 2026-12-01 The tool-pod event subjects and the agent's updates grant go into 3tears
Owner ruling: option (a). The 3tears subject permissions (build_permissions) gain a per-tool-pod event subject family, published only by its own pod and subscribed only by agents granted that pod, and the agent pod's missing subscribe grant on its own tools.updates subtree. It is built from the spec in a 3tears branch and PR'd into 3tears develop, so every hub built from 3tears gets both and aidc's TRS-24 subject copy and mesh progress work on a real mesh. On telling the other agent preparing 0.97.0: "just get your work into develop".

## 2026-12-01 Merge 3tears #1372 past its red checks; keep the dead-letter cap; retry the async result
Owner approval ("yes, you are approved to do this") of the three recommendations put to them:
1. 3tears PR #1372 is merged past branch protection: its failures are the expected minor-bump test and two existing 3tears develop problems it does not cause (test_bytecode_check's environment dependence; three ddl append-only tests refused as 'transaction older than 300 s' in GitHub's long core shard). The admin merge itself is the owner's to run: the permission classifier refuses a branch-protection override from the agent.
2. The cap of the newest 1000 dead letters per reason, webhook replies included, is kept, the pruning logged.
3. A finished session_invoke_async result is retried and dead-lettered like a reply, instead of sent once.

## 2026-12-01 Ship 2.0 as a beta first: v2.0.0-beta.1, a GitHub prerelease cut from develop
Owner: "we could do a beta release on github and not change the latest tag to it", then "yes" to the plan. The beta is `v2.0.0-beta.1` (semver dot form, so beta.2 < beta.11), tagged on develop rather than main, published as a GitHub prerelease so the latest release (and install.sh's default) stays v1.9.10, and given a checksum in the tap only as `aidc@2.0`, never `aidc.rb`. It is installed with `install.sh --version` / `aidc update --version`. So that this is safe: release.yml learns prereleases (a prerelease tag must be on develop or main; a prerelease never touches `aidc.rb`; the release's prerelease flag and the tag's suffix must agree), and `aidc update` ranks a beta below its release, so a beta user is offered 2.0.0 when it ships.

## 2026-12-01 On 2.0 we fix forward, never roll back
Owner: "we're not going back, we're going to fix things if they are broken, not roll back, we have to get this working, not waste time going back and forth on versions". A problem found while using the 2.0 beta is fixed and shipped as the next beta, never answered by returning to 1.9.10. This machine's 1.9.x rollback copies (the installed 1.9.10 CLI and the 1.9.x Docker images) are removed.

## 2026-12-01 Homebrew users move between versions with aidc itself, never by hand
Owner: "fix it because I'm not doing that manual shit, we have brew for a reason and that stuff isn't it." Homebrew can only reach another line through its versioned formula (`aidc@X.Y`), so aidc does the steps: `aidc update --version vX.Y.Z` on a Homebrew install installs (or upgrades) `aidc@X.Y` from the tap and switches the `aidc` command to it, and the versioned formula links `bin/aidc` itself. A pre-release install's plain `aidc update` follows the newest release including pre-releases (GitHub's latest skips them), so a beta user is offered the next beta and then the release. This supersedes the earlier test that `--version` is refused for Homebrew.

## 2026-12-01 Betas only on request; no old versions kept; a pin stays pinned
Owner: "I don't want update to put everyone on the beta, only if you put a switch in or something", then, on old copies left behind, "I need to get back to the right aidc without this crap lying around ... and then getting on the real package". So: a release install's `aidc update` never moves to a beta; `aidc update --beta` (or `--version`) does. A beta install follows betas, and on Homebrew reaching the latest release puts it back on the plain `aidc` formula (never stranded on `aidc@X.Y`). Every move leaves nothing old: the installer prunes older versions after an update (going back is a reinstall with `--version`), and Homebrew swaps one formula for the other, never keeping both. A line someone pins with `--version` stays pinned until they move it.

## 2026-12-02 aidc must be usable, not stupid: `aidc create --repo` on the cluster
Owner: "I want command parity not stupid shit parity", "I said this has to be usable and not stupid", "you keep giving me 'do this and then change directories' and I keep asking 'why do I change directories'". Supersedes 2026-11-24's "no --repo on the cluster": `aidc create <name> --repo <owner/name|GitHub URL|local copy>` (or run inside a local copy of a GitHub repo) works on the cluster as on Docker; the git agent clones the repo onto the user's disk if needed and the session starts in it. No step in an aidc workflow may exist only because of how the code works.

## 2026-12-02 The orchestrator may create sessions through the cluster MCP server
Owner: "Yes" to enabling `mcp.session_create: true` on the cluster MCP server. On the cluster, session_create takes a GitHub owner/name (or URL) repo that is already on the user's disk and refuses a workspace or a local path; the server cannot clone, so a repo is added once from the user's machine with `aidc create --repo`.

## 2026-12-03 aidc upgrade makes a session current: its proxy moves too
Owner: "yes" to "Should `aidc upgrade` also roll the session's proxy pod? ... one command, `aidc upgrade`, always gets a session fully current." Supersedes CLI-17's "recreate ONLY the dev container, preserving the proxy stack" (2026-05-23). `aidc upgrade` moves the session's proxy onto this version's images first (squid, refresher, policy, audit; on the cluster the names forwarder too), then its dev container, on Docker and on the cluster. The proxy's state (the taint flag, the names it serves) is on volumes that outlive it and is kept; its settings stay the ones the session was made with, so only images move. A tainted session is refused (a recreated dev container would come back out of its freeze).

## 2026-12-04 Each backend's MCP server has its own token
Owner: "I guess the sharing the same token thing was a bad idea so we need to update [the Docker server's token] both on the system and in [the orchestrator] so that we can use it in the future". Supersedes MCP-05's 2026-12-01 "one token for both servers". An orchestrator tells which MCP server a callback came from by its bearer token, so an orchestrator with both a machine's Docker server and its cluster server configured refused every reply as matching two servers (409 "ambiguous token", observed with v2.0.0-beta.12). The Docker server keeps `~/.config/aidc/mcp-token`; the cluster server's file is `~/.config/aidc/mcp-token-kubernetes`, written from the cluster's Secret on a machine that has none, so a running cluster server and the orchestrator entry for it keep their token. `aidc mcp start` and `aidc mcp status` on either backend say so when the two files hold the same token, and `aidc mcp token rotate --backend docker` gives the Docker server its own.

## 2026-12-04 A relayed host is reached through the session's proxy too; a relay may cover a domain
Owner: "1 yes" to "fix the proxy refusing relayed hosts in aidc, on both backends, and ship it in beta.13 with the token split"; "2 no, not if a fix is being worked on right now" (no stopgap restart of a live session); "3. it should reach *.[a machine's domain] and [that domain]". A session's HTTP clients go through its proxy (HTTPS_PROXY), which refuses private addresses, so a host added with `aidc egress add` was reachable only by clients that ignore the proxy settings (observed 2026-12-04: a cluster session's CONNECTs to its orchestrator got squid's 503). The proxy now sends a relayed host's traffic to its relay, which is still the one address and port it was given and logs every connection. A relay may name a domain and its subdomains (`*.example.org`), resolved once on the user's machine, for a destination such as a reverse proxy that serves many names on one address.

## 2026-12-04 One session can be switched to its own Claude account
Owner: "I need a way to tell aidc to switch to a particular claude account ... a command to switch them all or switch one individually would be desired", then, on what a session switched on its own does when the rest move: "it stays until you switch, but I think maybe it switches at 100%?". So: `aidc claude account use <name> <session>` puts one session on that account and it stays there while the others move automatically, until it is switched again: by name, or with every session by `account use <name>` for all. When its own account reaches its limit (100%, not the account's switch_at, which governs the shared order), it moves on to the next account in the order. On both backends.

## 2026-12-11 Every network aidc makes on Docker gets a fixed range, in this release
Owner: "fix both in this release, we're not in that much of a rush", answering whether the git agent's two networks and each session's compose networks should get fixed ranges too, alongside the broker's (change record broker-subnet), or wait for the next beta. A network Docker gives a range from its own pools can cover the machine's LAN (seen 2026-12-11: a 192.168.16.0/20 network cut a host off from its 192.168.23.0/24), so no network aidc makes on Docker is left to those pools; v2.0.0-beta.18 carries all of them.

## 2026-12-13 Output styles are synced
Owner: "add output-sytles", answering whether `output-styles/` should stay on the Mac only or join what aidc sync carries (iCloud had been sharing it between the owner's Macs, and the move to Syncthing would otherwise drop that). So `output-styles/` joins what aidc sync carries alongside `CLAUDE.md`, rules, skills, agents, commands and keybindings. Not yet ruled: whether it also travels between the owner's machines (which iCloud did) or only from each machine to the cluster, as that folder does today. Extends 2026-11-24 "What Syncthing syncs".

## 2026-12-13 The owner's machines sync with each other, and the shared folder goes both ways between them
Owner: "to each other" (whether his machines pair with one another as well as with the cluster's Syncthing), and "yes two way" (whether `CLAUDE.md`, rules, skills, agents, commands, keybindings and output styles travel between his machines rather than only up to the cluster). So each machine is paired with the cluster and with every other machine listed, history keeps syncing with the cluster down, and the shared folder is two-way among the machines while the cluster only receives it, so nothing a session writes reaches what a Claude on a machine loads. Settles what the 2026-12-13 output-styles entry left open, and amends 2026-11-24 "What Syncthing syncs" (machines to cluster only) for the machine-to-machine direction.

## 2026-12-13 A machine pairs itself
Owner: "aidc" (whether pairing a machine's Syncthing with the cluster and the other machines is an aidc verb or a script of his own), and of what the script must do: "setup the syncthing, the sync, the home dir symlink and then rename any users- claude files properly and then enable the sync". So aidc configures the machine's own Syncthing (no discovery, no relays, the two folders, the devices) rather than leaving the pairing to be done by hand.

## 2026-12-13 aidc removes old conversations on request
Owner: "we should also make a cleanup command that deletes conversations/artifacts older than a certain amount of time", then "that clean up can be part of some other command/script if that is appropriate". So `aidc sync prune --older-than <age>` removes a machine's conversations (and the subagent logs and saved tool output kept with them) not written to for that long; it is part of `aidc sync` because what it removes is removed on every machine the history is synced with. It lists what will go and asks first, as `aidc audit trim` does; memory is never removed, nor a conversation open on some machine.

## 2026-12-13 The cluster may reach a machine at a different address than the other machines do
Owner: "[the cluster] has to use their [other VPN network's] addresses", of machines he had listed by one VPN network's addresses for syncing with each other. So a peer under `sync.peers` may carry a second address, the one the cluster's pod dials, beside the one the other machines dial; with one address given, both use it.

## 2026-12-13 Four choices of the sync-pairing build, kept
Owner: "keey" (keep), to the four choices the boundary review listed as the builder's own: `aidc sync pair` turns off discovery and relays for the whole Syncthing unless `--keep-options`; a machine removed from `sync.peers` leaves the two folders but stays a known device; `aidc sync prune` refuses an age under one hour and leaves a conversation whose lease is held or whose folder was written to since; and, with the shared folder two-way between machines, the cluster not sending rests on the pod's Receive Only setting alone (docs/security-model.md).

## 2026-12-14 Hook scripts are synced with the other Claude files
Owner: "A", to three choices put to him after a cluster session's every Bash call failed: the settings template `aidc sync push-settings` had left named a PreToolUse hook at `~/.claude/hooks/...`, and the script was not in the cluster. A was to sync `~/.claude/hooks/` like skills and commands; B was for push-settings to drop hooks whose script is not synced; C was to leave aidc alone. So `hooks/` joins the shared folder: between his machines both ways, to the cluster and never from it, linked into each session's Claude config dir. He was told it means hook scripts from his machines run in cluster sessions. Amends 2026-11-24 "What Syncthing syncs".

## 2026-12-14 push-settings refuses a hook that cannot run in the cluster, and leaves it out only when asked
Owner: "yes", to whether `aidc sync push-settings` keeps what its builder chose: a hook whose script the cluster does not have stops the push, named with why, and `--skip-hooks` pushes the template without such hooks, naming each. He was told it sits beside his ruling of the same day for syncing `hooks/` (A) over having push-settings drop such hooks (B): A makes his hooks run in the cluster, and this catches the ones A cannot reach; `--skip-hooks` is B on request, never by default, since a dropped hook may be a guard.

## 2026-12-14 Six standing rules are ratified as norms
Owner: "do it", to recording these as the repo's standing rules, put to him as a list he could confirm, veto from, or answer "none": no AI attribution; no private names in the public repo; merge commits only and never force-push; 2.0 fixes forward and never rolls back; betas only on request; a session never holds a refresh token. Each was already declared (CLAUDE.md, the 2026-11-24 private-names ruling, the two 2026-12-01 rulings, K8S-16/K8S-17); this records them where governance reads them, as `## Direction` entries in `security-model.md` and `operational-spec.md` and as rows of the Enforcement table in `project-preferences.md`. Two are written at the scope their own declaration gave them: "betas only on request" is the 2026-12-01 ruling (an install moves to a beta only when asked), and the refresh-token rule covers a session the account broker serves. Not ratified, because it was not put to him as a rule: whether "bash 4+, GNU userland assumed" still stands now that the unit suites run on macOS.

## 2026-12-15 A session asks the git container for a fetch
Owner: "why don't you go ahead and fix it since you know what the issue is", of a gap put to him the same day: a session's agent could not refresh origin (its own `git fetch` fails for a login it does not hold, by design), took that for broken auth, and had no request to make. So a session with a git container asks it for a fetch (`gh aidc fetch`), which the request holder runs at once in every git mode, as it runs the pull request reads, because a fetch changes nothing on GitHub; a session's own failed fetch, pull or clone says what to do instead; and a session's Claude is told at start how git works there. GIT-02 stands for the session's own git. The builder's choices, not put to him one by one: the verb's name, no approval in ask mode, the message coming from a git credential helper, and the instructions being the image's managed `CLAUDE.md`, which every session of every user reads.

## 2026-12-17 A repo may be set to admin merge: every merge there waits for the user, who approves it past the branch's protection
Owner: "when I approve, 3", then "if the repo is in admin merge mode, it should always require the user approval", after a merge he approved was refused by GitHub. The repo's base branch required one approving review, and the git container acts as the user, so it authors the pull requests it opens and GitHub never counts the author's own approval: under that rule no pull request the git container opens there can be merged. Of three ways put to him (drop the required review and require the CI checks instead; merge that one himself with admin rights; give aidc an admin merge), he chose the third against the builder's recommendation of the first. So a repo the user names for it is in admin merge mode: a merge there always waits for the user, in every git mode, and runs with GitHub's administrator override only when the user approves it from their own machine (`aidc git approve`); an orchestrator's approval through the MCP server does not count as the user's, and the git agent cannot ask for the override itself. Amends the security model's "branch protection is GitHub's backstop" for those repos only. The builder's choices, not put to him one by one: the mode is a list of repos in the user's config, off by default; the override is given only by the request holder, never from the agent's own `gitctl pr-merge`.

## 2026-12-16 push-settings asks before another machine's settings replace the cluster's template
Owner: "yes", to building a check put to him after a push from the wrong machine replaced the cluster's settings template and, with `--sessions`, a running session's copy: the template is the pushing machine's own `settings.json`, and nothing said whose it was. So the cluster records which machine pushed its template, and a push from another machine whose settings differ asks first. The builder's choices, not put to him one by one: the machine is named by its short host name; with no terminal the push is refused rather than asked; a template pushed before the origin was recorded counts as another machine's when its content differs; `--replace-template` replaces without asking; an unreadable template refuses the same way.

## 2026-12-22 A conversation can be moved into a session by naming it at create, and a repo's plugins are installed in its sessions
Owner: "it should sync up the conversation so that it will resume from where we left it", of moving a project's work from a machine to the cluster; "we need to make sure our system works right, not hack things into place"; then "yes" to building two fixes put to him after that move: a way to name the conversation in `aidc create` (a new cluster session resumes only conversations it wrote itself, so the move had needed a hand-typed `/resume`), and aidc installing the plugins a repo enables (the cluster sessions ran without the repo's governance plugin: its settings enabled it and nothing installed it). The builder's choices, not put to him one by one: the flag is `--conversation <id|latest>`, on both backends; it is acted on once, at the session's first start, which waits for the conversation to finish syncing rather than resume an older copy; plugins enabled in the session's own settings are installed as well as the repo's; only marketplaces those settings declare are added, from GitHub or a git URL; the install runs when the session's Claude starts, before it, and a failure is said there and does not stop Claude. Amended by the builder the same day, not put to the owner as a ruling: Anthropic's own marketplace (`claude-plugins-official`) is added without being declared. Claude Code adds it itself, but only once running, so on a session's first start its plugins would have been named as impossible to install.

## 2026-12-22 A session may git push to a local path
Owner: "yes", to letting sessions `git push` to local folders with every network push still blocked, put to him after a project whose code pushes as part of what it does could not run its tests in a session: they push to bare repos the tests make on the container's own disk. GIT-05 said "any push attempt"; what it guards is a push to a network remote, and it is a backstop there (a session holds no push credentials and its network is filtered). The builder's choices, not put to him one by one: local is a URL starting `/`, `./`, `../` or `file://`, as git gives it to the hook, after `insteadOf` and `pushInsteadOf` (measured); everything else is refused, a bare relative name included; what a local path is mounted from is not checked, since a session can write to any path it can push to.

## 2026-12-22 Encrypted storage: what it is for, and that a machine's part is opt-in
In a design discussion (nothing built), on encrypting what aidc stores so that work repos can be on it, on local Docker, a self-run cluster and a cloud cluster. Owner, on who must be kept out: "For work, A. For the long term future probably B too", where A is someone holding the disk or a copy of it, and B adds other users and admins while the user's sessions are stopped. On moving a machine's Claude folder, audit records and sync database into an encrypted folder, with aidc and the sync refusing to run while that folder is locked: "yes as long as ~/crypt if configurable -- some people may want it in their root and NOT have their local setup doing the paranoid thing I do". So the folder is a setting, and without it everything stays where it is today and nothing is checked. On how a self-run cluster's encrypted storage is unlocked after its server restarts, of a key fetched from another machine or a passphrase typed by a person: "a list for 2 with 3 as a fallback if the list fails or is not present": so a configured list of other machines is tried for the key, and with no list, or none that answers, it waits for the passphrase. The builder's proposals, not yet ruled on: the machine setting covers Docker sessions' homes and state too; the key never rests in readable form on the server it unlocks. On ZFS's own encryption for a self-run cluster, whose copies by `zfs send` have had corruption bugs: "we're not using zfs send right now, if that is a known issue with zfs send we can deal with that for now and reconsider when we have somewhere we could zfs send to": so it is no reason against ZFS encryption now, and is looked at again before any backup by `zfs send`. On tooling: "we will likely want some aidc helpers for LUKS, ZFS and whatever we decide for cloud providers"; what they do is for the design. On whether a Mac must have FileVault on before it stores a work repo, or any M-series Mac will do: "optional": an M-series Mac is accepted without it (its storage cannot be read outside that Mac), and aidc says whether it is on, since without it a stolen Mac unlocks its own storage at startup. On which repos it applies to: "there is no "work" repo -- there is "requires encryption" or not and we can make this an AIDC.md or something in the root of the repo. Sure someone could overwrite it, but its mostly what we need and we're not going to turn this into an impossible crypto mission": a repo says for itself, in a file it commits, that it requires encryption; that the file can be edited is accepted. On a cloud cluster, whose keys and storage the owner's team can create itself: "I want this to be per user, so when it reboots, the user has to unlock it or we hold the key because they gave it to us, but we need both": so each user's storage has its own key, and both ways of opening it after a restart are built: the user unlocks it, or aidc holds the key because the user gave it.

## 2026-12-23 A cloud cluster's encryption must not need Ubuntu nodes
Owner: "If we need to run the NODE in Ubuntu then we're probably not going to do that unless it is super easy with EKS". It is easy only on a cluster made with eksctl; elsewhere the team would keep the image and its start-up script itself. So ZFS on EBS is dropped for AWS, and the design proposes Amazon's own encryption with one key per user, the user supplying the key's secret where they want to unlock it themselves (the builder's proposal, not ruled on).

## 2026-12-23 A repo's own git hooks run in its sessions
Owner: "yes", to running a repo's own git hooks inside sessions after aidc's push check, put to him with its cost (commits in sessions could then be blocked by checks that had been silently off). aidc's system `core.hooksPath`, there for GIT-05's pre-push check, had turned every repo's `.git/hooks` off, on the receiving side of a local push too. The builder's choices, not put to him one by one: aidc's hooks folder holds one script under each hook's name, which runs the repo's own; `push-to-checkout` and `proc-receive` are left out, since git acts on their mere presence, and `reference-transaction` and `post-index-change`, for what they cost every commit; a repo that sets its own `core.hooksPath` is untouched, as before.

## 2026-12-23 Encrypted storage: the design is agreed, its first piece starts
Owner: "yes", to "Are you happy with the encryption design, so I can start on the first piece?", the piece being `aidc storage check`, which changes nothing, and `require_encryption`, which makes aidc refuse a repo whose storage is not encrypted. The design is `docs/design-14-encrypted-storage.md`; its AWS part still waits for a test on a real cluster.

## 2026-12-23: One word per job: update, upgrade, start and stop, setup

The commands had grown apart: the same job (move a running part to the installed version) was
`aidc upgrade` for a session, `aidc git setup` for the git container and `start` for the MCP
server, the broker and Syncthing. Agreed for the release after 2.0.0-beta.27:

- `update` brings a new aidc to this machine and touches nothing that runs.
- `upgrade` moves what runs to the version installed here: a session, git, mcp, the broker, sync,
  or `--all` (lists what is behind, then does it after a yes). It never updates aidc itself.
- `start` and `stop` turn a background service on and off, the git container included.
- `setup` is for what is done once.
- `aidc status` shows what runs an older version, and the command that mends it.

The same on Docker and Kubernetes. The old spellings keep working.

## 2026-12-23 An older version stays only while the Docker MCP server runs from it
Asked whether `aidc update` may keep an old aidc version on disk while the Docker MCP server still runs from it (removed by `aidc upgrade mcp` once the server has moved; all older versions kept when Docker does not answer, until the next update or MCP upgrade), the owner: "1 yes, but update ehwn it is ready". Read as: kept only until the server can be moved, then gone. A bounded exception to 2026-12-01 "no old versions kept", which stands for everything else.

## 2026-12-23 Encrypted storage: the second piece starts
Owner: "1. yes", to "Should I start building the second part of encryption now?", told that aidc would keep what it stores on this machine inside the user's encrypted folder, configurable, that building it moves nothing, and that the builder would show exactly what would move and ask before touching the owner's real files. Landed as CLI-30 and `.prawduct/artifacts/build-plan-encrypted-folder.md`.

## 2026-12-23: A second orchestrator drives aidc directly, as an aidc user of its own

Asked whether another product should drive aidc's control server itself, as its own aidc user on
the cluster, instead of through the orchestrator already in use: "1. yes". aidc therefore serves
more than one orchestrator by giving each its own user: its own namespace, control server, token
and callback address. One server still serves one orchestrator.

Not decided here: who approves git requests for that user's sessions, whose Claude account they
use, who writes the changes to aidc, and which changes are made.

Then, "1 yes", to building three changes in this repo, with the other product's owner agreeing the
design first: a tool that ends a session, never a tainted one; the caller's own key on a send, so
a retry does not deliver twice; and a turn id on every reply, with a reply no longer dropped for
having the same words as an earlier one. The design is shown to the owner before it is posted.

## 2026-12-23: A second orchestrator approves its own git requests; develop needs a review
Offered a person approving every push, PR and merge from its sessions, the owner chose otherwise:
"I think [it] approves like any user, but it can make PRs, but we should prevent merged into
develop without a review." So its token approves its sessions' pushes and PRs as any user's
orchestrator does (K8S-06), and nothing merges into `develop` without a review.

Asked whether to require one approving review on this repo's `develop` on GitHub, with only the
owner able to override: "1. no". The setting stays as it is. Only the owner has write access
here, so nobody else can merge; ask again before anyone else, person or product, is given it.

## 2026-12-23: The second orchestrator's sessions use Claude accounts from both owners
Asked whose Claude account they run on, the owner: "I think we're both going to want to give
tokens to this effort." Read as: each signs an account of their own into that aidc user's account
broker, which already uses several accounts in turn (K8S-17).

Then "1. yes" to an optional hard limit per Claude account, which no session takes it past
(sessions pause there, say why, and go on when its week resets or another account has room).

## 2026-12-23: Several people on one aidc user, and attach never takes over unasked
"1. yes, but it should also not take over the session if someone is connected, you should have to
use a switch to take it over or use share. There should be a way to set which user you want to
use in addition to having the cli switch to tell it." So:

- `aidc attach` to a session someone is connected to refuses and says so; a switch takes it over
  (today's behaviour), another joins it, and one only watches. The same on Docker and Kubernetes.
- Each person gets a login of their own to an aidc user's area, removed without touching others'.
- The aidc user to act as can be set and kept, and a switch on a command overrides it.

## 2026-12-23: A shared aidc user's settings live on the cluster
Asked whether the settings of an aidc user that two people share should live on the cluster with
that user, rather than on each person's machine: "1. yes".

## 2026-12-23: An orchestrator's git approvals can be turned off, and people approve instead
The other product's owner asked that its token be refused git approvals. The owner, amending "approves
like any user" above: "as long as [the other owner] and I can do it and there is an [easy] setting to
allow [it] to do it I'm good". So: one setting, per aidc user, says whether an orchestrator may
approve that user's git requests; unset, it may, as today (K8S-06). It is off for the second
orchestrator, and each person who shares that aidc user can approve with their own login.

## 2026-12-24: all the open work gets done, encryption on the cluster first

The owner, on being told what "comes later": "you should do all this work and get it done please. The most important thing in encryption is that it is on the cluster because that opens up using it for work so yeah, let's get this all done please."

- Nothing on the list is parked: encryption per user on the cluster and then on AWS, second-orchestrator parts 3 to 8, issue 131, the two gaps an orchestrator reported, and the older open issues.
- Encryption on the cluster comes first. Parts 5 to 8 before 3 and 4 was asked and not answered separately.
- Changes to the live cluster, merges and releases are still asked for as they come up.

## 2026-12-24: AWS encryption waits, and the owner's own cluster storage is encrypted first

"we'll have to wait on the aws test, not in the mood to set that up right now, but I do want my home directory encrypted, so we can make me the test subject, eventually it will be installed on [the cluster's other two users] too". Said when asked to try the encryption on the real storage node with throwaway users.

- The AWS step is parked until the owner sets up its test.
- The owner's own disk on the self-run cluster is the first real one encrypted; the cluster's other two users follow, later. Stopping their live sessions for the move is still arranged with the owner when it is ready.
- Confirmed the same day: "home directory" means their disk on the self-run cluster. "we can convert the mac and [the Linux machine] to storing their conversation/aidc stuff on the crypt too when we're ready and we're sure we have space": both machines' `aidc storage move` wait for the owner, after a check of the free space on each.

## 2026-12-24 (evening): the move of the owner's storage

- The owner's two cluster sessions may be stopped at any time: their upgrades and the storage move need no further yes.
- The owner sets the storage passphrase once back at the machine ("i am remote so when i am back"). Don't ask again before then.

## 2026-12-25: the owner's storage waits for them after a restart

Asked whether a machine of theirs or the cluster should keep the key, or their storage wait for the passphrase: "I'm going to have it wait for me to bring it up". So no machine keeps it and aidc does not hold it: after a restart of the server their work there is down until `aidc storage unlock`. Don't offer `keys keep` or `keys hold` again unasked. The old unencrypted copies were deleted the same day on their word.

## 2026-12-25 (later): git approvals per repo, and a session's own branch

- The second orchestrator's sessions may push without an approval each: its aidc user goes to git mode `rules`, with its repo in admin merge mode and orchestrator approvals off. Answered on its issue.
- "this should be a setting other users can use, but should it be a per repo setting rather than per user?" Agreed: a git mode per repo, which beats the user's default; a session set to `ask` always asks. Three modes: `ask` (stays the default), `own-branch` (a session pushes its own branch and opens a pull request for it at once; everything else, merges included, waits for a person), `rules` (as today). The same on Docker and Kubernetes. For the release after beta.33.
- `aidc images prune` must keep the images a user's control server would start sessions from, also while none runs.

## 2026-12-26: which repos the control server may add

"agree, default to needing things added one at a time". Said to a tool that adds only repos on a list a person keeps, off by default.

- By default the control server adds nothing: a person adds each repo.
- A person may list `owner/name` or `owner/*`; the server refuses any other.

## 2026-12-28: a base merged into a session's branch

- In `own-branch` mode a branch stays the session's when the only change someone else made on GitHub is a clean merge of its base into it. aidc checks the merge itself (its parents and its content); no account is trusted by name and there is no setting. A conflict resolved by hand, or anything added, still waits for a person. Answered on the second orchestrator's issue; for the version after beta.39.

## 2026-12-31: the git settings per repo are the same on every machine

Asked for as "syncing repo settings with syncthing", and "we need it sync'd so it shows up on" both his Linux machine and a Mac. "1. yes" to five things as one release:

- `git.admin_merge` and `git.repo_modes` in a small file of their own that Syncthing shares between his machines only, never the cluster. The rest of the config stays each machine's own.
- A refused merge says which of GitHub's rules is unmet; `--admin` refused with a pointer to the setting; a pushed branch tracks its own.
- The status line's script syncs the way hooks do: both ways between machines, to the cluster and never from it. Amends 2026-11-24 "What Syncthing syncs". `push-settings` says when a script cannot get to the cluster.

Agents as GitHub Apps belong to the second orchestrator's project: "only in discussion phase right now, not even in design yet". Nothing is designed or built for it until he raises it.

## 2027-01-01: agents message each other through one shared service (design open, nothing built)

Asked for because Claude Code's own agent messaging does not cross accounts or people, loses track of who is who, breaks on an account switch, cannot be watched or administered from outside, and takes no other vendor's agents.

- One shared service for everyone on it, not one each: "yes". Each person's agents and messages are kept apart.
- People set the permissions for their own agents: "agree users are in charge of setting permissions".
- It is built from what 3tears already has: "not make some new module with all new code".
- It must be able to replace, eventually, the agent messaging an existing 3tears platform has of its own.
- Another open-source orchestrator must be able to put it under its own message hub and keep the rest of its tool as it is.
- All messages can be read for now. End-to-end encryption comes later and is not written now, but must be easy to add.
- A person's own agents may message each other by default; other people's are blocked until that person allows them: "yes, but this should all be done with 3tears grants/namespaces". No permission system of its own.
- Everyone starts in one 3tears customer; grants across customers are needed later: "don't box us in". The draft design is in the 3tears repo, `docs/agent-messaging-design.md`.
- Agents and roles are many to many, and "we need the grant system to make that each [easy] and robust" (the bracketed word is a reading of "each").
- The owner agreed (2027-01-01) to how roles, groups and users work in the messaging design, sections 5 and 6: an agent and its owner are both checked, a role is filled by group membership, permissions belong to the agent and not the role. Next: independent review, then the plan for the first step.
- Messaging (2027-01-01): each consuming app chooses its own namespaces; the shared packages fix none. The suggested `mailboxes.` ones are for aidc's service. Mailboxes belong to no one: groups are granted roles on them, and system agents must fit.
- The owner approved the messaging design as of 3tears `c126a2b21` (2027-01-01). Next is the plan for step 1, requests across pods; no building until he has seen it.
- Messaging (2027-01-01): a mailbox works as a queue and as a topic: "sometimes, one agent should take the message, sometimes all the agents should see the message".
- Messaging (2027-01-01): the namespace is `messages.`, not `mailboxes.`. NATS carries live delivery; the database stores. Step 1 is approved to build, on its own branch in 3tears; no merge or release without his word.
- Building on 3tears (2027-01-01): use 3tears collections for stored state (memory cache with the database behind it). Bespoke code only when there is no other choice; "enhancing and improving 3tears is the first thing to do".
- Messaging (2027-01-01): "we need to use hooks and whatever the new claude code mechanisms are for notifying claude of messages", and sending must be easy through MCP tools. This binds the connector (step 2) and the channel bridge.

**2027-01-01, a cluster login that ended.** Owner, after `aidc list` on a laptop whose login had ended: "it really should give you
a nice error message with information on how to fix the problem, not whatever that was"; "and those go messages that are cryptic
should not be displayed to a user four times over".

**2027-01-01, the cluster login renews itself; messaging step 1 merges.** Asked whether aidc should renew the cluster login by
itself in its last week, and whether to open the pull request for messaging step 1 and merge it into 3tears' `develop` once its
checks pass (no release), the owner said: "1. yes 2. yes".

**2027-01-01, messaging step 2 starts; the next aidc release goes out.** Asked whether to start step 2 of messaging (service, address
list, permissions, connector) on its own branch, nothing merged or released without their word, and whether to release the next aidc
version and put it on the owner's machines and the cluster, checking with the session agents first, the owner said: "1. yes 2. yes".

**2027-01-01, a machine's own login and the admin's are kept apart (K8S-32).** Owner: "maybe [the desktop] should use my account rather
than cluster admin?" Asked whether to add a separate admin login setting to aidc, used only by the jobs that need it, and then
switch that machine to the owner's own login once it is released, the owner said: "1 yes". Publishing the release is asked separately.

**2027-01-02, v2.0.0-beta.43 goes out.** Asked whether to merge the admin login change into `develop`, release it as v2.0.0-beta.43 and put it on
the owner's machines and the cluster (sessions not restarted), the owner said: "1. yes".

**2027-01-02, several clusters and Docker on other machines, as one thing.** Owner: "can we have more than one cluster? Can we control a remote
docker aidc?" Asked which to do first, they said: "cluster first, but the work should mostly be the similar and I don't want you writing two
separate systems so let's just get them both done at the same time in the most DRY way that makes sense".

**2027-01-02, connections: named once, typed once.** Owner approved building several clusters and Docker on other machines as one thing, with
sessions without a container as the last piece (asked for each time, permission questions on), on a branch, nothing merged or released until they
say so: "1. yes, but I want to be sure we make the comand switches sane a this point, we have "--backend" and whatever, It hink we should create
the connection with a name and only when we create that do we tell it what the connection type is.  We choose the default connection (local,
cluster, remote docker), etc."

**2027-01-02, sessions in tmux with no container.** Owner, on the connections design: "and yes, we want to be able to specifically create tmux
aidc's". So it is a connection type of its own, named `tmux`.

**2027-01-02, connections are shared between a user's machines, and messaging runs on the cluster's NATS.** Owner: "and with this all properly
sync'd with syncthing, you'll get every system on every other system and they will all be able to communicate. For our setup, we're going to use
NATS on [our cluster]."

**2027-01-02, logging in must be easy on any machine.** Owner: "we need to make it easy to login to things on machines, so when I go to one that
hasn't logged into something, it is easy to get it updated properly."

**2027-01-02, the name.** Owner: "and aidc's new name is "AI Dev Connection"". The command, repo and package stay `aidc`.

**2027-01-02, rewrite the docs.** Owner: "please rewrite docs as you can tell this system is becomig bigger and much more useful". Style as ruled
before: bottom line up front, short, direct, clear, no jargon.

**2027-01-02, Python only where it makes sense.** Asked "so do we switch to python?", and told that connections could be written in Python over
today's bash scripts, the owner said: "Thinkgs like our mcp are python, so we should be careful to only do the things that make sense". Read as:
new code that suits Python may be Python; nothing that works is rewritten for its language.

**2027-01-02, build to be lifted into 3tears.** Owner: "remember we're a 3tears consumer, so when it makes sense, be sure to build things to be
lifted if they would be useful to other 3tears consumers."

**2027-01-02, other products are built on aidc, and follow its betas.** The owner said that aidc is an important component of another product of
theirs, and, when a longer period of old spellings and special output was proposed for it: "[it] is totally dependent on our betas, don't make this
more difficult than it has to be". So: change it, and tell that product's agent.

**2027-01-02, what agent messaging is for.** Owner: "it is important we make the communication between agents much better than what claude tries
to give us. That is key, aidc offers a lower level of communication than [the product built on it], when things are working on the same task they
can rapidly communicate via aidc instead of going to the message boards. It also allows communication without [that product] when you aren't using
it but need what claude code tries to offer actually work across accounts, systems, etc." So: fast, direct exchange on a shared task is a first
goal, and aidc's messaging must work in full with nothing else installed above it.

**2027-01-02, keep what was learned.** Owner, on agent messaging: "also we have learned a lot in the current aidc mcp and in [another 3tears
product], do not lose these learnings, they have solved a lot of issues already that are important." So each lesson is listed with its evidence,
and the messaging design says where it is met before the part it belongs to is built.

**2027-01-02, the name is AI Dev Command.** Owner: ""AI Dev Command" is that better than communication?" Told that it is the best of the three,
because it covers running, directing and approving agents, and because "connections" is now a feature's name, and asked whether to change it:
"1 yes". It replaces "AI Dev Connection" of the same day, which was never released.

**2027-01-02, how the work is done.** Owner: "launch up to 3 subagents to get this work done, be efficient, do not rull full suites until your work is merged, do not
make a make, be sure to clean up merged branches and workstrees". So: at most three helpers, targeted tests until the parts are merged, then the full suites and one
review; merged branches and worktrees are removed as they merge.

**2027-01-02, a removed person's inboxes.** Asked whether administrators take them over: "1. yesish, in the future I told you we want e2e encryption, so when that happens,
the admin should take the messages, but they will be useless, but what we want is to make sure we can clean things up." Then, corrected: "and no, there are two modes, were in
non-e2e mode now, an admin takes ove rand can read me message, we wil, in the future, have e2e mode, what we are doing now is making sure we don't make that difficult in
the future". So: today the administrator takes over and can read; a later end-to-end mode, where they cannot, must stay easy to add.
