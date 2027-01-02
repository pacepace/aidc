# Run on a cluster

Your sessions run on a Kubernetes cluster instead of your machine, with the same commands. They keep going when your machine is off, and you
can attach from any of your machines.

```bash
aidc create app --repo owner/app     # cloned from GitHub onto your disk in the cluster
aidc attach app
aidc kill app
```

| You are | Start at |
|---|---|
| joining a cluster that already runs aidc | [Join a cluster](#join-a-cluster) |
| sharing one aidc user with other people | [Work as another user](#work-as-another-user) |
| setting a cluster up, or adding people | [Set up a cluster](#set-up-a-cluster) |
| looking up a setting | [Settings](#settings) |

## Join a cluster

You need `kubectl`, `yq` and `jq`, and two things from the cluster's admin: a login file (a *kubeconfig*) and the cluster's settings.

**1. Save the login file somewhere private, and add the settings** to `~/.config/aidc/config.yaml`:

```yaml
connection: cluster              # new sessions go to the cluster; without this line, to Docker
kubernetes:
  kubeconfig: ~/.kube/aidc-alice.kubeconfig
  user: alice
  storage_class: shared-zfs      # this and the rest of the block: as the admin has it
```

**2. Check it, and log in once to Claude and GitHub:**

```bash
aidc k8s check                   # what works, what is missing, what your login may do; changes nothing
aidc claude account add work     # open the link, sign in, paste the code back
aidc git start                   # your git container: it clones your repos, pushes and opens pull requests
aidc login                       # GitHub, for the git container; shows every other login too
aidc mcp start                   # freezes a session that tries a malware site; also for orchestrators
```

The check notes that you cannot see the image registry. That is normal: it is the admin's.

**3. Start a session,** as above.

More on each: [Claude logins and accounts](claude-accounts.md), [Pushes and pull requests](git.md),
[Drive sessions from another program](orchestrators.md).

**Without a Claude account added,** log in inside each session (`aidc attach <name>`, then `/login`), or store a one-year token once with
`aidc claude-token setup`. Sessions made after that get the token, which has no Remote Control. Once you add an account, new sessions use
that instead.

### Your login to the cluster

It lasts 30 days unless the admin chose otherwise, and **renews itself**: a cluster command run in its last week puts a new one in the same
file and says so.

- **If it has ended, or is not there:** `aidc login`. It gets a new one from another of your machines, or says what to ask the admin for.
  See [Log in](connections.md#log-in).
- `aidc user creds alice` renews it at any time.
- One made for a week or less is not renewed. aidc says once a day when it ends.
- You may use a kubeconfig of your own instead. `aidc k8s check` says what it lacks.

### Cluster or Docker?

`connection: cluster` makes the cluster the default for `create`, `git`, `repo`, `mcp` and `claude`. For one command, add
`--on local` or `--on cluster`. A `kubernetes:` block alone changes nothing.

Commands that name a session find it wherever it runs, and `aidc list` shows every place in one table.

**Another cluster too?** Add it with a name of its own: [Connections](connections.md#add-a-cluster).

## Start a session

```bash
aidc create app --repo owner/app            # a GitHub repo
aidc create app --repo ~/code/app           # the GitHub repo of your local copy
aidc create app                             # the same, run inside that copy
```

- **Push local work first.** The repo is cloned from GitHub; nothing is uploaded from your machine.
- It goes to `/home/<user>/<name>`, or for a local copy to the same path under your home. If it is there already, it is used as it is.
- Every session sees your whole disk. One created without a repo starts at the current folder's place on it.
- Claude makes its own branch and folder in the repo:
  `git -C <repo> worktree add -b <branch> <repo>/<folder> origin/HEAD`.
- Commits carry this machine's `git config user.name` and `user.email`. To change that: `--git-name N --git-email E`, both together.
- If this aidc version's images are not in the cluster, `create` stops and names the command an admin runs.

**Carry on a conversation you started on your machine.** Exit Claude there, push, and in the repo's folder:

```bash
aidc create app --conversation latest       # or a conversation's id
```

This needs [`aidc sync`](#keep-one-claude-history-on-every-machine); the session waits until the whole conversation has arrived. A
conversation still open elsewhere is refused only if you set up the sync hooks. Without `--conversation` a new session starts a new one. The
switch works on Docker too.

### Size

| | Default | What it is |
|---|---|---|
| `--cpu`, `--memory` | `2`, `8Gi` | always yours |
| `--cpu-limit`, `--memory-limit` | `16`, `32Gi` | the most it may use when the machine has room |
| `--gpu` | none | one NVIDIA GPU |

Asking for more than the configured limit raises the limit too. `aidc status` shows the size.

`--profile`, `--resume`, `--no-resume` and `--trust-repo-config` work as on Docker.

## Restart, upgrade and end one

| | What happens |
|---|---|
| `aidc restart <name>` | a fresh container on the same image |
| `aidc upgrade <name>` | moves it to this aidc version's images, once an admin has built them. A tainted session is refused |
| `aidc refresh <name>` | fetches the malware list again now |
| `aidc kill <name>` | removes it. Your disk and the record of the session are kept |
| `aidc clean-env <name> --on cluster` | removes what a `create` or `kill` that stopped halfway left. The record is kept |

After a restart or upgrade Claude resumes its conversation. **The images and volumes of the session's own Docker are deleted**, so copy a
database kept in one to your disk first.

Each killed session's record stays on a volume of its own, `<name>-audit-<UTC time>`, with its size noted on it. They add up:
see [Kept audit trails](sessions.md#kept-audit-trails) for removing them.

**A tainted session** (one that asked for a known malware site) is frozen by your MCP server: every way out of it is cut. While that server
is not running, the freeze is reported as pending. `aidc create` warns you about this. See [Network access](network.md).

## Reach what runs in a session

### On your own machine

```bash
aidc create app --port 3000 --port 8080:80   # localhost:3000, and localhost:8080 to the session's port 80
aidc proxy app add 5173                      # a running session; also rm, ls, clear
aidc proxy app up                            # the --port ones, on another of your machines
```

Each is a tunnel through your own cluster login, open to this machine only. It comes back by itself after a dropped connection, a restart or
an upgrade, and ends with `aidc kill`. `aidc status` lists them. Logs are in `~/.local/state/aidc/tunnels/`, at most about 2 MiB for each,
and go with the tunnel. The `ports:` setting works too.

### As a page on your network

```bash
aidc create app --expose 3000                # https://app-alice.<domain>
aidc create app --expose 3000 --login        # with a generated username and password
```

- **Without `--login` anyone on your network can open it.**
- The username and password are shown once. They cover every page of the session.
- A second `--expose` is served at `<name>-<port>-<user>.<domain>`.
- The admin has to have set up a domain: see [Pages](#pages).
- `--login` needs `openssl` and `curl` on your machine, and Traefik or ingress-nginx in the cluster. aidc then opens each page without the
  login, and removes the pages if they are not refused.
- With another ingress controller `--login` is refused. Add its own login by hand to the session's Ingress, `<name>-expose-<port>`.
- `aidc kill` removes the pages.

## Let a session reach more

A session reaches the internet only through its own filtering proxy, and nothing else in the cluster or on your network. That is always on.

| To reach | Use | |
|---|---|---|
| one database or server | `--egress-tcp HOST:PORT`, or `aidc egress <name> add` | only that address and port; each connection is recorded |
| everything in another namespace | `--network <namespace>`, or `aidc network <name> add` | every port there, past the filter |
| names through your own DNS | `--dns IP`, up to three, IPv4 | used by the proxy in place of Quad9 |

- **`--egress-tcp`** is the narrowest. Use the host's own name inside the session. Changes apply while it runs. The `egress_tcp:` setting
  works too.
- **`--network` widens the sandbox:** that traffic is not filtered. An admin first allows it
  (`aidc user allow-network <user> <namespace>`). Services there answer to `<service>.<namespace>`. For one made later, run
  `aidc network <name> sync`; its pods can be reached by address at once. aidc's own namespaces, `default` and the system ones are refused,
  and the other namespace's own rules may still refuse you. The `networks:` setting works too.
- **`--dns` does not open private addresses:** the proxy still refuses them. For an internal service use `--egress-tcp`, whose name your
  machine looks up.

Inside a session, tools must use the proxy settings in the environment; other names do not resolve. `docker build`, `docker buildx build`
and `docker compose build` get them by themselves. A container you run gets to the internet only if you hand it `$HTTPS_PROXY`.

More in [Network access](network.md).

## Keep one Claude history on every machine

`aidc sync` keeps your Claude conversations and memory the same in the cluster and on each of your machines. It uses
[Syncthing](https://syncthing.net), over your own network or VPN only. The machines also sync with each other, so it goes on with the
cluster down.

| What | Goes |
|---|---|
| conversations and memory | every way |
| from `~/.claude`: `CLAUDE.md`, `rules/`, `skills/`, `agents/`, `commands/`, `output-styles/`, `hooks/`, `keybindings.json`, `statusline-command.sh` | between your machines, and to the cluster. Never back: sessions can read them, not change them |
| your connections, your git settings per repo, and your messaging service's address | between your machines only. See [Connections](connections.md), [Pushes and pull requests](git.md) and [Messages](messages.md) |
| logins, `.claude.json`, live state | never |

### Set it up

On each machine, with Syncthing installed and running (aidc does not install it):

```bash
aidc sync setup --hooks          # what to sync, and the hooks that stop two machines writing one conversation
aidc sync pair                   # sets up this machine's Syncthing, and prints its device ID
```

List every machine in the config, the same list on each:

```yaml
sync:
  peers:
    - {name: laptop, device_id: ABCDEFG-..., address: 192.168.1.20}   # a LAN or VPN address; port 22000 unless given
```

Then `aidc sync start` once for the cluster, and `aidc sync pair` again on every machine. `aidc sync status` says whether each is connected.

- `pair` turns off Syncthing's discovery, relays, NAT traversal, and usage and crash reports. If your Syncthing serves other folders too,
  `--keep-options` leaves its options alone.
- If the cluster reaches a machine at another address than your other machines do, add `cluster_address:` to its entry.
- A public address is refused.
- A prompt to a conversation that is open elsewhere is refused, and says where. Two machines that start the same one within seconds are not
  caught.
- A cluster session resumes only its own conversation, unless you name one with `--conversation`.
- Links (symlinks) inside a conversation's folder are removed when a session starts there.
- `aidc sync start`, `stop`, `status`, `logs` and `push-settings` are about the cluster. Docker sessions use this machine's history
  directly.

**On a Mac,** history folders are kept under their Linux name (`-home-<user>-...`), with a link under the Mac's own. A folder the Mac
already had is merged in. Nothing is lost: a file that differs is kept beside the other as `<name>.sync-conflict-...-aidc`. The hooks keep
this up to date; `aidc sync reconcile` does it by hand.

### Send your Claude settings to the cluster

```bash
aidc sync push-settings
```

New cluster sessions start from this machine's `settings.json`. It goes one way, to the cluster.

- **Running sessions keep their own copy.** They are listed, with whether each was changed, and you are asked whether to replace them. The
  old one is kept as `settings.json.aidc-before`, and Claude reads the new one when it next starts. `--sessions` replaces without asking;
  `--no-sessions` only lists.
- **Your hooks must be in `~/.claude/hooks/`,** which is synced. One that uses another file in your home stops the push. `--skip-hooks`
  pushes without those, and names each.
- **Your status line script** is synced when it is `~/.claude/statusline-command.sh`, as Claude's `/statusline` names it. Another file
  directly in `~/.claude` is copied. aidc says when a script cannot get there.
- **If another machine pushed different settings,** you are asked first. With no terminal, nothing is pushed. `--replace-template` replaces
  them without asking.

### Remove old conversations

```bash
aidc sync prune --older-than 30d --dry-run   # drop --dry-run to remove them
```

It removes conversations not written to for that long, **on every synced machine**, with their subagent logs and saved tool output. It lists
them and asks first. Memory stays, and so does a conversation open anywhere. `--logs-only` keeps the conversations themselves;
`--project <text>` limits it to matching folders.

## Work as another user

One aidc user can be shared, say by the people who look after an orchestrator. Add `--user` to a command to work on that user's sessions,
repos, git, Claude accounts and MCP server:

```bash
aidc list --user team                  # one command
aidc user use team                     # every command from now on; each says "[aidc] as team"
aidc user use --own                    # back to your own
```

`--user` wins over `aidc user use`, which wins over `kubernetes.user` in your config.

aidc uses `~/.config/aidc/users/team.kubeconfig` if this machine has it, else your own login. You need the `kubernetes:` block in your
config too. **Leave `user` in it as a name of your own, not `team`.**

**The shared user's settings are kept on the cluster,** for everyone who works as them:

```bash
aidc config global edit --user team
```

- There: `orchestrator`, `mcp`, `git`, `claude_accounts` and the rest.
- In your own config, as each belongs to a machine: `connection`, `kubernetes`, `storage`, `sync`, `ports`, `testament` and `audit_dir`.
- The shared settings refuse one that names a file, and text with a quote, a line break, a backslash, a backtick or a dollar sign.
- After a change, start what uses it again: `aidc mcp start`, `aidc git start` or `aidc claude broker start`, with `--user team`.

**What stays yours:** a session made for another user gets none of your Claude state or login token. `aidc sync` and this machine's
`aidc storage` commands are always about you; `aidc storage unlock`, `lock`, `keys` and `setup --cluster` are about the user you work as.
Docker has no users.

### Give each person their own login

Then you can remove one without touching the others. An admin makes it, and hands over the file privately:

```bash
aidc user creds team --for ann              # writes ~/.config/aidc/users/team.ann.kubeconfig
aidc user creds team --list                 # who has one
aidc user creds team --for ann --remove     # hers stops at once; everyone else's still works
```

- Ann saves the file as `~/.config/aidc/users/team.kubeconfig` and renews it with `aidc user creds team`.
- She can do everything the team's own login can, approving git requests included.
- She cannot make or renew anyone else's.

**Removing someone you no longer trust?** They may have copied what they could read. Also replace:

- the MCP server's token: `aidc mcp token rotate --user team`
- the team's own login: `aidc user creds team --revoke`
- the GitHub and Claude logins the team uses

## Set up a cluster

For an admin: someone whose cluster login may make namespaces.

**The cluster needs:**

- Kubernetes 1.30 or later. aidc gives out no user logins on an older one.
- [Sysbox](https://github.com/nestybox/sysbox) or another runtime that runs Docker in a pod without privileged mode. Tested with Sysbox
  0.7.2 on k3s 1.35.
- A storage class whose volumes several pods on one node can use at once.

Put the cluster's details in your config ([Settings](#settings); only `storage_class` has no default), then:

```bash
aidc k8s check                   # what is missing; changes nothing
aidc k8s setup                   # a namespace for aidc, with a private image registry in it
aidc k8s build                   # builds aidc's images there; nothing goes to a public registry
aidc user add alice              # then hand over her login file
```

`setup` and `user add` are safe to run again. If you want [pages](#pages), set the domain before you add people.

**After each aidc update,** run `aidc k8s build` again. `--force` rebuilds images this version already has, for a newer Claude Code;
`--only <image>` builds one. People then move their sessions with `aidc upgrade --all`.

- The pod that builds images is privileged. It takes no connections and is deleted when the build ends.
- Only one machine in the cluster holds the registry, so sessions have to run on that one. The node settings see to it.

**To undo it,** remove every user, then `aidc k8s teardown --yes`. It deletes the namespace, the registry and the images, whatever the
storage class would keep. `--dry-run` shows what would go. It refuses while any user is left.

## Add and remove people

```bash
aidc user add alice                  # her namespace, disk and login
aidc user creds alice                # a new login file
aidc user creds alice --revoke       # the same, and every earlier one stops working
aidc user allow-network alice shop   # her sessions may be given the namespace shop
aidc user allow-network alice        # which ones she has; --remove after a name takes it back
aidc user remove alice               # her and everything made for her
```

**The login file** is `~/.config/aidc/users/alice.kubeconfig`, or where `--out FILE` says. Hand it over privately. It is valid for
`user_token_ttl` (default `720h`), or `--duration`. aidc prints where it is, never what is in it; `aidc user creds alice --token` prints
only the token.

**What she can do:** everything aidc does, in her own namespace, and nothing in anyone else's. She cannot run privileged pods, use the
machine's files or network, or open her services to the outside other than as pages under her own name. She can read a few cluster-wide
facts: runtime, storage and ingress classes, machines and volumes.

**Names:** lowercase letters, digits and dashes. A name that starts with `<another user>-` or ends with `-<another user>` is refused, as
their page names could clash.

**Removing her** deletes her disk and kept audit records too, whatever the storage class would keep. It refuses while she has sessions, and
asks you to type her name unless you pass `--yes`.

To give her storage under a key only she has, see [Encrypted storage](encrypted-storage.md).

### Keep your own login and the admin's apart

If you are the admin and also work on the cluster, name both. A mistake in an everyday command then cannot reach past your own area.

```yaml
kubernetes:
  kubeconfig: ~/.config/aidc/users/alice.kubeconfig   # your own, from aidc user creds alice
  admin_kubeconfig: ~/.kube/admin                     # the admin's; or admin_context, to name a context
```

- **These use the admin's, and say so:** `aidc k8s setup`, `build` and `teardown`; `aidc rebuild` and `aidc images prune` on the cluster;
  `aidc user add`, `creds`, `move`, `remove` and `allow-network`. Nothing else does, except that `aidc k8s check` asks what it may do.
- If your own login has ended, `aidc login` makes a new one with the admin's.
- Keep the admin's file outside `~/.config/aidc`: an MCP server on Docker can read that folder.
- This guards against mistakes. A program running as you can still read both files.

## Settings

In `~/.config/aidc/config.yaml`. Only `storage_class` is required; the rest show their defaults unless marked.

```yaml
kubernetes:
  # The cluster, and who you are
  context: my-cluster            # example; default: kubectl's current one
  kubeconfig: ~/.kube/config     # default: kubectl's own choice
  admin_kubeconfig: ~/.kube/admin  # optional: the admin's login, for admin commands only
  user: alice                    # example; whose sessions; default: your login name
  namespace_prefix: aidc         # every namespace aidc makes starts with this
  user_token_ttl: 720h           # how long a login from aidc user add or creds lasts

  # Where sessions run
  runtime_class: sysbox-runc     # what runs them
  node_selector: {}              # which machines
  tolerations: []
  cpu: 2                         # always theirs
  memory: 8Gi
  cpu_limit: 16                  # the most they may use
  memory_limit: 32Gi

  # Storage classes: several pods on one machine must be able to use one volume
  storage_class: shared-zfs      # REQUIRED, example; each user's disk
  session_storage_class: ""      # what goes when a session does; default: storage_class. One that deletes its volumes is best

  # Sizes
  user_disk_size: 100Gi          # each user's disk
  home_size: 50Gi                # each session's home
  scratch_size: 100Gi            # with your own encrypted storage: a session's temporary files and its own Docker, at most
  claude_config_size: 20Gi       # every session's Claude folder
  transcripts_size: 10Gi         # the copies of conversations your MCP server reads
  mcp_state_size: 5Gi            # your MCP server's state and access log
  sync_size: 10Gi                # the index aidc sync keeps
  git_store_size: 10Gi           # the git container's private copies of your repos

  api_endpoints: []              # where your MCP server reaches the cluster's API, ["<ipv4>:<port>"]
                                 # default: the server in your kubeconfig. Set it when that is this machine (127.0.0.1) or IPv6

  registry:                      # aidc's own images
    port: 5000
    size: 50Gi
    storage_class: ""            # default: storage_class
    push: ""                     # default: registry.<prefix>-system.svc.cluster.local:<port>
    pull: ""                     # default: localhost:<port>, on the machine the session runs on
```

- Raising `claude_config_size`, `transcripts_size`, `mcp_state_size` or `sync_size` grows what is there at the next start that uses it, if
  the storage class allows. Nothing is ever shrunk.
- Two old settings, `git_mode` and `git_storage_warn`, are still read when the top-level `git:` block does not set `mode` or `storage_warn`.

### Pages

For `aidc create --expose`. The domain's names must lead to the cluster's ingress, with a wildcard DNS record.

```yaml
kubernetes:
  ingress:
    domain: pages.example.org    # required; pages are at <name>-<user>.<domain>
    class: traefik               # required; the IngressClass that serves it
    tls_secret: ""               # a TLS Secret in your namespace, or
    cluster_issuer: ""           # a cert-manager ClusterIssuer; with neither, the controller's own certificate
    controller: ""               # traefik, ingress-nginx or other; default: what the class says
    controller_namespace: ""     # where the controller's pods are, the only ones let in to a page
    controller_labels: {}        # and their labels
```

- For Traefik the last two default to `kube-system` and `app.kubernetes.io/name: traefik`, as k3s installs it. For ingress-nginx, to
  `ingress-nginx` and `app.kubernetes.io/name: ingress-nginx`. For any other controller, set both.
- People can make pages only under the domain the admin had set when `aidc user add` ran. After setting or changing it, run that again for
  each.

## Docker and Kubernetes

Commands, switches and settings are the same on both, except:

| | Docker | Cluster |
|---|---|---|
| The repo | your local copy | a clone from GitHub: push first |
| `--workspace` | yes | no: a session sees your whole disk |
| `container_only_paths`, `aidc clean-env --project` | yes | no: nothing is shared with your machine |
| The network filter | `--egress direct` or `egress:` turns it off | always on |
| `--network` | joins a Docker network | reaches a namespace, once an admin allows it |
| `--dns` | for the whole session | three at most, IPv4, for the proxy |
| `--port` | published | a tunnel |
| Ports and networks added later | ports are lost on `restart` and `upgrade`, networks on `upgrade` | survive both |
| `--expose`, `--login`, `aidc proxy ... up`, `aidc network ... sync` | no | yes |
| `aidc user`, `aidc k8s`, the cluster side of `aidc sync` | no | yes |
| `share_plugins`, `share_scratchpad` | share folders of your machine | not used; `create` says so if you set them. Plugins your settings or the repo turn on are installed |
| Session names | may start with a digit | start with a letter |
| `mcp.bind_address`, `mcp.port` | yes | no: see `mcp.kubernetes.expose` in [Settings](config.md) |
| Audit records | in `audit_dir` | on volumes. `aidc audit list` shows both |
| Missing images | built by `aidc create` | built by an admin with `aidc k8s build` |

**Sessions your MCP server creates in a cluster** get no long-lived Claude token and no git name, since both are on your machine. Add a
Claude account (`aidc claude account add`), and have the orchestrator pass `git_name` and `git_email` to `session_create`.

## testament in every session

Optional, on Docker and on a cluster. testament is a distributed test runner whose repo is private for now. If you have access, name it, and
sessions come with its newest release (the highest `vX.Y.Z` tag):

```yaml
testament:
  repo: git@github.com:<owner>/<repo>.git   # an ssh address your key can fetch
```

- Your machine builds it, with your ssh key and `uv`. Only the built package goes into a session.
- It goes into the image when that is built (`aidc rebuild`, `aidc k8s build`, or the first `aidc create`), and into a running session with
  `aidc upgrade`. For a new release under the same aidc version: `aidc k8s build --force`.
- What it needs to build is held to the same 14-day wait as other packages. The newest three releases are kept in
  `~/.cache/aidc/testament`.
- Without access or `uv`, aidc says so in one line and goes on without it.

The design, and the reasons behind it: [Design 12](../design-12-kubernetes.md).
