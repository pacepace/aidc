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

## What goes away

- `--backend docker|kubernetes`, and the config's top-level `backend:`. During the 2.0 betas both are still understood and answer with
  the new spelling, because scripts and orchestrators use them. They are in no help or doc, and are removed in 2.0.0. `--backend kubernetes`
  with two clusters is refused, naming them.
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

## Rules

- A session name on two connections is refused with both named, never guessed.
- A connection that does not answer is said, and the others are still shown.
- What is kept for a cluster (MCP token, image record, kept user, users' logins, tunnels) is kept per connection.
- A remote machine is asked about its own Docker only, never its connections.
- `create` on a remote machine uses the same folder there, and is refused when it is missing. Nothing is copied.
- A `tmux` connection cannot be the default: it is named each time. Claude's permission questions are on there, `aidc list` marks it, and
  the user's own Claude settings are not changed.

## Chunks

1. Connections in the config, `aidc connection`, `--on`, the default, `aidc_on`; `local` and one cluster through it; the old spellings.
2. Several clusters: per-connection files, login messages and renewal, admin login. The shared list, and what stays on each machine.
3. Remote: ssh, a terminal for attach, quoting, versions that differ, no aidc there.
4. List, find, status, versions and upgrade over every connection at once; one that is slow or away.
5. The MCP server's `session_create` and `session_list` by connection name.
6. Tmux, with no container: create, attach, share, list, kill, logs, and prompts from an orchestrator.
7. Docs and every message that names a command; a real trial on two clusters and two machines; cumulative review.

## To settle

- A second cluster to try it on.
- How the MCP server, itself in a container, reaches remote and tmux connections (chunk 5: an ssh key of its own, or none).
