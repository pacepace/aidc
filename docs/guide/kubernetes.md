# Run on a cluster

Sessions run on a Kubernetes cluster with the same commands as on Docker (design:
[docs/design-12-kubernetes.md](../design-12-kubernetes.md)). Every feature works the same on
both wherever the two can; "Docker and Kubernetes" below lists each difference that stays and
why. On a cluster:

- `aidc k8s check`: whether the cluster can run sessions, what is missing, and what the
  credentials in use may and may not do (read-only).
- `aidc k8s setup`: the `<prefix>-system` namespace and a private image registry in it, on the
  session node(s). Pulls go through the node's loopback (no node configuration); only aidc's
  builder pods can push.
- `aidc k8s build [--force] [--only ROLE]`: builds aidc's images in the cluster and pushes them
  there; nothing goes to a public registry. The builder pod is privileged for the length of a
  build (the squid image's base owns files as a UID no user namespace has), takes no
  connections, and is deleted afterwards. Its namespace is the only one aidc labels to allow
  privileged pods. When users have encrypted storage, it also moves the storage pod onto the image it built.
- `aidc k8s teardown --yes [--dry-run]`: undoes `aidc k8s setup`: deletes the `<prefix>-system`
  namespace, the registry and the images on its volume (set to Delete first, so a retaining
  class keeps nothing). Setup makes nothing outside that namespace. Refuses while any user
  namespace (`<prefix>-u-*`) remains; `aidc user remove` each first.
- `aidc user add|creds|remove <name>`: a user's namespace, disk and own credentials; see
  "Admins and users" below.
- `aidc git ...` and `aidc repo ...`: the user's git container, the one thing in the cluster
  that pushes and opens PRs (sessions cannot); see "The git container" above. In a cluster it
  runs in your namespace with its request folder at `/home/<user>/.aidc/git-requests` on your
  disk; its agent runs as its own user (uid 2000, in the sessions' group), unprivileged, with
  no API token, and reaches public addresses and Quad9 DNS only (NetworkPolicy); nothing may
  connect to it. `aidc repo add` clones onto your disk; sessions make group-writable files
  (umask 002), so the git container can tidy their worktrees. `aidc git status` warns when its
  private copies take more than `git.storage_warn` (default 1Gi; `kubernetes.git_storage_warn`
  is still read when that is not set).
- `aidc create <name> --backend kubernetes [--repo REPO] [--profile P] [--cpu N] [--memory Q] [--cpu-limit N]
  [--memory-limit Q] [--resume|--no-resume] [--conversation ID|latest] [--trust-repo-config]`: a session in the cluster, in
  your namespace. `--cpu`/`--memory` are what
  it is guaranteed, the limits what it may use when the node has room (defaults below); a request
  above the configured limit raises the limit with it, and `aidc status` shows the size.
  `--resume`/`--no-resume` and `--trust-repo-config` mean what they do on Docker. Before it makes
  anything, create has a node pull this version's images and stops, saying to run `aidc k8s
  build`, when one is not in the cluster's registry; it warns when `taint_response: freeze` is set
  and your MCP server (which does the freeze) is not running, and says so when your config sets
  `share_plugins` or `share_scratchpad`, which a cluster session cannot use.

  **Working on a repo** is the same command as on Docker:
  ```bash
  aidc create app --repo owner/app   # or --repo <your local copy>, or run it inside one
  aidc attach app
  ```
  Your git agent clones the repo from GitHub onto your cluster disk if it isn't there yet (at
  `/home/<user>/<name>`, or for a local copy at the same path under your home), and the session
  starts in it. Nothing is uploaded from your machine, so push local work first. Every session
  sees your whole disk; one created without a repo starts at the current directory's place on it.
  To carry on in the cluster with the conversation you were having here, exit Claude, push, and
  name it: `aidc create app --conversation latest` in the repo's folder (or a conversation's id).
  It needs `aidc sync`; the session waits until the whole conversation has synced. aidc refuses one
  it knows is open (`aidc sync setup --hooks` is what tells it). It works on Docker too. Without it a new cluster session starts a new conversation.
  A session makes its own worktree and branch in the repo
  (`git -C <repo> worktree add -b <branch> <repo>/<folder> origin/HEAD`). Its commits carry your
  git identity (this machine's `git config user.name` and `user.email`), as on Docker. A top-level
  `backend: kubernetes` in the config makes the cluster the default for `create`, and for `aidc
  git` and `aidc repo` alike (one rule: `--backend`, else that line, else Docker; a
  `kubernetes:` block alone changes nothing).
- `aidc attach | status | logs | kill <name>` find the session where it lives (the cluster is
  asked first when one is configured); `aidc list` shows both backends in one table, each session saying where it runs. `kill` keeps the
  session's audit volume (`<name>-audit-<UTC time>`, named for when it was made, so a later
  session of the same name never writes over it) and your disk, and records the trail's size on
  the claim. Kept audit volumes add up: `aidc audit list` and `aidc audit trim` (see "Kept audit
  trails") remove them with their volume and data, whatever the storage class retains.
- `aidc restart <name>` gives the session a new dev pod on the same image, `aidc upgrade <name>`
  new proxy and dev pods on this aidc version's images (after `aidc k8s build`; the proxy first,
  its state and the taint flag kept; a tainted session is refused), and `aidc refresh <name>`
  re-pulls its malware feeds. The session home and your disk are kept, so Claude resumes its
  conversation (`--continue`).
- **Ports on your machine:** `aidc create ... --port H:C` (repeatable; also the `ports:` config)
  tunnels the session's port C to `localhost:H` here: a local process runs `kubectl
  port-forward` with your own cluster credentials, on 127.0.0.1, and starts it again when it
  drops or the dev pod is replaced (restart, upgrade, a node reboot). `aidc proxy <name>
  add|rm|ls|clear` manages tunnels on this machine; `aidc proxy <name> up` starts the session's
  declared ports on another machine. Logs: `~/.local/state/aidc/tunnels/` (capped at 1 MiB
  plus one older copy, and deleted with the tunnel). `aidc kill` stops them, and `aidc status`
  lists them; a tunnel on another machine stops by itself once the session is gone. A moment
  when the cluster does not answer keeps a working tunnel up.
- **A page on your network:** `--expose <port>` serves the port through the cluster's ingress at
  `<name>-<user>.<domain>` (a further port: `<name>-<port>-<user>.<domain>`), only the ingress
  controller's pods being let in to it. No login unless you add `--login`, which prints a
  generated username and password once (kept in the cluster only as an htpasswd hash) and puts
  it in front of every exposed page: with Traefik (a basicAuth Middleware) or ingress-nginx (its
  auth annotations). With another controller `--login` is refused rather than dropped: add your
  controller's own basic-auth to the session's Ingress (`<name>-expose-<port>`) by hand. The
  domain, the ingress class and the certificate come from `kubernetes.ingress` in your config
  (below), never from aidc; the domain's names must point at the ingress (a wildcard DNS
  record). `aidc kill` removes the pages.
- **TCP egress:** `--egress-tcp HOST:PORT` (and `egress_tcp:`) and `aidc egress <name>
  add|rm|ls|clear` work as on Docker (see "Reaching a database on another network"): one relay
  per host in your namespace, reached by the host's own name, allowed to open only that address
  and those ports, logging every connection to the audit trail. Changes are live: the session
  keeps running.
- **`--gpu`** gives the session one GPU (`nvidia.com/gpu: 1`); without it, none.
- **`--dns IP`** (at most three; IPv4) makes the session's Squid resolve through your servers
  instead of Quad9. Squid still refuses private addresses, so a resolver's internal names are
  refused, not reached: reach an internal service with `--egress-tcp`, whose names this machine
  resolves.
- **`--network <namespace>`** (and `networks:`) and `aidc network <name> add|rm|ls|sync`: the
  session may reach every pod of that namespace on any port, and its Services by name
  (`<svc>.<namespace>`). The names are read at create and on each `add`, `rm`, `sync` and egress
  change: a Service made there later resolves after `aidc network <name> sync` (its pods are
  reachable by address at once). Like Docker's `--network` this widens the sandbox: that traffic does
  not pass Squid. aidc's own namespaces and the cluster's system ones are refused, and that
  namespace's own NetworkPolicies may still refuse. With a user's own credentials (`aidc user
  add`), an admin first lets the user give their sessions that namespace: `aidc user
  allow-network <user> <namespace>` (see "Admins and users").
- `aidc clean-env <name> --backend kubernetes` removes what a session that is no longer running
  left behind (a create or kill that stopped half way), keeping its audit claim.
- A tainted session is frozen by your MCP server in the cluster (its way out cut, see "Taint"
  below), or reported as pending while the server is not running.
- **Claude logins, once for every session.** `aidc claude account add <name>` logs an account in, and
  every new session starts logged in. Open the link it prints, sign in, paste the code back. Your account
  broker holds the logins, in a pod only you have, and sessions never get the long-lived part of one. Add
  more accounts and sessions move between them as each runs low, or pause at a limit you set: see
  "Several Claude accounts" above. Your sessions share one conversation history and memory per repo.
  **Until you add an account** there are two ways, as on Docker: log in inside the session
  (`aidc attach <name>`, then `/login`), or store a one-year token once with `aidc claude-token setup`.
  Each session made after that gets the token, which has no Remote Control. Once a broker runs, new
  sessions use the broker instead.
- **One Claude history per repo, on every machine** (`aidc sync`): a Syncthing pod in your
  namespace keeps folders in step with your own machines, at the LAN or VPN addresses you
  list (`sync.peers`), with no discovery and no relays: `aidc-claude-projects` (every session's
  conversations and memory, your disk's `.claude/projects` and each machine's
  `~/.claude/projects`, both ways) and `aidc-claude-shared` (`CLAUDE.md`, `rules/`, `skills/`,
  `agents/`, `commands/`, `output-styles/`, `hooks/`, `keybindings.json`, `statusline-command.sh`: each machine's `~/.claude`,
  between your machines both ways, and to the cluster, never from it; sessions read them and
  cannot change them, so nothing a session writes reaches what a Claude on your machine loads).
  A third, `aidc-settings`, holds your git settings per repo and goes between your machines only
  (see "The same on all your machines").
  Never synced: credentials, `.claude.json`, live state.
  On each machine, with Syncthing installed and running (aidc does not install it):
  `aidc sync setup --hooks` writes the ignore lists and adds aidc's hooks to your
  `~/.claude/settings.json` (`aidc sync lease-hook`, the conversation lease, so two machines
  never write one conversation at once; on a Mac `aidc sync reconcile --hook`); then
  `aidc sync pair` configures that machine's Syncthing: the folders, the pod and your other
  machines as devices, and LAN/VPN only (one TCP listener; no discovery, relays, NAT traversal,
  usage or crash reports; `--keep-options` leaves Syncthing's own options alone, for one that
  serves other folders too). It prints the machine's device ID: add it under `sync.peers`, the
  same list in each machine's config, then `aidc sync start` (the pod) and `aidc sync pair`
  again on the others. `aidc sync status` says whether each machine is connected. The machines
  sync with each other as well as with the pod, so history keeps moving with the cluster down.
  `aidc sync prune --older-than 30d` removes conversations not written to for that long, with
  their subagent logs and saved tool output (`--logs-only` keeps the transcripts, `--project
  <text>` keeps to matching history folders, `--dry-run` only lists); never memory, never a
  conversation open on some machine; what it removes is removed on every synced machine.
  A machine the cluster reaches at another address than your other machines do (another VPN
  network) gives both: `address` for the machines, `cluster_address` for the pod. The pod's verbs (`start`, `stop`, `status`, `logs`, `push-settings`) are the cluster's alone: `--backend docker` is refused, since a Docker
  session already uses this machine's own history (`share_memory`). `aidc sync push-settings` copies this machine's `settings.json` (the template new
  cluster sessions start from, aidc's own hooks left out) to the
  cluster, one way. The status line's script is synced when it is `~/.claude/statusline-command.sh` (what Claude's `/statusline`
  writes); another file directly under `~/.claude` is copied by the push, and it says when a script cannot get there. A running session keeps its own copy: each one that is not the template
  is listed (saying whether it was changed in the session) and, when you say so, the template
  is written into them, each one's copy kept as `settings.json.aidc-before`; its Claude reads
  it at its next start (`--sessions` without asking, `--no-sessions` to only list). The
  cluster records which machine pushed its template; a push from another machine whose
  settings differ (or over a template pushed before the origin was recorded) asks first, and
  with no terminal pushes nothing: `--replace-template` replaces it without asking. A hook of yours runs in a session as written, so its script must be under
  `~/.claude/hooks/` (synced); one that names another file under a home directory stops the
  push, and `--skip-hooks` pushes without such hooks, naming each. History is kept under the Linux name (`-home-<user>-...`); on a Mac each
  such folder gets a `-Users-<name>-...` alias, so Claude there finds the same transcripts and
  memory; a folder the Mac already has under its own name is merged into the Linux-named one
  (nothing of either is lost: a file that differs is kept beside the other as
  `<name>.sync-conflict-...-aidc`). A cluster session resumes only its own conversation, not one another machine holds,
  and a prompt to a conversation open elsewhere is refused with where it is open. Symlinks inside
  a synced conversation folder are removed when a session starts there (they would point at
  whatever that path is on the receiving machine).

Inside a cluster session the lockdown is the Docker backend's, enforced by NetworkPolicy outside
the pod: the dev pod reaches only its own Squid (plus the relays and namespaces you gave it) and
has no cluster DNS: its one nameserver, in its proxy pod, answers only the names of its relays
and `--network` Services and forwards nothing (Squid resolves everything else), so tools must use
the proxy settings in the environment; Docker runs inside without privileged mode (Sysbox), and
an inner container reaches the internet only when handed `$HTTPS_PROXY`. Image builds are handed it
(`docker build`, `docker buildx build` and `docker compose build`, on both backends).

The cluster needs a runtime that runs Docker inside a pod without privileged mode (Sysbox,
measured with Sysbox 0.7.2 on k3s 1.35) and a storage class whose volumes several pods on one
node can mount at once (each user's repos live on one volume). Everything about the cluster is
configuration, in the global config:

```yaml
kubernetes:
  context: my-cluster            # kubeconfig context (default: kubectl's current one)
  kubeconfig: ~/.kube/config     # optional
  user: alice                    # whose sessions (default: your login name)
  namespace_prefix: aidc         # every namespace aidc makes starts with this
  runtime_class: sysbox-runc     # runs session pods
  storage_class: shared-zfs      # the user's disk (required)
  node_selector: {}              # added to session pods
  tolerations: []                # added to session pods
  session_storage_class: ""      # each session's home and taint-flag volumes, deleted with it
                                 # (default: storage_class); like storage_class, several pods on
                                 # a node must be able to mount one volume (the audit sidecar reads
                                 # the home), and it should delete its volumes when released
  scratch_size: 100Gi            # with encrypted storage of your own: the most each session's
                                 # temporary files and inner Docker take, deleted with its pod
  mcp_state_size: 5Gi            # your MCP server's state and access log (aidc mcp start)
  sync_size: 10Gi                # aidc sync's index of your conversations (aidc sync start)
  api_endpoints: []              # where your MCP server reaches the API server, ["<ipv4>:<port>"]
                                 # (default: your kubeconfig's server, resolved here)
                                 # These two, transcripts_size and claude_config_size grow what is
                                 # there at the next start that uses it, where the class allows;
                                 # nothing is ever shrunk.
  transcripts_size: 10Gi         # the transcript mirror your MCP server reads (on the session
                                 # class; each session sees only its own folder of it)
  claude_config_size: 20Gi       # every session's Claude config dir (on the session class; each
                                 # session sees only its own folder; your account broker writes
                                 # their credentials there)
  git_store_size: 10Gi           # the git container's private copies of GitHub repos (on the
                                 # session class: a cache of GitHub)
  # git_storage_warn, git_mode: the 2.0 betas' keys, still read when the top-level git: block
  # does not set storage_warn or mode (see git: below, now for both backends)
  cpu: 2                         # guaranteed per session; cpu_limit / memory_limit: the ceiling
  memory: 8Gi                    #   (default 16 and 32Gi)
  user_disk_size: 100Gi          # each user's disk
  ingress:                       # pages on your network (aidc create --expose); all yours, none aidc's
    domain: pages.example.org    # the wildcard domain pages live under (<name>-<user>.<domain>)
    class: traefik               # the IngressClass that serves it
    tls_secret: ""               # a TLS Secret in your namespace, or
    cluster_issuer: ""           # a cert-manager ClusterIssuer; neither: the controller's default
                                 # certificate (a wildcard one serves every page)
    controller: ""               # traefik | ingress-nginx | other (default: the IngressClass's
                                 # spec.controller, matched exactly): how a --login is put in
                                 # front. create then opens each page once without the login and
                                 # removes it again unless it answers 401
    controller_namespace: ""     # the controller's pods, the only ones let in to a page (default
    controller_labels: {}        # kube-system + app.kubernetes.io/name=traefik for Traefik, as
                                 # k3s installs it; ingress-nginx + app.kubernetes.io/name=ingress-nginx)
  registry:                      # where aidc keeps the images it builds in the cluster
    port: 5000                   # push: registry.<prefix>-system.svc.cluster.local:<port>
                                 # pull: localhost:<port> (the node, through a loopback-only host port)
    storage_class: ""            # the registry's volume (default: storage_class)
    size: 50Gi
```

With one registry on one node's loopback, only that node pulls: keep sessions on it (the node
selector and the runtime class's own scheduling do).

## Docker and Kubernetes

The same commands, flags and settings work on both backends, with these differences, each for
a reason:

- **Where the session's files come from.** `aidc create --repo` works on both. On Docker the
  session works in your local copy; on the cluster your git agent clones the repo from GitHub
  onto your cluster disk and the session works in that clone, so local work must be pushed first.
  `--workspace` is Docker's only (a cluster session already sees your whole disk);
  `container_only_paths` and `aidc clean-env --project` exist only on Docker, where a host
  folder is shared with a container of another architecture.
- **Egress.** A cluster's NetworkPolicy lockdown is always on: `--egress direct` and the `egress:`
  setting are Docker's. `--network` attaches a Docker bridge on Docker and reaches another
  namespace in a cluster (after `aidc user allow-network`); `--dns` there is IPv4, at most three,
  and applies to the proxy only.
- **Pages and tunnels.** `--expose`, `--login`, `aidc proxy ... up` and `aidc network ... sync`
  are the cluster's ways in; Docker publishes `--port`s.
- **Things only a cluster has.** `aidc user ...` and `aidc k8s ...` (users, the registry, image
  builds), and `aidc sync` (Docker sessions share this machine's Claude history directly,
  `share_memory`). `share_plugins` and `share_scratchpad` bind folders of this machine, so a
  cluster session does not use them, and `aidc create` says so; it installs the plugins your
  settings and the repo's enable itself.
- **Names and persistence.** A cluster session's name starts with a letter and may not be `mcp`;
  a cluster's tunnels and network grants survive `restart` and `upgrade`, Docker's ad-hoc
  forwards and networks do not.
- **The MCP server's settings.** `mcp.bind_address` and `mcp.port` are Docker's; a cluster server
  is reached at its Service, or `mcp.kubernetes.expose`. `audit_dir` is Docker's; a cluster keeps
  trails on claims (`aidc audit list` shows both).
- **Images.** Docker builds a missing image at `aidc create`; a cluster's are built by an admin
  with `aidc k8s build`, and `aidc create` refuses, naming that command, when they are missing.
- **Sessions the MCP server creates in a cluster** get no long-lived Claude token and no git
  identity: the server runs in the cluster and holds neither (both live on your machine). They
  log in through the account broker (`aidc claude`); whom they commit as is `session_create`'s
  `git_name` and `git_email` (`aidc create --git-name N --git-email E` is the same by hand).

## Admins and users

An **admin** (credentials that may make namespaces, such as the cluster's own kubeconfig) runs
`aidc k8s setup`, `aidc k8s build` and, for each person:

```bash
aidc user add alice            # namespace aidc-u-alice, her disk, her credentials, a kubeconfig
aidc user creds alice          # a new kubeconfig (renew; --revoke kills every earlier token)
aidc user allow-network alice shop   # her sessions may be given namespace shop (--network)
aidc user remove alice         # alice and everything made for her: refuses while she has sessions
```

`aidc user add` labels the namespace Pod Security `baseline` (no privileged pods, host paths,
host network or extra capabilities; aidc's sessions, Sysbox included, and git container pass)
and makes a ServiceAccount for the user whose Role may do exactly what aidc's commands do in
that namespace and nothing in any other, a second one for the user's MCP server (sessions
only), and read-only cluster-wide rights for the runtime class, storage class, ingress class,
nodes and volumes, plus setting her own volumes to Delete (`aidc audit trim`; an admission policy
refuses any other volume change). Further admission policies hold what she makes in her
namespace to what aidc makes: Ingresses only at her own page names (`<session>-alice.<domain>`,
the domain the admin's `kubernetes.ingress.domain` when `aidc user add` ran; with none set, no
pages) with aidc's annotations, Services only as ClusterIPs, no ServiceAccount token Secrets,
Traefik Middlewares only as a page's basicAuth login; so a user name ending in `-<another user's
name>` or starting with `<another user's name>-` is refused. The policies need
ValidatingAdmissionPolicy (Kubernetes 1.30 or later): on an older cluster `aidc user add` and
`aidc user creds` refuse, and `aidc k8s check` says so. Her credentials reach no other namespace:
`aidc user allow-network` grants one, for `--network` (listing its Services, nothing else; her
own NetworkPolicies are still hers to write).
It writes her kubeconfig (the cluster's server and CA, a token valid
`user_token_ttl`, default 720h) to `~/.config/aidc/users/alice.kubeconfig` (a 0700 folder; with
`--out`, a folder that exists is left as it is), mode 0600, and
prints the path, never the token (`aidc user creds alice --token` prints only the token, when
you want it). Hand the file over privately. `aidc user remove` sets the user's volumes to
Delete, so her disk and kept audit trails go with their data, and asks for her name first
unless `--yes`.

A **user** puts the file somewhere private and points their config at it:

```yaml
backend: kubernetes
kubernetes:
  kubeconfig: ~/.kube/aidc-alice.kubeconfig
  user: alice
  storage_class: shared-zfs      # and the rest of the cluster's block, as the admin has it
  # user_token_ttl: 720h         # lifetime of the kubeconfig aidc user creds issues
```

With it they run every session, git and repo command and `aidc audit`; `aidc k8s check` says
what their credentials may and may not do (the registry is the admin's, so it shows as a note).
aidc renews it by itself: a cluster command run in the login's last week puts a new one, good for as long again, in the
same file, and says so. One made for a week or less (`--duration`) is not renewed: aidc says once a day when it ends.
`aidc user creds alice` renews it at any time. A login that has ended cannot be renewed, so a machine left unused for a
month needs a new one from an admin: aidc says which file it is and what to run. A user may bring their own kubeconfig instead; the check says what it lacks.

**Working as another user.** One aidc user can be shared, say by the people who look after an
orchestrator that has a user of its own. `--user <name>` on a command makes it about that user's
sessions, repos, git, Claude accounts and MCP server; `aidc user use <name>` keeps the choice for
the commands after it, and `aidc user use --own` goes back. The switch wins over the kept choice, and
the kept choice over `kubernetes.user`. Such a command says `[aidc] as <name>`. It uses
`~/.config/aidc/users/<name>.kubeconfig` when this machine has one, else your own credentials.

```bash
aidc list --user team                  # their sessions
aidc user use team                     # from now on
aidc config global edit                # their settings, kept on the cluster
aidc user use --own
```

**Give each person their own login**, so you can remove one without touching the others. An admin makes
it and hands over the file privately:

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

A shared user's settings (`orchestrator`, `mcp`, `git`, `claude_accounts` and the rest) are kept in
that user's namespace for everyone who works as them, so nobody's own config replaces them. What
belongs to a machine stays in your own config: `backend`, `kubernetes`, `storage`, `sync`, `ports`,
`testament` and `audit_dir`. A session made for another user gets none of your own Claude state or login token, and
`aidc sync` and this machine's own `aidc storage` commands stay about you; `aidc storage unlock`, `lock`,
`keys` and `setup --cluster` are about that user's storage. Docker has no users.

**testament** (optional): when your config names its repo, sessions on both backends come with
testament (a distributed test runner) at its newest release. The repo is private for now, so this is opt-in and uses
your own SSH key: aidc reads the newest `vX.Y.Z` tag with `git ls-remote`, clones that tag
shallowly, builds a wheel with `uv build` (cached in `~/.cache/aidc/testament/<tag>`), and puts
only the wheel into the dev image (whenever it is built: `aidc rebuild`, the first `aidc create`
that has no image yet, `aidc k8s build`, and `--force` there for a new release under the same
version) and into a running session (`aidc upgrade`). The build resolves its build backend under
the same 14-day cooldown as every other dependency, and the cache keeps the newest three
releases. Without the setting, without access or without `uv`, it says so in one
line and the build or upgrade goes on.

```yaml
testament:
  repo: git@github.com:<owner>/<repo>.git   # an ssh URL your key can fetch
```

`aidc k8s check` reads it and checks, without changing anything, that kubectl reaches the
cluster, the runtime class and storage class exist, the cluster has ValidatingAdmissionPolicy
(Kubernetes 1.30 or later; aidc issues no user credentials without it), a ready node can take
session pods, and you
may create pods in your namespace (and, for `setup` and `user add`, namespaces). Needs `kubectl`
and `yq`.
