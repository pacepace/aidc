# Connections

A connection is somewhere your sessions run. You make it once, with a name. After that you use the name:

```bash
aidc create demo                # on your default connection
aidc create demo --on lab       # on another, this once
aidc attach demo                # wherever it is
aidc connection list            # yours, which is the default, and whether each answers
```

Two need no adding:

| Name | What it is |
|---|---|
| `local` | Docker on this machine |
| `cluster` | the cluster in the `kubernetes:` block of your config, if it has one |

## Add a cluster

You need the login file the cluster's admin gave you. See [Run on a cluster](kubernetes.md) for what that is.

```bash
aidc connection add lab cluster --kubeconfig ~/.kube/lab-alice.kubeconfig
```

aidc reads the address, your user name and your disk's storage class with that login. The file stays where it is. If aidc cannot tell
something, it says which switch to add:

| Switch | |
|---|---|
| `--context NAME` | which context of the file. Without it, its current one |
| `--user NAME` | your aidc user on that cluster |
| `--storage-class NAME` | the storage class of your disk |
| `--admin-kubeconfig FILE` | the cluster admin's login, if you have it too. Used for [admin work](kubernetes.md#keep-your-own-login-and-the-admins-apart) only |

**Settings for that cluster only** go in `~/.config/aidc/connections/<name>/settings.yaml`. The keys are those of the
[`kubernetes:` block](kubernetes.md#settings), without the `kubernetes:` line.

**Two clusters, each with its own things.** A connection has its own login, which renews itself as long as you use it, its own admin login,
MCP server token, kept user (`aidc user use`) and open ports.

## The same list on all your machines

If your machines are [paired with `aidc sync`](kubernetes.md#keep-one-claude-history-on-every-machine), a connection you add on one is on all of them.

- **Shared:** its name, type, address, your user name there and its storage classes, in `~/.config/aidc/synced/`.
- **Never shared:** your login. On each other machine, give it one with the same command:
  `aidc connection add lab cluster --kubeconfig <file>`. `aidc connection list` says which still need it.
- **Each machine's own:** the default, the settings in `~/.config/aidc/connections/`, and the kept user.

`aidc connection add cluster cluster` shares the cluster in your `kubernetes:` block too.

## The default

```bash
aidc connection use lab         # new sessions go there from now on
aidc connection use             # say which it is
```

It is the line `connection: lab` in `~/.config/aidc/config.yaml`. Without one it is `local`. It also decides which git container, MCP server
and Claude accounts a command means.

Commands that name a session find it wherever it is. If two connections have a session of that name, aidc asks you to say which.

**With several clusters,** `aidc list`, `aidc status`, `aidc audit`, `aidc storage check` and `aidc upgrade --all` show Docker and one
cluster: your default, or else the first. They name the others. Add `--on <name>` to see one.

## Remove one

```bash
aidc connection remove lab
```

aidc forgets it. Its sessions go on running, and your login file stays.

## If you used `--backend`

| Before | Now |
|---|---|
| `--backend docker` | `--on local` |
| `--backend kubernetes` | `--on cluster` |
| `backend: kubernetes` in the config | `aidc connection use cluster` |
| `backend: docker` in the config | `aidc connection use local` |

Your `kubernetes:` block works as it is.
