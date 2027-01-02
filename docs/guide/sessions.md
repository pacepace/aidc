# Work in a session

A session is Claude, your repo and the tools to build it, in a container of its own. You start it, leave it running, and come back when you
like.

```bash
aidc create my-feature --repo ~/code/some-project
aidc attach my-feature          # Claude is already running; Ctrl-b d leaves it working
aidc kill my-feature            # when the work is done
```

This page is about sessions in a container, which is what you get unless you ask for another kind. For Claude with none around it, see
[With no container](connections.md#with-no-container).

The first time, type `/login` once. To skip that in every new session, see [Claude logins and accounts](claude-accounts.md).

## Start one

**A repo on its own:** `--repo`, as above. Only that folder is in the session.

**A repo that needs the ones beside it:** add `--workspace`, a folder that holds them all. Claude starts in the repo, and the others are at
`../`.

```bash
aidc create service-a --repo ~/code/myorg/service-a --workspace ~/code/myorg
```

**On a cluster:** the same commands. See [Run on a cluster](kubernetes.md).

## Attach, share and leave

`aidc attach <name>` opens the session in your terminal. It has three windows:

| Window | What is in it |
|---|---|
| 0 `claude` | Claude, continuing the last conversation |
| 1 `shell` | a terminal in the repo |
| 2 `logs` | empty, for whatever you want to watch |

If another terminal is already attached, `aidc attach` stops and asks you to choose:

| Switch | What it does |
|---|---|
| `--share` | both of you see and type |
| `--watch` | you see, and cannot type |
| `--take-over` | the other terminal is disconnected |

The windows are [tmux](https://github.com/tmux/tmux). The keys you need:

| Keys | |
|---|---|
| Ctrl-b d | leave; Claude keeps working. Use this, not `exit`, which closes the window |
| Ctrl-b 0, 1, 2 | go to that window |
| Ctrl-b [ | scroll back; `q` stops |
| Ctrl-b % and Ctrl-b " | split the window side by side, or top and bottom |
| Ctrl-b arrow | move between the parts |
| Ctrl-b z | make one part fill the window, and back |
| Ctrl-b ? | every other key |

## See how it is doing

```bash
aidc list                                # every session
aidc status <name>                       # its parts, versions and where its record is
aidc logs <name> --component squid       # what it asked the network for
aidc logs <name> --component policy      # malware matches
aidc refresh <name>                      # fetch the malware list again now
```

**"not logged in"?** Claude Code there has no login and answers nothing. Open the session with `aidc attach <name>` and type `/login`. Until
then `aidc send` and an orchestrator's prompts are refused.

**"login ended"?** The login ran out. `/login` in the session mends it too. Prompts still go in, since a prompt is how Claude finds a renewed
login, but the one that met the ended login got no answer: send it again.

## What comes from your machine

| | In the session |
|---|---|
| This project's Claude conversations and memory | shared: what either side writes, both see |
| Claude's working files for this project | shared, on Linux when your user id is 1000. Not on a Mac |
| Your Claude settings, theme and hooks | copied when the session is created. Later changes do not cross either way |
| Your plugins | read-only. In a cluster session they are installed there instead |
| Your status line script | read-only |
| Your Claude login, API keys, MCP servers and prompt history | never |

Settings are copied, not shared, because they can hold hooks that run on your machine: a session must not be able to write those.
`share_memory`, `share_scratchpad` and `share_plugins` in your [settings](config.md) turn the sharing off.

## Keep build folders apart

A session is Linux. Your machine may not be. If both use the same `.venv` or `node_modules`, one of them breaks.

List those folders, and the session gets its own empty copy of each. Yours is left alone.

```yaml
# .aidc/config.yaml in the repo
container_only_paths:
  - .venv
  - frontend/node_modules
  - packages/*/node_modules      # * works; ** does not
```

- For many repos that need the same list, put it in `.aidc/config.yaml` in the workspace folder. Both lists apply.
- Each session has its own copies, so two sessions on one repo do not collide. They start empty and go with `aidc kill`.
- If some are left behind: `aidc clean-env <session>`, or `aidc clean-env --project <repo-path>`.
- A folder listed here that is also committed to git is hidden inside the session.

## New package versions wait 14 days

pip, uv and npm skip versions published in the last 14 days. Most malicious releases are found and removed within days, so waiting avoids
them. To take a newer one, this once:

```bash
uv add somepkg --exclude-newer false
pip install --uploaded-prior-to "$(date -u +%FT%TZ)" somepkg
npm install --min-release-age=0 somepkg
```

- A project's own `uv.toml`, `pip.conf` or `.npmrc` still sets its own rule.
- Claude Code, the Go, Rust and Python toolchains and Ubuntu's packages are not held back.
- One gap: a venv made with `/usr/bin/python3 -m venv` ignores the wait until you run `pip install -U pip` in it. `python -m venv` and
  `uv venv` are fine.

## Check pages in a browser

`npx playwright install chromium` is enough; what it needs is already in the image. For Firefox or WebKit, also run
`sudo npx playwright install-deps firefox` (or `webkit`).

## What runs for each session

On Docker, five containers named `aidc-<name>-…`:

| | |
|---|---|
| `dev` | Claude and your repo |
| `squid` | the way out to the network |
| `refresher` | keeps the malware list current |
| `policy` | watches for malware matches |
| `audit` | keeps the record |

## Tearing down

`aidc kill <name>` removes the session's containers, storage and network. Your repo stays as it is, and so do:

- **its record,** until you [trim it](#kept-audit-trails)
- **Claude's working files,** in `/tmp/claude-<your user id>/`, so a later session finds them. A restart of your machine clears them.

## Kept audit trails

```bash
aidc audit list                              # every record kept: session, dates, size
aidc audit trim my-feature                   # one session's
aidc audit trim --older-than 30d --dry-run   # what would go; drop --dry-run to remove it
```

- `trim` lists what will go and asks first. `--yes` skips the question; with no terminal and no `--yes`, nothing is removed.
- The record of a session that still exists is never removed.
- On a cluster the volume and its data go too. If the cluster keeps the volume, aidc names it.
- Every command warns when the records pass 100 MB. `AIDC_AUDIT_WARN_BYTES` changes that. A cluster's total is checked about once a day.
