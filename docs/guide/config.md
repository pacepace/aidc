# Settings

You need no settings to start. To change one:

```bash
aidc config global edit      # your own settings, for every session; made from a template the first time
aidc config edit             # this repo's, in the folder you are in
aidc config                  # what applies here, and what was set aside
aidc config <session>        # what a session was created with
```

A session keeps the settings it was created with. To give it others, create it again.

## Where they are, and which wins

All are YAML. Later ones win over earlier ones:

| File | For |
|---|---|
| `~/.config/aidc/config.yaml` | you, everywhere |
| `<workspace>/.aidc/config.yaml` | sessions made with `--workspace` |
| `<repo>/.aidc/config.yaml` | sessions on that repo |
| a switch on `aidc create` | that session |

Lists are added together, not replaced. A switch adds to its list too, except `--dns`, which replaces `dns_servers`.

**A repo's or workspace's file can make a session stricter, never looser.** A session can write those files, so it could otherwise give
the next one more than you allowed. From them, aidc takes:

- `profile`, `claude_mode`, `claude_resume`, `state_actor_tlds`, `blocklist_additions` and `container_only_paths`
- these, only when they make it stricter: `require_encryption: true`, `egress: proxied`, `tld_taints: true`, `share_…: false`, or a
  stricter `taint_response`

These they may not set: `ports`, `networks`, `egress_tcp`, `dns_servers`, `egress: direct`, `audit_dir`, `notify_webhook`,
`share_…: true`, or a softer `taint_response`. `aidc create` lists any it finds, and leaves them out. To use one, put it in your own file.
Or, if you wrote the repo's file yourself, create the session with `--trust-repo-config`.

Everything else, such as `connection`, `kubernetes`, `git`, `mcp` and `claude_accounts`, is read from your own file only.

In a session's settings, a value with a quote, a line break, a backslash, a backtick or a dollar sign in it stops the command, which names
the file and the setting.

## Where sessions run

| Setting | Default | |
|---|---|---|
| `connection` | `local` | where new sessions go, and which git container, MCP server and Claude accounts a command means: the name of a [connection](connections.md). `aidc connection use <name>` writes it |
| `kubernetes` | none | your cluster, as the connection named `cluster`. Only `storage_class` is required. All of it: [Run on a cluster](kubernetes.md#settings) |

`--on` on a command wins over `connection`. A `kubernetes:` block alone does not make the cluster the default.

`backend`, from before, is not read any more. A config that has it still works for commands that say where with `--on`; the others tell
you what to run.

## The session

| Setting | Default | |
|---|---|---|
| `profile` | `multi` | the languages in it: `python`, `node`, `go`, `rust`, or `multi` for all |
| `claude_mode` | `yolo` | how Claude asks for permission (below) |
| `claude_resume` | `true` | Claude goes on with the last conversation |
| `share_memory` | `true` | share this project's Claude conversations and memory with your machine |
| `share_scratchpad` | `true` | share Claude's working files for the project, in `/tmp/claude-<your user id>/`. Docker only |
| `share_plugins` | `true` | give it your Claude plugins, read-only. Docker only |
| `container_only_paths` | none | folders the session gets its own copy of, such as `.venv`. Docker only. See [Keep build folders apart](sessions.md#keep-build-folders-apart) |

`claude_mode` is one of:

| | |
|---|---|
| `yolo` | never asks |
| `safe` or `default` | asks as Claude normally does |
| `acceptEdits`, `auto`, `bypassPermissions`, `dontAsk`, `plan` | Claude's own modes of those names |

With any but `yolo`, Claude stops at a question when it needs permission, and waits for you or an orchestrator.

## The network

What each of these opens, and when to use it, is in [Network access](network.md).

| Setting | Default | |
|---|---|---|
| `ports` | none | ports to open on your machine: `3000`, or `"8080:80"` for your 8080 to its 80 |
| `dns_servers` | Quad9 | use these instead, in this order. On a cluster, at most three and IPv4 |
| `networks` | none | Docker networks to join, or on a cluster namespaces to reach. **Everything on them is in reach, unfiltered** |
| `egress_tcp` | none | single addresses it may reach, as `host:port` |
| `egress` | `proxied` | `direct` turns the network filter off. Docker only; on a cluster it is always on |
| `docker_network_pool` | `172.29.0.0/16` | the addresses aidc's Docker networks use, a `/8` to a `/24`. Change it if your own networks use these. Your own file only |

## Malware and blocked sites

| Setting | Default | |
|---|---|---|
| `taint_response` | `freeze` | when a session asks for a known malware site: `freeze` stops it and tells you; `notify` only tells you. `log` does the same as `notify` today |
| `notify_webhook` | none | a web address called when a session is tainted |
| `tld_taints` | `false` | `true`: asking for a blocked country's domain taints the session too |
| `state_actor_tlds` | `.ru` `.cn` `.by` `.ir` `.kp` | domain endings to block. Yours are added to these |
| `blocklist_additions` | none | more domains to block |

## Records and encryption

| Setting | Default | |
|---|---|---|
| `audit_dir` | `~/aidc-audit` | where session records are kept. Docker only; a cluster keeps them itself |
| `require_encryption` | `false` | `true`: refuse a repo that would touch a disk not known to be encrypted. Any one file can turn it on, and none can turn it off |
| `storage.encrypted_dir` | none | a folder on an encrypted disk for what aidc and Claude keep. Let `aidc storage setup <folder>` set it, as it also prepares the folder |

See [Encrypted storage](encrypted-storage.md).

## Git

Run `aidc git start` after changing these. See [Pushes and pull requests](git.md).

| Setting | Default | |
|---|---|---|
| `git.mode` | `ask` | what a session may push: `ask` (you approve each), `own-branch` (its own branches go at once) or `rules` (fixed rules decide) |
| `git.repo_modes` | none | a mode for one repo: `{owner/name: own-branch}` |
| `git.admin_merge` | none | repos where a merge you approve goes past the branch's protection |
| `git.orchestrator_approve` | `true` | `false`: only a person can approve |
| `git.storage_warn` | `1Gi` | `aidc git status` warns when the git container's copies take more |

With `aidc sync`, `repo_modes` and `admin_merge` come from `~/.config/aidc/synced/git.yaml` instead, the same on all your machines. On a
cluster, `kubernetes.git_mode` and `kubernetes.git_storage_warn` from the 2.0 betas still work when `git.mode` and `git.storage_warn` are
not set.

## Claude accounts

Run `aidc claude broker start` after changing these. See [Claude logins and accounts](claude-accounts.md).

| Setting | Default | |
|---|---|---|
| `claude_accounts` | by name | the order your accounts are used in. Any you leave out come after |
| … `name` | | the name you gave `aidc claude account add` |
| … `switch_at` | `90` | move to the next account at this percentage of its week |
| … `stop_at` | none | never use more than this percentage, 1 to 100 |
| `claude_account_switch` | `auto` | `wait`: move only when you run `aidc claude account use <name>` |
| `claude_broker_subnet` | `172.29.254.0/24` | the addresses its Docker network uses, a `/8` to a `/30`. One that overlaps another network is refused. Docker only |

## Your other machines

For `aidc sync`, and for [`aidc login`](connections.md#log-in), which asks them over ssh at `address`. Put the same list on each machine. See [Run on a cluster](kubernetes.md).

| Setting | Default | |
|---|---|---|
| `sync.peers` | none | your machines |
| … `name`, `device_id` | | a name, and the ID `aidc sync pair` prints |
| … `address` | | its address on your LAN or VPN. A public one is refused |
| … `port` | `22000` | |
| … `cluster_address` | `address` | when the cluster reaches it at another address |

## Orchestrator

See [Drive sessions from another program](orchestrators.md).

| Setting | Default | |
|---|---|---|
| `orchestrator.callback_url` | none | where replies are sent. Without it, `session_send` and `session_invoke_async` cannot answer |
| `orchestrator.send_speaker` | `false` | add `speaker` (`human` or `agent`) to replies. Leave it off until your orchestrator keeps replies marked `human` |
| `orchestrator.turn_settle_seconds` | `4` | how long Claude must be quiet before a reply counts as finished, when nothing else says so. `0` does not wait |

## The MCP server

Apply changes with `aidc mcp start`: it restarts the server when something changed.

| Setting | Default | |
|---|---|---|
| `mcp.bind_address` | `127.0.0.1` | the address of this machine it listens on. Docker only |
| `mcp.port` | `7878` | Docker only |
| `mcp.session_create` | `false` | let an orchestrator create sessions. On Docker this gives the server your home folder |
| `mcp.repo_add` | none | GitHub repos an orchestrator may add: `owner/name` or `owner/*`. Cluster only. `[]` takes it back |
| `mcp.state_l3_url_file` | none | a file with a `postgresql://` address: keep the server's data there, in a database of its own. Otherwise it is a file |
| `mcp.allowed_sessions` | none | a list of sessions: the server serves only those, and creates none |
| `mcp.otel_endpoint` | none | where to send traces: an OpenTelemetry collector that takes OTLP over HTTP, `http://<host>:4318` |
| `mcp.metrics` | `false` | serve how often each tool was called, and how long it took, at `/metrics` for Prometheus. It asks for the server's token |

On a cluster, also these, under `mcp.kubernetes`:

| Setting | Default | |
|---|---|---|
| `expose` | `none` | `ingress`: reach it from your network too |
| `callback_address` | looked up | your orchestrator's IPv4 address, as the cluster reaches it |
| `nats_address`, `nats_namespace`, `nats_pod_label` | none | the mesh's NATS: its IPv4 address as the cluster reaches it and, if it runs there, its namespace and a `key=value` label of its pods |
| `state_l3_address`, `state_l3_namespace`, `state_l3_pod_label` | none | the same for the Postgres in `state_l3_url_file` |
| `otel_address`, `otel_namespace`, `otel_pod_label` | none | the same for the collector in `otel_endpoint` |
| `messages_address`, `messages_namespace`, `messages_pod_label` | none | the same for your [messaging service](messages.md#sessions-an-orchestrator-makes) |

Only for a [3tears mesh](orchestrators.md#on-a-3tears-mesh). The first four are required for it, and so is a `faces` of `mesh` or `both`:

| Setting | Default | |
|---|---|---|
| `mcp.mesh_nats_url` | none | the mesh's NATS, `nats://<host>:<port>` or `tls://…` |
| `mcp.mesh_pod_id` | none | the id the mesh registered for this server, its `tool_pods.id`: a uuid in lower case with hyphens |
| `mcp.mesh_issuer` | none | the issuer the hub checks this server's identity with |
| `mcp.mesh_key_file` | none | this server's Ed25519 key, a PKCS#8 PEM file |
| `mcp.faces` | `local` | what it serves: `local` (MCP), `mesh` or `both` |
| `mcp.mesh_namespace` | `3tears` | the mesh's subject namespace |
| `mcp.mesh_customer_id` | `3tears-platform` | the customer in its own identity |
| `mcp.mesh_jwks_root_key` | none | the hub's root public key, to check the hub with. Not a secret |

## Other

| Setting | Default | |
|---|---|---|
| `testament.repo` | none | put the testament test runner in every session. See [testament in every session](kubernetes.md#testament-in-every-session) |

`aidc config` shows only the settings of a session. `aidc config global` shows your whole file.

If you work as another user of a cluster, that user's settings are kept on the cluster: `aidc config global edit --user <name>`.

## A complete example

Every setting but the cluster's and the mesh's. Copy only what you change.

```yaml
# ~/.config/aidc/config.yaml
connection: local

profile: multi
claude_mode: yolo
claude_resume: true
share_memory: true
share_scratchpad: true
share_plugins: true
container_only_paths:
  - .venv
  - packages/*/node_modules

ports:
  - 3000
  - "8080:80"
dns_servers:                  # replaces Quad9, so list it too if you want it as well
  - 10.0.0.1
  - 9.9.9.9
networks:
  - webapp_default
egress_tcp:
  - db.internal.example:5432
egress: proxied
docker_network_pool: 172.29.0.0/16

taint_response: freeze
notify_webhook: https://alerts.example.com/aidc
tld_taints: false
state_actor_tlds:
  - .su
blocklist_additions:
  - internal-bait.example

audit_dir: ~/aidc-audit
require_encryption: false
storage:
  encrypted_dir: ~/crypt/aidc # let aidc storage setup write this; aidc does not run while the folder is locked

git:
  mode: ask
  repo_modes:
    you/side-project: own-branch
  admin_merge:
    - you/some-project
  orchestrator_approve: true
  storage_warn: 1Gi

claude_accounts:
  - {name: work, switch_at: 90}
  - {name: personal, switch_at: 70, stop_at: 80}
claude_account_switch: auto
claude_broker_subnet: 172.29.254.0/24

sync:
  peers:
    - {name: laptop, device_id: ABCDEFG-..., address: 192.168.1.20}
    - {name: desktop, device_id: HIJKLMN-..., address: 192.168.1.21, port: 22000, cluster_address: 10.8.0.21}

orchestrator:
  callback_url: https://orchestrator.example.com
  send_speaker: false
  turn_settle_seconds: 4

mcp:
  bind_address: 127.0.0.1
  port: 7878
  session_create: false
  repo_add: []
  faces: local
  state_l3_url_file: ""
  allowed_sessions: []
  otel_endpoint: ""
  metrics: false
  kubernetes:
    expose: none
    callback_address: ""

testament:
  repo: git@github.com:<owner>/<repo>.git
```
