# What keeps you safe

Inside a session Claude runs without asking permission. aidc assumes it might do anything it is able to, and limits what it is able to do.

## What a session cannot do

- **Reach your files.** It sees the repo you gave it, that project's Claude history and working files, and copies of a few Claude settings.
  With `--workspace` it sees that whole folder.
- **Push code by itself.** It has no ssh key, GitHub token or real `gh`. Its commits leave only through the git container, if you set one
  up, by the rules you chose. See [Pushes and pull requests](git.md).
- **Go round the network filter.** The only way out is a proxy that blocks known malware domains and some countries' domains. A session on
  Docker has no other route, even for a process that ignores the proxy settings.
- **Use your Docker.** It has its own, which goes away with the session.
- **Control other sessions.** The server that drives sessions is blocked from inside them.

## What happens when something goes wrong

A session that asks for a known malware domain is marked **tainted** and frozen. You cannot clear the mark. Look at what it did, then start
again:

```bash
aidc list                        # shows which session is tainted
aidc logs <name> --component policy
aidc kill <name>                 # your committed work and the record of the session are kept
aidc create <name> --repo <path>
```

To be told without freezing, set `taint_response: notify` in your [settings](config.md).

## What is recorded

Web requests through the proxy, shell commands, the Claude conversation and every malware match. The record stays on your machine, or on the cluster, after
the session is gone. See [Kept audit trails](sessions.md#kept-audit-trails).

## What it does not stop

- **Secrets in your repo.** Claude can read them, and could send them to a site nobody has listed as bad. Keep them out of the repo.
- **A bad package from a real registry.** New versions wait 14 days, which catches most, not all.
- **A malware site too new to be on a list.**
- **An escape through the kernel.** On Docker, sessions run privileged, so keep your machine patched.
- **A session with no container.** You can make one on a [`tmux` connection](connections.md#with-no-container), by naming it each time.
  Nothing on this page holds for it: Claude runs as you, and asks before it acts.
  A program can give it work only after you run [`aidc mcp connect`](orchestrators.md#your-other-machines-and-sessions-with-no-container).

## Options that loosen it

You have to ask for each of these, and aidc warns you about those that open the network:

| Option | What you give up |
|---|---|
| `--egress direct` | the network filter, and the record of where the session went |
| `--network <name>` | everything on that Docker network is in reach, usually the internet too |
| `--egress-tcp host:port` | that one address is in reach; each connection is recorded |
| `--trust-repo-config` | the repo's own settings file may loosen the rules |

The full reasoning, threat by threat, is in the [security model](../security-model.md).
