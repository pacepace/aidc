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

## Add another machine

aidc runs on that machine's own Docker, and you work with it from here. You need aidc installed on both, and ssh.

```bash
aidc connection add mac remote --ssh you@mac.example
aidc create demo --on mac       # in the same folder as this one, there
aidc attach demo
```

`--ssh` takes what you give `ssh`: a name, an address, `user@host`, or a name from your `~/.ssh/config` (a port goes there too).

- **If ssh asks for a password,** run the command in a terminal. aidc puts this machine's ssh key there, and asks for the password once.
  `aidc login mac` does the same later.
- **The folder** is the same one there: `~/src/app` here is `~/src/app` there, whatever your home folder is called. If it is missing, aidc
  says so and makes nothing. It copies no files.
- **The aidc there runs it:** its version, its config, its git container, its Claude accounts. aidc is found there even if only your login
  shell knows where it is, as with Homebrew.
- **It answers for its own Docker only.** What its own connections are is not asked.
- `attach` and logins get a terminal there. Every other command gets none, never asks for an ssh password, and gives up after a few
  seconds if the machine is off. If ssh cannot connect, the exit code is 255. Otherwise it is the command's own.
- `aidc update --on mac` updates the aidc there. One too old to be used from here says so.

## With no container

**Claude runs as you, and nothing aidc does to contain it applies.** Use it for a repo and a task you would give Claude Code in your own
terminal. What you get is the session: it goes on when you leave, you open it from anywhere, and a program can give it prompts.

```bash
aidc connection add desk tmux                            # this machine
aidc connection add lap tmux --ssh you@lap.example       # another one

aidc create demo --on desk      # in the folder you are in, or --repo PATH
aidc attach demo                # --share, --watch and --take-over as anywhere
aidc send demo "run the tests and fix what fails"
aidc logs demo                  # what is in Claude's window
aidc kill demo
```

You need tmux and Claude Code on that machine, and for another one aidc and ssh too.

| | In a container | With none |
|---|---|---|
| Files | the repo you gave it | everything you can read and change |
| Network | a filter, and a mark when it reaches a malware site | no filter, never marked |
| Pushes | by the git container, by your rules | with your own logins |
| Record | web requests, commands, the conversation | none. Claude's own history is in `~/.claude`. If you let [aidc's server](orchestrators.md#your-other-machines-and-sessions-with-no-container) in, it has a copy until the session ends |
| Claude asks before it acts | no | yes |
| Claude's login and settings | the session's own copies | yours, used as they are and never changed |
| Encrypted storage | checked, and made if you ask | not checked. A repo with `require_encryption` is refused if your disk is not shown to be encrypted |

- **It is never the default.** Say `--on desk` to make one. Once made, its name is enough.
- **`aidc list` marks it** `(no container)`, and `aidc create` and `aidc status <name>` say what it does without.
- **A command about something only a container has is refused:** `proxy`, `network`, `egress`, `git`, `audit` and so on, and every switch of
  `aidc create` but `--repo`.
- **Claude's permission questions are on,** even if your own settings turn them off. What your settings allow by name stays allowed.
- **Your own tmux is left alone.** Each session has a tmux of its own, without your `~/.tmux.conf`. Window 0 is Claude, window 1 a shell.
- **A restart of the machine ends it.** Create it again, and type `/resume` in Claude to go on with the conversation.

### Prompts from a program

`aidc send <name> <prompt>`, or `aidc send <name> -` to read it from stdin, types a prompt into Claude and submits it.

- It goes in only when Claude is waiting for one. If Claude is working, is asking you something, or somebody has typed and not sent, nothing
  is typed, aidc says why, and the exit code is 3. Try again later.
- **On a Mac you reach over ssh, Claude may be "not logged in"** though you are logged in there: macOS keeps that login from a program
  started over ssh. Open the session with `aidc attach <name>` and type `/login`.
- `aidc status <name>` says whether Claude is working. `aidc logs <name>` shows the answer.
- A prompt is one line to Claude: new lines become spaces. One that starts with `!` is refused, because Claude would run it without asking.
- Only a person can answer Claude's questions, with `aidc attach`.

An orchestrator gives them prompts through [aidc's server](orchestrators.md#your-other-machines-and-sessions-with-no-container), once you
turn that on with `aidc mcp connect desk`. Its prompts wait their turn when Claude is busy.

## The same list on all your machines

If your machines are [paired with `aidc sync`](kubernetes.md#keep-one-claude-history-on-every-machine), a connection you add on one is on all of them.

- **Shared:** its name, type and address, and for a cluster your user name there and its storage classes, in `~/.config/aidc/synced/`.
- **A machine has one name everywhere.** On the Mac itself `mac` is its own Docker, with no ssh.
- **Another address from one machine only:** `aidc connection add mac remote --ssh <address>` again, on that one.
- **Never shared:** your login. On each other machine, `aidc login lab` makes one. `aidc connection list` says which still need it.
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

## Everything at once

With no `--on`, these are about every connection, all asked at the same time:

| Command | |
|---|---|
| `aidc list`, `aidc status` | every session, with its connection, and what runs an older version |
| `aidc upgrade --all` | moves everything that is behind, after listing it and asking |
| `aidc audit list`, `aidc audit trim` | the records kept |
| `aidc storage check` | whether what holds your repos is encrypted |

- **One that is away or slow does not hold up the rest.** Each has a time limit: 30 seconds for a list, 60 for records and disks, 12 for
  finding a session. What did not answer is named, with its reason, and the exit code is 1.
- **Once a session is found,** the other connections get 3 more seconds. aidc says which did not answer.
- `aidc audit trim` removes nothing when a connection did not answer. Use `--on <name>` to trim one.
- `aidc upgrade --all` moves another machine's sessions onto the aidc version installed there. `aidc status` says when that is not the
  version you have here; `aidc update --on <name>` changes it.

## Log in

```bash
aidc login                      # everything: what is logged in, and what is not, one after the other
aidc login lab                  # one connection
aidc login --check              # only say it
```

| Login | How you get it |
|---|---|
| a cluster | aidc asks your other machines over ssh, and one that is logged in makes a new login for this one. If none can, aidc says what the cluster's admin runs, and where the file goes |
| another machine | aidc puts this machine's ssh key there, and asks for your password there once. Then it does what that machine itself needs: its GitHub and Claude logins |
| GitHub, for the git container | a code you approve in your browser |
| a Claude account whose login ended | in your browser |
| [messages](messages.md#sign-in), when a service is set | a one-time code. Another machine over ssh gets one from this one |

- **Your other machines** are the ones you added, and the ones under [`sync.peers`](config.md#your-other-machines). `ssh <address>` must work from here without a password.
- **With the cluster admin's login on this machine,** `aidc login` uses it, and asks nobody.
- A login is never printed. Of what another machine sends, aidc takes the address, the certificate and the token, and nothing else.
- **When a command finds a cluster login missing or ended,** it offers to log in, then goes on. A script gets the line
  `aidc login <name>` instead, and the command fails.

## Remove one

```bash
aidc connection remove lab
```

aidc forgets it. Its sessions go on running, and your login file stays. If aidc's server uses it, aidc says to run
`aidc mcp disconnect lab` first.

## If you used `--backend`

| Before | Now |
|---|---|
| `--backend docker` | `--on local` |
| `--backend kubernetes` | `--on cluster` |
| `backend: kubernetes` in the config | `aidc connection use cluster` |
| `backend: docker` in the config | `aidc connection use local` |

Your `kubernetes:` block works as it is.
