# Drive sessions from another program

An orchestrator is another program, usually an AI agent, that starts sessions, gives them work and reads what they answer. It talks to
aidc's server over [MCP](https://modelcontextprotocol.io), the protocol AI agents use to call tools.

```bash
aidc mcp start         # start the server
aidc mcp token show    # the token the orchestrator has to send
```

**Whoever has the token can do anything the server can.** Keep the server on your own machine or a private network, never on the internet.
Sessions cannot reach it.

## Set it up

**1. Tell aidc where things are.** Run `aidc config global edit` and set:

```yaml
mcp:
  bind_address: 10.8.0.5        # this machine's own address on your VPN or LAN; 127.0.0.1 (the default) is this machine only
  port: 7878
orchestrator:
  callback_url: https://orchestrator.example.com   # where aidc sends replies
```

**2. Start the server:** `aidc mcp start`. It makes the token the first time. Run it again after changing a setting: it restarts
the server when something changed, and leaves it alone when nothing did. `aidc mcp status` says when a change is waiting.

**3. Add aidc to the orchestrator** as an MCP server:

| | |
|---|---|
| URL | `http://<bind_address>:7878/mcp` |
| Bearer token | what `aidc mcp token show` prints |

**4. Try it.** Have the orchestrator call `session_invoke_async` with a short question on a running session. The answer should arrive in
the conversation by itself. If it does not, aidc cannot reach `callback_url`: see `aidc mcp logs`.

Without `callback_url`, a tool that would send a reply there says so at once. It must be under `orchestrator:`; `aidc mcp start` warns
when it is under another name.

### Let it create sessions

Off by default. Set `mcp.session_create: true`, then `aidc mcp start`. On Docker this gives the server your home folder, because it
has to read the repo and write Claude's memory there.

With a [messaging service](messages.md#sessions-an-orchestrator-makes) set, these sessions can also write to your others.

### Your other machines, and sessions with no container

The server uses the sessions where it runs: this machine's Docker, or your cluster. To let it use another
[connection](connections.md) too, turn that one on:

```bash
aidc mcp connect mac           # another machine
aidc mcp connect desk          # sessions with no container
aidc mcp disconnect mac        # take it away again
```

**What this allows.** On that machine the server can create sessions in folders of your home, list them, send them prompts, read their
replies and end them. Nothing else: it cannot log in, change settings or connections, open ports or approve pushes.

**With no container, think first.** Claude runs there as you and can change whatever you can, with no network filter, git approvals or
record. It still asks before it acts, and only a person can answer, with `aidc attach`. Whoever has the server's token can then give Claude
work on that machine.

- **How it gets in.** The server makes an ssh key for this alone, never yours. That machine takes the key for one aidc program, which
  checks each request against a fixed list. It is one line in `~/.ssh/authorized_keys`, and `disconnect` removes it. `disconnect` also works for a connection you
  have already removed: the server then loses its key, and aidc says which line is left on that machine.
- **What it did there** is in a small log on that machine: when, which connection, command and session, never a prompt's words.
  `aidc connection log` shows it there, and `aidc connection log --on mac` from here.
- **What the server keeps.** A copy of each session's conversation while the session is there, because it reads the replies from it. The copy
  is deleted once the session has ended and its last reply was sent, usually within two minutes. If the machine is off when the session ends,
  that happens when the server next reaches it. `disconnect` deletes the copies at once.
- **With no container, a prompt that starts with `!` is refused:** Claude would run it as a command without asking.
- **That machine needs** an ssh server (on a Mac: System Settings, General, Sharing, Remote Login) and an aidc of this version or newer.
  This goes for sessions with no container on this machine too.
- **Names.** Such a session is `demo@mac` in every tool. `session_create` takes `connection: mac`, and `repo`: a folder in your home
  there. Folders that start with a dot, and a Mac's `Library`, are refused.
- **`session_list`** shows every connection with its type and whether it answers, and `container: false` for a session without one.
- **When that machine is off,** prompts wait and go in when it is back. Nothing is lost.
- **Not there:** commands, files, `repo_` tools, `session_invoke`, `session_interrupt` and `session_mcp_set` are refused with `not_there`.
  `deliver: "join"` waits like any other prompt, and `session_end` does not check for changes that are not committed.
- **If the server cannot reach it,** aidc says so. `aidc mcp connect mac --ssh <address>` gives an address the server does reach. An
  address that goes through another machine (`ProxyJump`) does not work.
- **On a cluster,** the server is let out to that machine's address and ssh port, and nowhere else. If the address changes, run
  `aidc mcp connect` again.

### Run the server on your cluster

It then answers while your machines are off. See [The server on a cluster](#the-server-on-a-cluster).

## Send work and get the reply

These reach the sessions where the server runs. For others, see [your other machines](#your-other-machines-and-sessions-with-no-container).

**Use `session_send` for any task, and for anything long:** edits, builds, tests, several steps. The others are for one short question.

| Tool | Who answers | How the answer comes |
|---|---|---|
| `session_send` | the Claude working in the session, the one you see with `aidc attach` | sent to your callback when it is done |
| `session_invoke` | a new Claude that knows nothing of the session's work | the call waits for it; no time limit |
| `session_invoke_async` | the same | sent to your callback; stopped after 30 minutes |

Only one `session_invoke` or `session_invoke_async` runs in a session at a time. Another is refused with `invoke_busy`, which names the
one running. `session_status` lists it under `headless_runs`, and `session_interrupt` with `target: "headless"` stops it. Cancelling a
`session_invoke`, or closing its connection, stops it too.

### What happens to a prompt you send

`session_send` returns at once. If Claude is free, the prompt goes in. If not, it waits and goes in by itself: Claude may be busy or
restarting, or someone may have typed something and not sent it.

- **Never send it again to be sure.** A waiting prompt survives a restart of the server. It is dropped only when the session is removed,
  and then you are told.
- Prompts that are waiting go in together, in order, as one message. One reply answers them all and names each.
- `session_status` shows what waits and why, and what Claude is busy with.
- `session_queue_cancel` with the `prompt_id` takes a prompt back while it waits: `cancelled`, `already_pasted` (too late) or `unknown`.

To add to the work Claude is doing now, such as a correction, send with `deliver: "join"`. It goes into the running turn, and the answer
is part of that turn's reply. If it cannot, it waits like any other, and `join_declined` says why. It never goes ahead of a prompt already
waiting.

If you may lose the answer to a call, give each send a `request_key` of your own. The same key and prompt again sends nothing and says
`already_sent`, with what became of the first. `session_send_status` asks the same without sending. The same key with another prompt is
refused. Keys last as long as the session.

### People and the orchestrator together

- You can type in the session yourself. The orchestrator gets that reply too, with your prompt and a note that it came from the terminal.
- While one of its prompts waits for text you typed and have not sent, the line at the bottom of the session says so.
- When the orchestrator passes on what a person said, it sets `sent_by` to name them, and the reply carries the name back.

### Git requests

Sessions ask before they push, and the git agent, the session named `git`, puts the question to the orchestrator. It answers with
`session_send` to `git`: `Approve`, or `Deny: <why>`. To keep that to people, set `git.orchestrator_approve: false`. See
[Pushes and pull requests](git.md).

## The callback

aidc sends each reply as a POST to:

```
{callback_url}/api/v1/internal/callback/{conversation_id}
Authorization: Bearer <the server's token>
```

The orchestrator checks the token, adds `content` to that conversation and wakes its agent. It should fill in `conversation_id` on each call
itself, not leave it to the model.

| Field | What it is |
|---|---|
| `content` | the reply |
| `ok` | `false` when it failed |
| `delivery_id` | the same on every retry: drop one you have already handled |

A `session_invoke_async` answer has only those three. A reply from a session also has:

| Field | What it is |
|---|---|
| `source` | always `agent_watch` |
| `session` | which session |
| `turn_uuid` | the id `session_transcript` gives this turn |
| `prompt_origin` | whose prompt it answers: `terminal`, `person`, `orchestrator`, or empty when that is not known |
| `sent_by` | with `person`: the name you gave |
| `interrupted` | `true` when someone pressed Esc |
| `prompts`, `pasted_at` | the `session_send` prompts it answers (`prompt_id`, `sent_by`, `conversation_id`, `request_key`), and when they went in |
| `speaker` | `human` or `agent`; only with `orchestrator.send_speaker: true` |
| `error_code` | this is a notice, not a reply (below) |

| Notice | Meaning |
|---|---|
| `prompt_waiting` | a prompt has waited 10 minutes. Sent once; it still waits |
| `prompt_dropped` | the session was removed before the prompt went in |

If your endpoint does not answer, aidc keeps trying for 30 minutes, and a reply written while the server was down is sent when it is back.
An answer such as 404 is taken as final. To get a lost reply again, call `session_resend`; it returns one you already have instead of
sending it twice. The full contract is in [design 10](../design-10-turn-state-and-sending.md#d5-the-callback-payload-contract).

## Every tool

Each tool's full description and arguments are in [`mcp/published-tools.json`](../../mcp/published-tools.json).

**Sessions**

| Tool | What it does |
|---|---|
| `session_list` | every session and every connection: working or not, its repo and branch, tainted or not, with a container or not |
| `session_status` | one session: what Claude is working on and since when, what waits, its last reply |
| `session_transcript` | what Claude was asked and answered, turn by turn. Never its tool calls; known kinds of secret are blanked |
| `session_create` | start a session. Only with `mcp.session_create: true` |
| `session_end` | remove a session that `session_create` made, and no other (below) |
| `repo_add` | put a GitHub repo on your cluster disk, so a session can start in it. Only on a cluster, and only repos in `mcp.repo_add` |

**Talking to Claude**

| Tool | What it does |
|---|---|
| `session_send` | give it a prompt |
| `session_send_status` | what became of a send, by its `request_key`: `queued`, `pasted`, `cancelled`, `dropped` or `unknown` |
| `session_queue_cancel` | take back a waiting prompt by `prompt_id` or `position`, or all of them |
| `session_interrupt` | stop what it is doing, and say what it was and what has changed in the repo |
| `session_watch` | have every reply of a session sent to this conversation. `session_send` does it for you the first time |
| `session_unwatch` | stop that |
| `session_resend` | get the last reply again when it never arrived |
| `session_invoke`, `session_invoke_async` | ask a new Claude one short question |
| `session_mcp_set` | let the session's Claude call your own API (below) |

**Files and commands**

| Tool | What it does |
|---|---|
| `repo_status`, `repo_diff`, `repo_log`, `repo_branches` | read the repo's state; they change nothing |
| `file_list`, `file_search`, `file_get` | read its files, from the working folder or, with `ref`, a branch or commit. A path outside the repo is refused (`outside_repo`) |
| `file_put` | write a file in the session |
| `session_exec` | run a shell command in the session; 60 seconds unless you give `timeout_seconds` |
| `audit_get` | what the network filter flagged |

Every result is `{ok, data}`, or `{ok: false, error, error_code}`. A failure is also an MCP error (`isError`), with its code under
`_meta["threetears.mcp/error"]`.

The `repo_` and `file_` reading tools ignore the repo's own git hooks and filters, and cut long answers and slow ones short.

There is no tool to remove a session a person made: that is `aidc kill`.

**A tainted session takes no more work.** `session_send`, `session_resend`, `session_invoke`, `session_invoke_async`, `session_exec` and
`file_put` are refused with `tainted`, and prompts that were waiting stay out. See [What keeps you safe](safety.md).

**Data to read, not call** (MCP resources): `aidc://sessions`, `aidc://sessions/{name}/status`, `aidc://sessions/{name}/audit`,
`aidc://sessions/{name}/audit/{filename}` and `aidc://config`. A client can subscribe to the session list or a session's status, and is told
when it changes. `session_create` and `session_invoke` report progress to a client that sends a `progressToken`.

### Creating and ending sessions

- On Docker, `session_create` takes the folder of a repo on the server's machine. On a cluster it takes `owner/name` of a repo already on
  your disk.
- Give `git_name` and `git_email` together: they are whom the session commits as. Without them its commits fail.
- `session_end` deletes the session's containers, home and its own Docker's data. The repo and the record stay.

It refuses, and says why, when:

| | To go on |
|---|---|
| the session is working, or prompts wait | `stop_work: true` |
| it has changes that are not committed | have it commit, or `discard_changes: true` |
| it is tainted, or that cannot be read | a person runs `aidc kill` |

Its answer lists the branches with commits that are not on GitHub. The `file_get`, `file_list`, `file_search` and `repo_` tools still
answer for that session afterwards, by commit. That needs the git container (`aidc git start`), and on Docker the repo added to it with
`aidc repo add`.

### Let a session call you back

`session_mcp_set(name, server, path, bearer)` gives the session's Claude an MCP server on your own API, so it can read from you or ask you
things. `session_create` takes the same as `mcp_server`, `mcp_path` and `mcp_bearer`.

- You give only the path. The address is always `orchestrator.callback_url`, so a session cannot be sent anywhere else.
- **A new token** works at once: call it again with the same server. **A new server** is there after `aidc restart <name>`. The result
  says which, as `needs_claude_restart`.
- A session still starting is refused with `session_not_ready`: try again.
- It survives `aidc restart` and `aidc upgrade`, and goes with `aidc kill`.
- The token is in `aidc-mcp/<server>.bearer` in the session's Claude folder, so anything that runs in the session can read it. aidc keeps it
  out of logs, records, results and `.claude.json`.

## Look after the server

```bash
aidc mcp status             # is it running, where, and when it was last used
aidc mcp logs --follow
aidc mcp token show
aidc mcp token rotate       # a new token: put it in the orchestrator too; the old one stops at once
aidc mcp stop
aidc mcp start              # again after a changed setting
aidc mcp connect mac        # let it use another machine; disconnect takes it away
aidc upgrade mcp            # after aidc update and aidc rebuild
```

The commands are about the server of your [default connection](connections.md#the-default). Add `--on local` or
`--on cluster` for the other.

**If you run both,** each has its own token, in `~/.config/aidc/mcp-token` and `~/.config/aidc/mcp-token-kubernetes`. Keep them different:
the orchestrator tells their replies apart by the token. If `aidc mcp status` says they are the same, run
`aidc mcp token rotate --on local`.

**Newer versions.** Within a major version, tools and fields are only added. Removing or changing one waits for the next major version and
is in the CHANGELOG.

**Logs and measurements.** In `aidc mcp logs`, the lines of one call share an id, `cid`. Every request is in `access.log`, in
`~/.local/state/aidc-mcp/` on Docker. The server can also send traces
to an OpenTelemetry collector (`mcp.otel_endpoint`) and serve call counts at `/metrics` (`mcp.metrics`). Both are off until you
[set them](config.md#the-mcp-server).

**Only some sessions.** With `mcp.allowed_sessions: [demo, docs]` the server serves those and no other, and cannot create any.
`aidc mcp start` never lifts that by accident: it refuses when the running server has a limit your settings do not name.

## The server on a cluster

```bash
aidc mcp start --on cluster
aidc mcp token show --on cluster
```

It is your own server, in your part of the [cluster](kubernetes.md). `aidc mcp start` also applies changed settings. `stop` keeps its data
and token.

| Reach it from | At |
|---|---|
| inside the cluster, but not from your sessions | `http://aidc-mcp.aidc-u-<user>.svc:7878/mcp` |
| your network, with `mcp.kubernetes.expose: ingress` | `https://mcp-<user>.<kubernetes.ingress.domain>/mcp` |

(`aidc` in the first is your `kubernetes.namespace_prefix`.)

**On your network.** `aidc mcp start` refuses when the cluster cannot do it: no domain or ingress class is set, or the name is taken. It
also refuses a name that leads to a public address, because your sessions could then reach the server. It waits 90 seconds for your DNS to
know the name, or `AIDC_K8S_EXPOSE_DNS_WAIT` seconds, and takes the page down again if it does not.

**Replies.** The server may reach only your `callback_url`. Its name is looked up on the machine you start from, and `aidc mcp start`
tells you when the server cannot open it. Then set `mcp.kubernetes.callback_address` to the address the cluster reaches it at.

**If it cannot reach the cluster's API server,** `aidc mcp start` says so. Set `kubernetes.api_endpoints: ["<ipv4>:<port>"]`. If the
control-plane node it uses is down, run `aidc mcp start` again and it moves to one that answers.

**Repos it may add.** List them in `mcp.repo_add`, as `owner/name` or `owner/*`, and start it again. With none, you add each repo yourself.

**Starting it from several machines.** There is one server, whichever machine starts it:

- Each machine needs the same token file. A start makes it from the cluster when there is none. When the two differ, the file wins and the
  server restarts.
- `mcp.kubernetes.expose`, `mcp.session_create` and `mcp.repo_add` stay as they are when this machine's settings do not mention them. To
  turn one off, set it to `none`, `false` or `[]`.
- A callback address that works is kept when this machine's does not, unless you set `callback_address`.
- A start is refused, naming what to set, when this machine lacks what the running server uses for its callback, mesh or Postgres.

Its data is on a disk of 5Gi (`kubernetes.mcp_state_size`). A user added before 2.0 needs an admin to run `aidc user add <name>` once more.

## On a 3tears mesh

Only if you run [3tears](https://github.com/pacepace/3tears): the server can offer its tools on a 3tears mesh as well as, or instead of,
over MCP. Set `mcp.faces` to `both` or `mesh`, and the [mesh settings](config.md#the-mcp-server).

- The tools are named `aidc.<tool>`, and the mesh's registry decides who may call each. `session_invoke` is not offered there.
- `conversation_id` is never an argument: it comes from the caller's signed identity.
- **Errors:** a failed call raises `ToolCallError`. aidc's code is in `exc.metadata["error_code"]`, the whole result in `exc.content`.
  `exc.error_code` is the mesh's own code where it has one that fits, and `UNKNOWN` otherwise.
- **Replies** are also published on `<namespace>.tools.events.<pod id>.deliveries`, with the same body and `delivery_id`, so drop the
  second copy. Keep the callback on: the mesh keeps its copies in memory, and a restart can lose them.
- **To read them,** the hub must grant the orchestrator's agent this server's pod, and the agent makes its own durable consumer.
- Every call is recorded in the access log and as a 3tears audit event. `aidc mcp status` shows whether the server is registered, and what
  failed.

How to grant and read them is in [design 10](../design-10-turn-state-and-sending.md#d5-the-callback-payload-contract); the rest is in
[design 13](../design-13-3tears-tools.md).

## More

The design of the server: [design 08](../done/design-08-mcp-control.md) and [design 10](../design-10-turn-state-and-sending.md).
