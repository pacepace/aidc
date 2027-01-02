# Commands

Every command, and what it is for. `aidc <command> --help` shows all its switches.

These work with most commands:

| Switch | |
|---|---|
| `--on <connection>` | run it there, this once: `local` is Docker on this machine, `cluster` your cluster, others are the ones [you added](connections.md) |
| `--user <name>` | work as another aidc user of your cluster, this once |

Without `--on`, a command that names a session finds it wherever it is. If two places have one of that name, aidc asks you to say
which. New sessions and everything else go to your [default connection](connections.md#the-default).

## Sessions

| Command | What it does |
|---|---|
| `aidc create <name>` | start a session ([switches](#aidc-create)) |
| `aidc list` | every session, on every [connection](connections.md#everything-at-once) |
| `aidc status` | the same, and what runs an older version |
| `aidc status <name>` | one session: its parts, taint, malware lists, ports, networks and where its record is |
| `aidc attach <name> [--share\|--watch\|--take-over]` | open it in your terminal. If someone is already there, choose one of the three |
| `aidc logs <name> [--component <part>] [--follow]` | the log of a part: `dev` (the default), `squid`, `refresher`, `policy` or `audit` |
| `aidc send <name> <prompt>` | give Claude a prompt, in a session with [no container](connections.md#prompts-from-a-program) |
| `aidc restart <name>` | restart it on the image it has. Ports added with `aidc proxy` are dropped on Docker |
| `aidc kill <name>` | remove it. Its record and your repo stay |
| `aidc clean-env <name>` | remove what a session that is gone left behind. `--yes` does not ask |
| `aidc clean-env --project <path>` | on Docker: remove leftover build folders of a repo, from every session |
| `aidc audit list` | the records kept, on every connection |
| `aidc audit trim [<name>...] [--older-than <age>] [--dry-run] [--yes]` | remove records, never those of a session that still exists |

More: [Work in a session](sessions.md).

## Where sessions run

| Command | What it does |
|---|---|
| `aidc connection list` | your connections: name, type, which is the default, and whether each answers |
| `aidc connection add <name> cluster --kubeconfig <file>` | add a Kubernetes cluster ([switches](connections.md#add-a-cluster)) |
| `aidc connection add <name> remote --ssh <host>` | add another machine, for its own Docker ([how](connections.md#add-another-machine)) |
| `aidc connection add <name> tmux [--ssh <host>]` | add this machine or another for sessions with **no container** ([what that means](connections.md#with-no-container)) |
| `aidc connection use <name>` | make it the default. With no name: say which it is |
| `aidc connection remove <name>` | forget it. Its sessions are left alone |
| `aidc connection log [<name>]` | what aidc's server did in this machine's sessions, where you [let it in](orchestrators.md#your-other-machines-and-sessions-with-no-container) |
| `aidc login [<name>] [--check]` | log in wherever a login is missing or ended: clusters, other machines, GitHub, Claude accounts |

More: [Connections](connections.md).

## Messages between sessions

| Command | What it does |
|---|---|
| `aidc messages` | whom you can write to, and what each is doing |
| `aidc messages service <address> [--ca <file>]` | which messaging service, once for all your machines. Alone: say which. `none`: no more |
| `aidc login messages` | sign this machine in, with a one-time code |
| `aidc messages code [--for approve]` | a one-time code for your next machine |
| `aidc messages join [<session>] [--as <name>]` | a session that runs already, or Claude Code in this folder. Also `leave`, `check` |
| `aidc messages let-in <who> <agent> [--to work]` | let somebody else's agents write to yours. Also `take-out` |

More: [Messages between sessions](messages.md).

## Network

| Command | What it does |
|---|---|
| `aidc proxy <name> add <port>` or `add <yours>:<its>` | open a port of the session on your machine. Also `rm <port>`, `ls`, `clear` |
| `aidc proxy <name> up` | on a cluster: open the session's own ports on this machine too |
| `aidc network <name> add <network>` | let it reach everything on a Docker network, or a namespace of the cluster. Also `rm`, `ls` |
| `aidc network <name> sync` | on a cluster: learn names added to those namespaces since |
| `aidc egress <name> add <host:port>` | let it reach one address your machine can reach. `'*.domain:port'` covers a domain. Also `rm`, `ls`, `clear` |
| `aidc refresh <name>` | fetch the malware lists again now |

What lasts, on Docker:

| Added with | after `restart` | after `upgrade` | after `kill` |
|---|---|---|---|
| `aidc proxy` | no | no | no |
| `aidc network` | yes | no | no |
| `aidc egress` | yes | yes | no |

On a cluster all three last until `kill`. For one that is always there, use the switch on `aidc create` or the setting. More:
[Network access](network.md).

## Keep aidc current

| Command | What it does |
|---|---|
| `aidc update [--check] [--beta] [--version vX.Y.Z]` | update the program itself |
| `aidc rebuild` | build this version's images, with the newest Claude Code. Changes nothing that runs |
| `aidc upgrade <name> [--yes]` | move a session onto this version's images. It asks before it interrupts Claude |
| `aidc upgrade git\|mcp\|broker\|sync` | move one of aidc's own parts. One that is off stays off |
| `aidc upgrade --all [--yes]` | move everything that is behind, on every connection. Lists it and asks first |
| `aidc images prune [--dry-run]` | remove older versions' images that nothing runs |

- `aidc upgrade` keeps the session's own Claude Code, which updates itself.
- A tainted session is not upgraded, and with `--all` the rest go on without it.
- `aidc upgrade` makes the session again from `~/.local/state/aidc/sessions/<name>.yaml`, on Docker. A session made before v1.9.9 may not be
  upgradable after a restart of your machine. Then create it again.
- `aidc images prune` leaves untagged images built by an old aidc, which lack its label `org.aidc.image`. `docker image prune` removes
  those, and every other unused untagged image.
- On a cluster, `aidc images prune` is for an admin, and waits until no build runs. If it says an image is missing a part, run the command
  it names.

More: [Install, update and remove](install.md).

## Git

| Command | What it does |
|---|---|
| `aidc git start` / `stop` | turn your git container on or off. It holds your GitHub login and does the pushing |
| `aidc git login` / `logout` | log it in to GitHub, or out |
| `aidc git status` | is it running and logged in, its mode, and what waits |
| `aidc git log [<lines>]` | what it changed on GitHub, and who asked |
| `aidc git attach` | open its terminal |
| `aidc git requests [<id>]` | what sessions asked for and waits for you |
| `aidc git approve <id>` / `deny <id> [why]` | answer one |
| `aidc git mode` | your mode, and the repos and sessions with their own |
| `aidc git mode <session> rules\|own-branch\|ask\|default` | give one session its own |
| `aidc git push <repo> <branch>` | push a branch yourself |
| `aidc git pr <repo> <branch> [--base B] --title T --body-file F` | push it and open a pull request |
| `aidc git merge <repo> <number>` | merge one, and tidy up |
| `aidc git tidy [<repo>]` | delete merged branches, and list what is left |
| `aidc git protect <repo>` | show GitHub's protections of the default branch, and offer to turn on what is missing |
| `aidc repo add` / `list` / `remove` | the repos it works on: a path on Docker, `owner/name` on a cluster |

More: [Pushes and pull requests](git.md).

## Claude logins

| Command | What it does |
|---|---|
| `aidc claude account add <name>` | log in once, for every new session |
| `aidc claude account list` | your accounts, how much is used, and when each login ends |
| `aidc claude account use <name> [<session>]` | switch every session to it, or one |
| `aidc claude account remove <name>` | log it out and forget it |
| `aidc claude broker start\|stop\|status\|logs` | the container that holds the logins |
| `aidc claude-token setup\|show\|clear` | a one-year token instead. Remote Control does not work with it |

More: [Claude logins and accounts](claude-accounts.md).

## Settings and storage

| Command | What it does |
|---|---|
| `aidc config` | the settings that apply in this folder |
| `aidc config edit` | change this repo's |
| `aidc config global [edit]` | show or change your own. `edit` opens `$EDITOR`, or vim |
| `aidc config <session>` | what a session was created with |
| `aidc storage check [<repo>]` | is every place that holds the repo's content encrypted, here and on your other connections? Changes nothing |
| `aidc storage setup [<folder>]` | use a folder on your encrypted disk for what aidc and Claude keep |
| `aidc storage move` | move what is here already into it |
| `aidc storage setup --cluster` | make the key of your encrypted storage on a cluster |
| `aidc storage unlock` / `lock` | open it, or stop your sessions and close it |
| `aidc storage keys [keep\|forget\|hold\|release\|passphrase\|replace]` | who keeps the key, and change that |

More: [Settings](config.md) and [Encrypted storage](encrypted-storage.md).

## Orchestrators

| Command | What it does |
|---|---|
| `aidc mcp start\|stop\|status` | the server another program drives sessions through |
| `aidc mcp connect\|disconnect <connection>` | let it use another of your machines, or sessions with no container |
| `aidc mcp logs [--follow]` | its log |
| `aidc mcp token show\|rotate` | its token, or a new one |

More: [Drive sessions from another program](orchestrators.md).

## Clusters

| Command | What it does |
|---|---|
| `aidc user use [<name>\|--own]` | work as another aidc user from now on, or as yourself again |
| `aidc user creds <name>` | renew a login to the cluster |
| `aidc sync setup` / `pair` | keep one Claude history on all your machines: prepare this one, then connect it |
| `aidc sync start\|stop\|status\|logs` | the cluster's end of it |
| `aidc sync push-settings` | copy your Claude settings to the cluster, for new sessions |
| `aidc sync prune --older-than <age>` | remove old conversations, on every machine |
| `aidc sync reconcile` | on a Mac: match its history folders with the cluster's |

For an admin of the cluster:

| Command | What it does |
|---|---|
| `aidc k8s check` | can this cluster run sessions, and what is missing? Anyone can run it |
| `aidc k8s setup` | make aidc's namespace and image registry |
| `aidc k8s build [--force] [--only <image>]` | build the images in the cluster |
| `aidc k8s teardown --yes [--dry-run]` | undo `setup`, once no user is left |
| `aidc user add <name> [--encrypted]` | add a person: their own space, disk and login |
| `aidc user creds <name> --for <person>` | give each person who shares a user their own login. `--list`, `--remove` and `--revoke` too |
| `aidc user allow-network <name> <namespace>` | let their sessions reach a namespace. `--remove` takes it back |
| `aidc user move <name>` | move what they have onto encrypted storage |
| `aidc user remove <name>` | remove them and everything made for them |

More: [Run on a cluster](kubernetes.md).

`aidc help` lists the commands and shows the version.

## aidc create

```bash
aidc create my-feature --repo ~/code/some-project
```

A session starts in about 30 seconds, once the images are built. Its name has lowercase letters, digits and dashes, and at most 31 of
them. On a cluster it starts with a letter and does not end with a dash. `git`, `mcp`, `broker` and `sync` are taken.

| Switch | |
|---|---|
| `--repo <path>` | the repo to work on; the folder you are in when left out. On a cluster also `owner/name` or a GitHub address |
| `--workspace <path>` | Docker: a folder around the repo, when it needs the ones beside it |
| `--profile <p>` | the languages in it: `python`, `node`, `go`, `rust` or `multi` (all, the default) |
| `--resume`, `--no-resume` | go on with the last conversation, or start fresh |
| `--conversation <id>` or `latest` | go on with that one of the repo's conversations. Exit Claude there first |
| `--git-name <n> --git-email <e>` | whom it commits as; your own git settings when left out. Give both |
| `--trust-repo-config` | let the repo's own settings file loosen the rules |

**Network.** You can repeat each of these, except `--egress` and `--login`:

| Switch | |
|---|---|
| `--port <yours>:<its>` | open a port on your machine. `--port 3000` is 3000 on both |
| `--dns <ip>` | look names up here instead of Quad9, in the order given |
| `--network <name>` | reach everything on a Docker network, or a namespace of the cluster |
| `--egress-tcp <host:port>` | reach that one address |
| `--egress direct` | Docker: turn the network filter off |
| `--expose <port>` | cluster: serve it as a page on your network |
| `--login` | cluster: put a username and password in front of those pages |

**Size.** CPUs as `2`, `1.5` or `500m`; memory as `8Gi` or `512Mi`:

| Switch | On Docker | On a cluster |
|---|---|---|
| `--cpu` | its share when CPUs are busy | always its own; 2 when left out |
| `--memory` | what Docker tries to leave it when memory is short | always its own; 8Gi when left out |
| `--cpu-limit`, `--memory-limit` | the most it may use; no limit when left out | the most it may use; 16 and 32Gi when left out |
| `--gpu` | one NVIDIA GPU; the machine needs the NVIDIA Container Toolkit | one GPU |

If you give both, the first may not be more than the limit.
