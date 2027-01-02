---
artifact: build-plan
version: 1
scope: connections
branch: feat/places
base: develop
lifecycle: active
last_validated: 2027-01-02
depends_on:
  - artifact: docs/requirements.md
  - artifact: docs/design-12-kubernetes.md
  - artifact: docs/design-10-turn-state-and-sending.md
governed_by:
  - artifact: project-preferences
    dispositions:
      - "what must survive a restart is a row of the 3tears state store → conforms: where the server's places are is its `places` table; the ssh keys are files, as ssh reads them"
      - "bash CLI, shellcheck, shell tests stub what reaches the host on PATH → conforms"
      - "no private names in the repo → conforms"
partition: serial — every chunk edits the dispatcher, lib/connections.sh and the guides
---

# Build plan: connections

Status: approved by the owner 2027-01-02 (`.prawduct/owner-rulings.md`), on its own branch. Nothing merges or is released without their word.
Chunk 1 starts from `develop` with the admin login change (2.0.0-beta.43) in it: both edit `scripts/k8s/lib.sh`.

## What it gives

A **connection** is somewhere sessions run. It is made once, with a name and a type. After that only the name is used.

| Type | Sessions run in |
|---|---|
| `local` | Docker on this machine |
| `cluster` | a Kubernetes cluster |
| `remote` | Docker on another machine, over ssh |
| `tmux` | tmux on a machine itself, this one or another over ssh, with no container |

## Commands

    aidc connection add ranch cluster --kubeconfig FILE [--context NAME]
    aidc connection add mac remote --ssh HOST
    aidc connection add desk tmux [--ssh HOST]      no --ssh: this machine
    aidc connection list                  name, type, whether it answers, which is the default
    aidc connection use ranch             the default from now on
    aidc connection remove mac            forgets it; its sessions are left alone, and it says so

    aidc create demo                      on the default
    aidc create demo --on mac             on another, this once
    aidc create demo --on desk            in tmux, with no container
    aidc list                             every session, with its connection
    aidc attach demo                      wherever it is

`--on <name>` is the one switch that says where. No other command takes a type.

## The same list on every machine

With `aidc sync` paired, connections are shared: added on one of the user's machines, they are on all of them.

- **Shared** (`~/.config/aidc/synced/`, beside `git.yaml`): each connection's name, type and address. One file per connection, so two
  machines adding at once do not conflict. The folder's ignore list lets these files through.
- **Never shared:** kubeconfigs, ssh keys, tokens. Each machine has its own login, and `aidc connection list` says which connections still
  need one here, with the command that adds it.
- **Each machine's own:** the default, and the kept user.
- **A machine's own Docker and tmux have one name everywhere.** The entry says which machine it is (`~/.config/aidc/machine-id`). On that
  machine it runs directly; on the others, over ssh. So a name means the same place wherever it is typed, and `local` is only what an
  unpaired machine calls itself.
- A synced entry is data: names and addresses are checked before use, and none can carry a command or an ssh option.
- Another person's machines are not in it. Sharing between people is the messaging service's grants, not this.

Connections are how commands reach a machine. Agents talk to each other through the messaging service, not over these.

## Logging in

One command, the same on every machine and for every connection:

    aidc login                every connection: what is logged in, what is not, and each missing one in turn
    aidc login ranch          that connection alone
    aidc login --check        says it, changes nothing

It covers what a connection needs, and skips what is fine:

| Login | How it is done |
|---|---|
| a cluster | a new login from another of the user's machines that still has a good one, over ssh, straight into the right file. With none: the one command an admin runs, and where its file goes |
| another machine | ssh is tried; when it is refused, this machine's public key is put there, asking for the password once |
| GitHub, for the git agent | the code to approve in a browser, as `aidc git login` does |
| Claude accounts | each account whose login ended, as `aidc claude account add` does |

- It calls the commands that exist (`user creds`, `git login`, `claude account add`); none of them is written again.
- Every message about a missing or ended login ends with the same line: `aidc login <connection>`. It replaces the several now.
- A command that needs a login that is missing offers to do it there and then, and goes on afterwards. Without a terminal (a script, an
  orchestrator) it stops with that line.
- `aidc login <connection>` works for another machine from here: its own logins are done over ssh, in this terminal.
- A login is shown by name and end date, never printed. None goes in the shared folder.

## What goes away

- `--backend docker|kubernetes`, and the config's top-level `backend:`. They go in the same beta that brings connections. Typing one says what to
  type instead. Products built on aidc follow the betas: their agents are told when it ships.
- The single `kubernetes:` block as the way to name a cluster. A config that has one is read as a connection named `cluster`; `local` exists
  on any machine with Docker. So nobody has to change anything to upgrade.
- `--user` stays: it says who, not where. Its kept value (`aidc user use`) is kept per connection.

## The one mechanism

`aidc_on <connection> <command>` is the only code that branches on type:

- **local:** the command, on Docker.
- **cluster:** the command, with that connection's settings as the `kubernetes` block `k8s_load_settings` already reads.
- **remote:** the same command over ssh, run by the aidc installed there, on its own Docker.
- **tmux:** the session commands over tmux, here or over the same ssh.

List, find a session, status, versions and `upgrade --all` are one loop over connections that merges rows. It replaces `LIST_BOTH`,
`STATUS_BOTH`, `parts_backends` and `aidc_session_backend`.

## What is written in Python, and what is not

The owner: "only do the things that make sense". So:

- **Python:** what is new here and handles structured data: the connection list, `aidc connection`, finding a session, merging rows, `aidc login`'s
  checks. Standard library only, so nothing is installed with it, and it runs on the Python a machine already has. YAML is read
  through `yq`, which aidc already needs.
- **Shared with the MCP server:** only what both really need, which is the connection list and how a session is reached on each type
  (`mcp/src/aidc_mcp/backend.py` has that now). One module, used by both, not a copy.
- **Stays bash:** every script that works today. The new code calls them. None is rewritten for its language alone; one is moved only when a
  change would rewrite most of it anyway, and then with its tests.
- **Always bash:** what runs inside the containers, and the dispatcher's first step.

## What could move to 3tears

The owner: build things to be lifted when other 3tears consumers would use them. 3tears comes first for what it already has; it has nothing
today for reaching a machine over ssh, for tmux, or for driving Claude Code.

| Piece | Who else would use it | How it is built here |
|---|---|---|
| Driving Claude Code in a terminal: send, read the screen and the conversation, know when a turn ends (`mcp/src/aidc_mcp`: `screen.py`, `transcript.py`, `service/tmux.py`, `turns.py`, `sending.py`) | anyone running Claude Code agents, the messaging messaging client among them | chunk 7 needs it with no container. Its way in becomes a small "run this there" interface, and aidc's names leave it |
| "Run this there": one interface over local, container, pod and ssh | anything that reaches several machines | a module of its own, knowing nothing of sessions |
| Ask many places at once, with one that is slow or away still reported | the same | the same module |
| The connection list, `aidc connection`, `aidc login` | nobody: they are about aidc | plain aidc code |

Liftable means: a folder of its own, no import from the rest of aidc, no aidc name or path in it (they are passed in), its own tests, and
3tears' rules for types and docstrings. It moves when a second consumer wants it, not before.

## Rules

- A session name on two connections is refused with both named, never guessed.
- A connection that does not answer is said, and the others are still shown.
- What is kept for a cluster (MCP token, image record, kept user, users' logins, tunnels) is kept per connection.
- A remote machine is asked about its own Docker only, never its connections.
- `create` on a remote machine uses the same folder there, and is refused when it is missing. Nothing is copied.
- A `tmux` connection cannot be the default: it is named each time. Claude's permission questions are on there, `aidc list` marks it, and
  the user's own Claude settings are not changed.

## Chunks

### Chunk 00: Tests side by side in CI

The shell tests run side by side in CI, as they do on a developer's machine.

### Chunk 01: Connections and --on

Connections in the config, `aidc connection`, `--on`, the default, `aidc_on`; `local` and one cluster through it; `--backend` gone.

### Chunk 02: Several clusters

Several clusters: per-connection files, login messages and renewal, admin login. The shared list, and what stays on each machine.

### Chunk 03: aidc login

`aidc login`, and every login message pointing at it.

### Chunk 04: Another machine

Remote: ssh, a terminal for attach, quoting, versions that differ, no aidc there.

### Chunk 05: Every connection at once

List, find, status, versions and upgrade over every connection at once; one that is slow or away.

### Chunk 06: The MCP server's places

The MCP server's `session_create` and `session_list` by connection name.

### Chunk 07: Sessions with no container

Tmux, with no container: create, attach, share, list, kill, logs, and prompts from an orchestrator.

### Chunk 08: Docs, trial and review

The README's opening and security claims, which today say every session is a container; the GitHub description, at the release. Docs and every message that names a command; a real trial on two clusters and two machines; cumulative review.

## Decided while building

- **A connection that was added is two files.** `synced/connection-<name>.yaml` (name, type, address, user, namespace prefix, storage
  classes, runtime class) and `connections/<name>/settings.yaml` (this machine's: where the login is, and any key of the `kubernetes:`
  block). Files aidc writes are kept apart from the `config.yaml` a person writes, so nothing of theirs is ever reformatted. Storage
  class and user are in the shared one because without them another machine could not make a session; neither is a secret.
- **The `kubernetes:` block is read where it is.** It is the connection `cluster`, and keeps every file where it was. `aidc connection add
  cluster cluster` shares it with the user's other machines.
- **The default is one line, `connection: <name>`,** written by `aidc connection use` in place of an old `backend:` line.
- **A config that still says `backend:`** stops only the commands that need the default. One with `--on`, or that names a session, goes on.
- **The cluster's scripts are not told about connections.** Each run gets the user's config with that cluster as its `kubernetes:` block, in
  a file aidc makes (mode 0600). So every script that works today works for any cluster, unchanged.
- **`aidc_on` also asks questions of either type:** `+<script>` is `docker/<script>.sh` or `k8s/<script>.sh` (is this session there, does
  it answer).
- **Python runs only when a connection was added.** With none, the list is two lines of bash, so nobody needs Python to go on as before.
- **The same cluster twice is refused** (same address or certificate, same user): each session would be there under two names.
- **What a machine keeps for an added cluster** is in `connections/<name>/` (MCP token, kept user, other users' logins) and in
  `~/.local/state/aidc/connections/<name>/` (ports, storage key, what was said today). Image records stay in one file: they are already
  kept by the cluster's own id.
- **A machine paired before this** has an ignore list that lets no connection through. `aidc connection add` and `list` replace it, and say so.
- **A crontab line from before** (`aidc storage unlock --kept`) names no connection, and means `cluster`. New ones name theirs.
- **A machine's cluster login is a new token of the same account.** The other machine makes it, and keeps its own. Nothing has to be added
  to the cluster and no admin is needed. What it does not give: one lost machine cannot be cut off alone; `aidc user creds <name> --revoke`
  ends them all. Who wants that gives the machine an account of its own today: `aidc user creds <name> --for <machine>`.
- **The other machines are those in `sync.peers`,** asked over ssh that works without a password (never a prompt). Chunk 4's ssh
  connections can be asked too once they exist.
- **What another machine gives is data.** Only the address, certificate and token are taken, the token must be this user's, and a file
  that names another cluster or another person's login is not written over.
- **Offered there and then: the cluster login.** It is the one that stops a command. GitHub and Claude logins stop nothing here; their
  messages say `aidc login`.
- **Messages from inside the containers say `aidc login`,** with no name: the broker and the git container do not know what the user
  calls the place they run in.
- **The cluster admin's own login is the exception:** aidc did not make it, so its message says to get it from whoever gave it.
- **The other machine's aidc is told which of its places is meant, and what it is called here:** `aidc --here local=mac <command>`. So it
  has that one connection for the run, and its messages say `--on mac`. An aidc from before this knows no `--here`, which is how a too old one is told.
- **A command crosses as base64,** in one line that bash, zsh, fish and csh all read the same. No shell on the way sees an argument.
- **PATH there is a login shell's,** with Homebrew's and `~/.local/bin` after it. Nothing has to be edited there.
- **A machine is added only when it answers:** it says itself which machine it is. At a terminal the ssh key is set up first.
- **The same folder there** is the same path below the home folder, or the same path when it is not in it.
- **ssh connections are shared for 15 seconds:** finding a session and attaching to it is one connection. Not longer, since one
  kept open across sleep or a change of network hangs.
- **Exit code 255 is ssh's own,** kept as it is so a script can tell a machine that is away from a command that failed.
- **`lib/runthere.py` is the piece to lift:** here or over ssh, and many at once with a limit. Containers and pods join it when chunk 6 needs them.
- **One loop asks every connection** (`scripts/everywhere.py`, over `lib/runthere.py`): each command about every place sends one question
  (`+sessions`, `+versions`, `+audit`, `+disks`, `+session-where`) and gets rows back. The bash that prints them stayed bash. With one place
  there is no loop and no Python.
- **The limits are set per question, not by the user.** Nobody has asked for a setting. A person waiting to attach is not kept waiting for a
  machine that sleeps: once a session is found, the others have 3 seconds.
- **What did not answer makes the exit code 1,** so a script never takes a part for the whole.
- **A Docker that is not running is said and is no failure:** many machines have it and work on a cluster.
- **`upgrade --all` tells each place to move each thing** (`+versions roll`), parts first everywhere, so the order and the one question stay
  the same as with one place.
- **A `tmux` connection is an entry like a machine's,** with the address left out for the machine it was made on. Another machine sees it,
  and says to add an address. Over ssh it is the aidc there that runs it (`aidc --here tmux=desk ...`), so aidc must be installed there.
- **A tmux server for each session,** on `~/.local/state/aidc/tmux/<name>.sock`, with one tmux session `main` in it and Claude in the window
  `claude`: the same layout as in a container, so attaching is the same program. What the sockets answer is the list; no file is kept.
- **The user's `.tmux.conf` is not read:** plugins that save or restore sessions would touch both. The keys are then those of any session.
- **`--permission-mode default` is passed** each time, so a user's own `bypassPermissions` does not hold there. Their settings file is not touched.
- **Refused by default:** a command aidc does not know how to do with no container is refused, so a new one is refused until somebody decides.
- **`aidc send` does not wait or queue.** It says why not, with exit code 3. The server's queue is the place for that, if chunk 6 brings it here.
- **A prompt that starts with `!` is refused:** Claude Code runs it as a command with no question, and there is nothing around it here.
- **What was made to lift:** `mcp/src/claude_terminal/` (reading Claude's screen, and typing a prompt), told how to run tmux "there". The
  server's own sending keeps its queue and its async calls, and shares the reading of the screen.
- **`aidc mcp connect <name>` and `disconnect`** turn a connection on for the server. Not under `aidc connection`, since there are two servers, and
  `--on` already says which one an `aidc mcp` command is about.
- **One key for each connection, made by the server in its state folder.** Two servers, or two machines, never share one. What is sent is the public half.
- **The list is checked on the machine, by a program there** (`scripts/served.py`), whatever the server asks. Its folder must be in the home
  folder and not a hidden one or a Mac's `Library`: a container could write itself a key or a start-up program there.
- **A session elsewhere is `demo@mac` in the server.** The same name may be on two machines, and every tool takes one name.
- **What Claude reports and writes there is copied to the server as it grows** (`+follow`), and the queue, replies and states read the copy. So
  they are the same code as for a container. One question each 4 seconds while something is watched.
- **With no container, Claude gets aidc's hooks with `--settings`,** for that run. The user's own settings file is not touched.
- **A prompt that may have arrived is looked for before it is typed again,** when the connection broke while it was sent.
- **Not done elsewhere:** `join`, the usage-limit menu, and the check for uncommitted changes before `session_end`. Each needs more commands on
  the list than it is worth today. The docs say so.
- **On a cluster: one NetworkPolicy for each connection,** with an IPv4 address, because the pod has no DNS. `aidc mcp stop` keeps it.
- **A label on the Docker server holds a digest of what it was started with,** so a changed setting is seen without a list of settings to compare.
- **Where a place is, is a row of the server's state store,** which only the server's process may open. So what `aidc mcp connect` runs in the
  container asks the server over a socket there.
- **The server's copy of a conversation goes when the session does,** after its last reply is sent.
- **The machine that lets a server in writes down what it did,** in a file of at most 256 KB: `aidc connection log`. Questions that only look are
  written once an hour, since they come every few seconds.
- **Settings of the server that only its environment had** (`mcp.allowed_sessions`, `mcp.otel_endpoint`, `mcp.metrics`) come along, as
  `aidc mcp start` now replaces a server whose settings changed (MCP-54). They work on the image aidc ships, and on a cluster.
- **A session's hooks run a copy of their own,** and cannot end with anything but 0: an update removes the folder the session was made from.

## To settle

- A second cluster to try it on.

## Tried for real

2027-01-02, with what ships, beside the tests:

- **Another machine over ssh, with the server's own key:** a real sshd with the forced command, and real Claude Code 2.1.358 in a tmux of its own.
  Create, prompt, the reply read back through Claude's hooks, end, let in and keep out all work. Eleven requests outside the list, a login and a
  port forward were refused.
- **A session with no container on this machine:** create, send, logs and kill with real Claude Code. The user's own tmux was not touched.
- **A Mac:** the suites of connections, remote, everywhere, login, mcp-connect and tmux-sessions pass there. They showed that macOS's own bash ignores
  `-m` beside `-c`, which hid a running Claude from aidc: fixed.
- **Another machine that is away, or has an older aidc:** said in one line, with what to do.
- **Still to try:** two clusters at once, which needs a second cluster's login from its owner, and a whole session on a Mac from here, which needs this
  version installed there. Both come right after the release, which is a beta for this purpose.
