# Settings

Two layers, both YAML:

```
~/.config/aidc/config.yaml           # global
<workspace>/.aidc/config.yaml        # workspace (if --workspace given; overrides global)
<repo>/.aidc/config.yaml             # per-project (overrides workspace + global)
```

Scalars override (later wins); lists concatenate-and-dedupe across all three.

**A repo's or workspace's config can tighten the sandbox, never loosen it.** Those files are
writable from inside the session they configure, so an agent could otherwise edit one and get
a wider sandbox on the next `aidc create`. From a workspace or repo config, aidc applies
`profile`, `claude_mode`, `claude_resume`, additions to `state_actor_tlds`,
`blocklist_additions` and `container_only_paths`, and anything that only tightens
(`require_encryption: true`, `egress: proxied`, `share_*: false`, `tld_taints: true`, a stricter `taint_response`).
Anything that widens it (`egress: direct`, `networks`, `ports`, `egress_tcp`, `dns_servers`,
`audit_dir`, `notify_webhook`, `share_*: true`, a softer `taint_response`) is listed by
`aidc create` and ignored. Put those settings in your own `~/.config/aidc/config.yaml` or pass
them as flags. If you wrote the repo's file yourself and want it applied as written, use
`aidc create … --trust-repo-config`. `aidc config` shows what was set aside.

A value of one of these keys that does not have the form its key takes (text with a quote, a line
break, a backslash, a backtick or a dollar sign; a `notify_webhook` that is no http(s) URL) stops the
command, which names the file and the key. That goes for your own config too.

```yaml
# example config.yaml
profile: multi                        # python | node | go | rust | multi
taint_response: freeze                # log | notify | freeze. freeze is the default --
                                      # pauses the dev container on a malware-blocklist hit.
tld_taints: false                     # also taint on state-actor TLD hits
audit_dir: ~/aidc-audit               # where audit data lands
require_encryption: false             # true: refuse a repo whose content would be on a plain disk
                                      # (Encrypted storage, above)
storage:
  encrypted_dir: ~/crypt/aidc         # a folder in an encrypted disk for what is kept here; not set by default
claude_mode: yolo                     # yolo (--dangerously-skip-permissions) | safe (= default) |
                                      # default | acceptEdits | auto | bypassPermissions | dontAsk | plan
                                      # (--permission-mode). Non-yolo modes surface approve prompts
                                      # that an orchestrator answers over session_send.
claude_resume: true                   # pass --continue so claude picks up the prior conversation
share_memory: true                    # mount ~/.claude/projects/<encoded>/ into the session
share_scratchpad: true                # bridge /tmp/claude-<uid>/<encoded>/ (scratchpad + tasks) into the session
share_plugins: true                   # bridge ~/.claude/plugins (read-only) + enable them in-container

state_actor_tlds:                     # additive: appended to defaults (.ru .cn .by .ir .kp)
  - .su

blocklist_additions:                  # additive: extra domains to block
  - internal-bait.example

ports:                                # declared host:container forwards baked into the
                                      # compose stack at create time. Survive restart.
  - 3000                              #   -> localhost:3000 -> dev:3000
  - "8080:80"                         #   -> localhost:8080 -> dev:80

container_only_paths:                 # paths overlaid by session-scoped Docker volumes so
                                      # host and container don't collide on cross-arch
                                      # venvs / node_modules / etc. Globs supported (no **).
                                      # See "Container-only directories" above for examples.
  - .venv
  - packages/*/node_modules

dns_servers:                          # OVERRIDES Quad9 when set (no merge; order matters).
                                      # Applies to container lookups AND squid's resolution.
  - 10.0.0.1                       #   e.g. a private-network DNS
  - 9.9.9.9                           #   explicit Quad9 fallback

egress: proxied                       # proxied (default) | direct. proxied makes the
                                      # session bridge a Docker `internal` network -- no NAT,
                                      # so the ONLY route out is squid. direct restores the
                                      # pre-v1.3.0 NATed bridge (proxy still configured, but
                                      # nothing stops a process going around it).

networks:                             # foreign docker bridges the dev container attaches to,
                                      # so the session can reach that stack by container name.
                                      # Additive; same as `aidc create --network`.
                                      # WIDENS THE SANDBOX -- everything on an attached network
                                      # is reachable on every port, unproxied and invisible to
                                      # taint detection. See "Reaching another stack's services".
  - webapp_default

egress_tcp:                           # TCP destinations the session may reach through a relay,
                                      # without a route out: a database over ZeroTier, a VPN, the LAN.
                                      # Additive; same as `aidc create --egress-tcp`. Resolved on the
                                      # host at create. See "Reaching a database on another network".
  - db.internal.example:5432

docker_network_pool: 172.29.0.0/16    # Docker: each session's two networks and the git container's take
                                      # a /24 of it, never a range Docker picks (one can cover your LAN).
                                      # Your own config only. See "Network address ranges".

notify_webhook: ""                    # POSTed to on taint events

# Only relevant if you use the git container (`aidc git start`), on Docker or in a cluster (where
# kubernetes.git_mode and kubernetes.git_storage_warn, the 2.0 betas' keys, are read when these
# are not set):
git:
  mode: ask                           # sessions' push/PR/merge requests: ask (you approve each),
                                      # own-branch (a session's own branches go at once) or rules
                                      # (gitctl's rules decide); applied by `aidc git start`
  repo_modes: {}                      # a mode for one repo, before the one above: {owner/name: own-branch}
  storage_warn: 1Gi                   # `aidc git status` warns when its private copies take more
                                      # (with aidc sync, repo_modes and admin_merge are read from
                                      # ~/.config/aidc/synced/git.yaml, the same on all your machines)
  admin_merge: []                     # owner/name repos whose merges you approve past the base
                                      # branch's protection (see "Admin merge"); none by default
  orchestrator_approve: true          # false: only a person approves (aidc git approve), never an
                                      # orchestrator through the MCP server (see "Who may approve")

# Only relevant if you use `aidc mcp`:
mcp:
  bind_address: 127.0.0.1             # bind the MCP server here. Change to e.g. your ZeroTier/Tailscale IP for remote access.
  port: 7878
  session_create: false               # offer the session_create tool. Creating a session means reading a repo and
                                      # writing Claude's per-project memory on the HOST, so turning this on mounts
                                      # your home dir into the aidc-mcp container. Off, the tool is not offered at all.
  repo_add: []                        # cluster only: GitHub repos an orchestrator may add to your disk by itself
                                      # (the repo_add tool), as owner/name or owner/*. None by default: you add each
                                      # repo yourself (aidc repo add). `aidc mcp start` applies it. To take it back,
                                      # set it to []: with the line gone, a running server keeps what it has
  faces: local                        # local (the MCP endpoint), mesh (a 3tears mesh) or both, from one server
  mesh_nats_url: ""                   # mesh: the mesh's NATS, nats://<host>:<port>
  mesh_namespace: ""                  # mesh: its subject namespace (3tears when empty)
  mesh_pod_id: ""                     # mesh: the tool pod id the mesh registered for this server: its
                                      # tool_pods.id, a canonical uuid (lowercase, hyphenated); refused otherwise
  mesh_issuer: ""                     # mesh: the issuer the hub verifies that pod's identity with
  mesh_key_file: ""                   # mesh: this server's Ed25519 identity key (PKCS#8 PEM), mounted read-only
  mesh_customer_id: ""                # mesh: the customer claim of the server's own identity (3tears-platform when empty)
  mesh_jwks_root_key: ""              # mesh: the hub's JWKS root public key the server pins (not a secret)
  state_l3_url_file: ""               # a file holding a postgresql:// DSN: the server's state on Postgres, its own
                                      # database (default: a SQLite file in its state dir)
  kubernetes:                         # your MCP server in the cluster (backend: kubernetes)
    expose: none                      # ingress: also at https://mcp-<user>.<kubernetes.ingress.domain>/mcp on your
                                      # network, on the pages' class and certificate (none: in the cluster only)
    callback_address: ""              # the orchestrator's IPv4 as the cluster reaches it (default: resolved here;
                                      # a host that is this machine: the address it reaches the cluster from)
    nats_address: ""                  # mesh: NATS's IPv4 as the cluster reaches it (a Service's cluster address)
    nats_namespace: ""                # mesh: the namespace NATS runs in, when it runs in the cluster
    nats_pod_label: ""                # mesh: NATS's pods there, as <key>=<value> (e.g. app=nats)
    state_l3_address: ""              # the same three for the state store's Postgres (state_l3_url_file):
    state_l3_namespace: ""            #   its IPv4 as the cluster reaches it, the namespace it runs in,
    state_l3_pod_label: ""            #   and its pods there

# Only relevant with your Claude account broker (aidc claude account add), on Docker or in a cluster:
claude_accounts:                      # the order accounts are used in; after the last comes the first
  - {name: work, switch_at: 90}       # switch_at: the weekly usage (%) at which aidc moves away from it
                                      #   (default 90); accounts not listed come after, by name
  - {name: personal, switch_at: 70, stop_at: 80}   # stop_at (optional): a hard limit no session takes it past
                                      #   (see "Several Claude accounts"; apply changes: aidc claude broker start)
claude_account_switch: auto           # auto: switch at once; wait: the switch waits for
                                      #   `aidc claude account use <name>` (account list and the status line say so)
claude_broker_subnet: 172.29.254.0/24 # Docker: the broker's network (aidc-claude-broker-net), never a range Docker
                                      #   picks (one can cover your LAN); a free IPv4 range, e.g. in 172.16.0.0/12.
                                      #   Its next start moves a network on another range; one another Docker
                                      #   network or a route of Docker's machine (a LAN, a VPN) overlaps is refused

# Only relevant with aidc sync (one Claude history across the cluster and your machines):
sync:
  peers:                              # your machines, the same list on each: the cluster's Syncthing
                                      #   dials each, and each machine the others (aidc sync pair)
    - {name: mac, device_id: ABCDEFG-..., address: 192.168.1.20}   # LAN/VPN address (port 22000;
                                                                   #   cluster_address: when the pod reaches it at another;
                                                                   #   unless `port:`); a name is resolved here

# Only relevant if an orchestrator drives sessions over MCP:
orchestrator:
  callback_url: ""                    # base URL of the orchestrator's callback endpoint (e.g. https://orchestrator.example.com).
                                      # Required for session_invoke_async / session_send to deliver results back.
                                      # See "Driving sessions from an orchestrator" above.
  send_speaker: false                 # add "speaker": "human"|"agent" to session_send replies. Leave off until the
                                      # orchestrator records human turns instead of dropping them (design 10 D4).
```
