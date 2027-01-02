# aidc: AI Dev Command

Start, direct and watch your AI coding agents, on your own machine or on a cluster. They work without stopping to ask, and you can reach
them from anywhere.

Each session is a container with Claude, your repo and the tools to build it. It keeps running when you close your laptop. It cannot
touch the rest of your machine, and it can push code only by rules you set.

```bash
aidc create my-feature --repo ~/code/some-project    # start one
aidc attach my-feature                               # Claude is already running; Ctrl-b d leaves it working
aidc list                                            # everything you have running
aidc kill my-feature                                 # done; the record of what it did is kept
```

## What you can do with it

- **Leave Claude working.** Sessions run in the background. Attach from any terminal, or share one with a colleague.
- **Run several at once,** each on its own repo or branch, on your machine or on a cluster.
- **Let it push and open pull requests, safely.** You choose per repo: ask me first, or follow fixed rules. → [Pushes and pull requests](docs/guide/git.md)
- **Use several Claude accounts,** and move to the next when one reaches its limit. → [Claude logins and accounts](docs/guide/claude-accounts.md)
- **Drive sessions from another program.** An orchestrator can create sessions, send prompts and read replies. → [Drive sessions from another program](docs/guide/orchestrators.md)
- **Share a cluster with other people.** Each has their own sessions, storage and logins. → [Run on a cluster](docs/guide/kubernetes.md)
- **Keep code encrypted,** on your machine and on the cluster. → [Encrypted storage](docs/guide/encrypted-storage.md)

## Start

You need Docker, `bash`, `jq` and `yq`, on Linux or macOS.

```bash
curl -fsSL https://github.com/pacepace/aidc/releases/latest/download/install.sh | bash
aidc rebuild                                         # builds the images; the first time takes a while
aidc create my-feature --repo ~/code/some-project
aidc attach my-feature                               # type /login once, and start
```

Homebrew, a fixed version, updating and removing: [Install, update and remove](docs/guide/install.md).

## What keeps you safe

Claude runs without asking permission inside a session, so the session is what limits it:

- **Your machine is out of reach.** A session sees its repo and that project's Claude history, not your other files or your Docker.
- **It has no GitHub login.** Code leaves only through a separate container that holds the login and applies your rules.
- **The network is filtered.** Known malware sites are blocked, and a session that tries one is frozen.
- **It is all recorded.** Network requests, commands and conversations are kept after the session is gone.

Some options loosen this, and say so when you use them. Read [What keeps you safe](docs/guide/safety.md) before you rely on it, and the
[security model](docs/security-model.md) for the full detail.

## Guides

| I want to… | |
|---|---|
| install, update or remove aidc | [Install](docs/guide/install.md) |
| start, watch, share and end sessions | [Work in a session](docs/guide/sessions.md) |
| log in to Claude, or use several accounts | [Claude logins and accounts](docs/guide/claude-accounts.md) |
| let sessions push and open pull requests | [Pushes and pull requests](docs/guide/git.md) |
| reach a database, a web page or another network | [Network access](docs/guide/network.md) |
| use a cluster, alone or with others | [Run on a cluster](docs/guide/kubernetes.md) |
| use several places to run sessions | [Connections](docs/guide/connections.md) |
| encrypt code and conversations | [Encrypted storage](docs/guide/encrypted-storage.md) |
| drive sessions from another program | [Orchestrators](docs/guide/orchestrators.md) |
| look up a command | [Commands](docs/guide/commands.md) |
| look up a setting | [Settings](docs/guide/config.md) |
| change aidc itself | [Work on aidc](docs/guide/developing.md) |

## License

MIT. See [`LICENSE`](LICENSE).
