# Drive sessions from another program

## Driving from another machine

If you want an external AI orchestrator on another node of your overlay network (ZeroTier / Tailscale) to drive sessions on this host, run the MCP control plane:

```bash
# one-time setup: write your overlay interface IP into config
mkdir -p ~/.config/aidc
cat > ~/.config/aidc/config.yaml <<'EOF'
mcp:
  bind_address: <your-overlay-ip>   # your ZeroTier or Tailscale interface IP
  port: 7878
EOF

aidc mcp start
aidc mcp token show           # the bearer token to put in the client's MCP config
```

From the other machine, point an MCP client at `http://<your-overlay-ip>:7878/mcp` with that bearer. It gets the tool surface (`session_invoke`, `file_get`, `session_send`, etc.; `session_create` only if you enabled it). See [`docs/done/design-08-mcp-control.md`](../done/design-08-mcp-control.md).

## Driving sessions from an orchestrator

The MCP server is built for an orchestrating agent that runs somewhere else on your overlay network and talks to sessions over MCP. **The rule: give a session's agent any task, and anything long, with `session_send`** (edits, builds, test suites, dev processes, multi-step work). `session_invoke` and `session_invoke_async` are only for short, single-shot questions ("what does function X return?"). Replies that take a while are delivered by POSTing to a callback endpoint the orchestrator exposes.

**The callback contract:**

1. The orchestrator injects the current `conversation_id` into its agent's system prompt; the agent passes it through and never has to invent it.
2. The agent calls `session_send(name, prompt)` (below), or `session_invoke_async(name, prompt, conversation_id)` for a short single-shot question. The call returns immediately.
3. aidc hands the prompt to the session's agent (`session_send`), or runs the question in the named session container (`session_invoke_async` runs a fresh `aidc-claude --print <prompt>`, stopped after 30 minutes).
4. When it finishes, aidc POSTs to `{callback_url}/api/v1/internal/callback/{conversation_id}` with `Authorization: Bearer <mcp-token>`. `session_invoke_async` sends `{"content": "...", "ok": true|false}`; the session watcher behind `session_send` sends `{"content", "ok", "source": "agent_watch", "session": "<name>", "prompt_origin": "terminal"|"person"|"orchestrator"|"", "interrupted": true|false, "turn_uuid"}` (`turn_uuid` is the id `session_transcript` gives that turn) (plus `"sent_by"` with a `"person"` origin: whoever `session_send`'s `sent_by` named) (plus `"prompts"`, the `session_send` prompts the reply answers as `{prompt_id, sent_by, conversation_id}` in paste order, and `"pasted_at"`, when their batch was pasted) (plus `"speaker": "human"|"agent"` with `orchestrator.send_speaker: true`). Two callbacks are notices rather than replies and carry `error_code`: `"prompt_dropped"` for a queued prompt whose session was removed before it could be pasted, and `"prompt_waiting"`, sent once, for a queued prompt that has waited 10 minutes (every field is described in [design 10, D5](../design-10-turn-state-and-sending.md#d5-the-callback-payload-contract)).
5. The orchestrator verifies the bearer, injects the content into the conversation, and wakes its agent.

**Setup (one time):**

**Step 1 — Tell aidc where the callback endpoint lives.** Add `orchestrator.callback_url` to `~/.config/aidc/config.yaml`:

```yaml
orchestrator:
  callback_url: https://orchestrator.example.com
```

**Step 2 — Make sure the orchestrator can reach `aidc mcp`,** and aidc can reach the callback URL. Check `aidc mcp status` for the bind address and port.

**Step 3 — Register aidc as an MCP server in the orchestrator:** URL `http://<your-overlay-ip>:7878/mcp`, bearer from `aidc mcp token show`. aidc reads the same token from `~/.config/aidc/mcp-token` at call time when it POSTs back, so `aidc mcp token rotate` takes effect on the next callback. Your cluster MCP server has its own token (`~/.config/aidc/mcp-token-kubernetes`, `aidc mcp token show --backend kubernetes`): an orchestrator tells the servers' replies apart by their tokens, so one with both servers registered needs them different.

**Step 4 — Verify.** Ask the orchestrator's agent to call `session_invoke_async` with a short question on a running session. It confirms the launch; when the task finishes the result appears in the conversation without further prompting.

**Notes:**
- Use `session_status` before calling `session_invoke_async` to confirm the target session is alive.
- If `orchestrator.callback_url` is not set, the tool returns an error immediately rather than silently losing the result.
- A short question whose answer is needed inline is `session_invoke` (synchronous). Anything that may take more than about a minute, or that edits files or runs builds or tests, is `session_send`, not either invoke.
- One headless run at a time per session: while a `session_invoke` or `session_invoke_async` runs, another is refused with `error_code: "invoke_busy"`, naming the run (its `run_id`, `started_at`, `prompt`, `pid`). `session_status` lists runs under `headless_runs`, including one left from before an `aidc-mcp` restart (`orphan: true`), and `session_interrupt` with `target: "headless"` stops one with every process it started.
- A headless run is a fresh Claude: it never resumes the session's conversation. `session_invoke` has no time limit. If the caller cancels the call (`notifications/cancelled`), closes its MCP session, or drops the connection, the run is stopped in the container. A client that abandons a call without any of those cannot be seen; the one-at-a-time rule and `headless_runs` cover that case.

## Interactive sessions from an orchestrator

`session_invoke` and `session_invoke_async` run a fresh `claude --print` — headless, no UI, result as text — and are only for short, single-shot questions. For any task, anything long, work that builds a conversation thread, needs visible progress, or spans many turns: use the session tools.

**`session_send(name, prompt)`** — injects a prompt into an interactive Claude session in the named container and returns immediately with a send-confirmation. An orchestrator relaying a person's message sets `sent_by` to name them, and the reply comes back with `prompt_origin: "person"` and that `sent_by`. Claude's reply is delivered back into the orchestrator's conversation by the transcript watcher (auto-started on first send) when the turn finishes — non-blocking, so the conversation stays free while the session works. The reply arrives via the webhook callback, not in the tool's return value. For a multi-turn sequence, call it repeatedly. If the session cannot take it yet (Claude is mid-turn, someone has unsent text in Claude's input box, Claude is restarting, or the paste did not land), the prompt is queued and pasted as soon as the session is free; the return says `queued` with a `waiting_reason` and what the agent is busy with (`working_on`, `started_by`, `turn_started_at`, `last_activity`, as `session_status` shows them), and `session_status` lists what is still waiting and why. Every prompt waiting when the session frees up goes in together, as one message in send order with `" [next message] "` between prompts, whoever sent each; the one reply names them all (`prompts`) with `pasted_at`. Every return carries a stable `prompt_id`; `session_queue_cancel(name, prompt_id)` takes back that prompt alone while it waits and answers `cancelled`, `already_pasted` (too late, with `pasted_at`) or `unknown`. With `deliver: "join"` a prompt for the work in flight is pasted into the running turn instead (`status: "joined_turn"`); its answer comes in that turn's reply. A join never jumps a prompt already queued, and holds off whenever a plain send would (a dialog, unsent text, Claude not running), saying why in `join_declined`. A queued prompt is never dropped: it survives an `aidc-mcp` restart and leaves the queue only when pasted or when the session is killed or re-created (then it is kept in the MCP's dead-letter dir, and the conversation that sent it gets a `prompt_dropped` callback). The webhook survives a restart too: a reply written while the MCP was down still arrives, once. While a prompt waits on someone's unsent text, the session's tmux status line says so.

A caller that may lose an answer gives each send its own `request_key`: the same key and prompt sent again run nothing and answer `already_sent`, with the first send's `prompt_id` and `fate`; with another prompt it is refused (`request_key_reused`). The key comes back in the reply's `prompts` and lasts as long as the session.

**`session_send_status(name, request_key)`** — what became of that send: `queued`, `pasted`, `cancelled`, `dropped` or `unknown`. It never sends.

**`repo_add(repo)`** — (cluster only, and only with repos listed in `mcp.repo_add`) puts the GitHub repository `owner/name` on your disk, as `aidc repo add` does, so `session_create` can start in it. A repository you did not list is refused (`repo_not_allowed`), and so is whatever `aidc repo add` refuses, each with a code of its own. With nothing listed, the default, the tool is not offered and you add each repository yourself.

**`session_end(name)`** — removes a session this server's `session_create` made, and no other. Its containers, home and inner Docker data go; its audit trail and its repository stay. It is refused, with a code for each case, when the session is tainted or its taint cannot be read, while it is working or prompts wait (`stop_work: true` ends it anyway, and each waiting prompt gets a `prompt_dropped` callback), and when it has uncommitted changes (`discard_changes: true`; files in the repository's folder are left as they are). The answer lists the branches with commits not on GitHub, and a repeat answers `already_ended` with the same list. After it, `file_get`, `file_list`, `file_search` and the `repo_` tools go on answering for that name, by commit, through your git container (`aidc git start`; on Docker the repo must be added with `aidc repo add`).

**`session_resend(name)`** — re-delivers the session's most recent reply when a callback was lost (a dropped POST, an MCP restart at the wrong moment). It refuses to re-post a reply the orchestrator already acknowledged and returns the content to the caller instead, so it can never inject a duplicate.

**`session_watch(name)`** — call this first to open the callback webhook for a session: every reply the session's Claude produces is then delivered into this conversation automatically. `session_send` auto-starts it on first use, so you only need it explicitly to watch a session you aren't actively sending to yet. Safe to re-call.

**`session_unwatch(name)`** — closes the webhook for a session, stopping automatic delivery. No-op if nothing is being watched.

**`session_mcp_set(name, server, path, bearer)`** — gives the session's Claude one HTTP MCP server on the orchestrator's own API, so the Claude working in the session can read from the orchestrator or ask it things. `path` is a path on that API; aidc adds the host from `orchestrator.callback_url`, so a caller cannot point a session anywhere else. `bearer` is the token Claude sends. Call it again whenever the token changes.

- **Where it goes.** Under the session's Claude config directory, on its dev-home volume: the token in `aidc-mcp/<server>.bearer` (mode 0600), a helper `aidc-mcp/headers.sh` that prints it as an `Authorization` header, and one entry in `.claude.json` (`mcpServers.<server>`: the URL and the helper, no token). The entry is written into the installed state, after the first start has installed the seed that strips every `mcpServers` entry; a session still starting is refused (`session_not_ready`).
- **When Claude can use it.** Claude Code loads its MCP servers when it starts and runs the helper on each connection and again when a call is refused (401 or 403). So a new token for a server the session already has needs no restart, and a server the session did not have is there after Claude restarts (`aidc restart <name>`). The result says which (`needs_claude_restart`).
- **Restart, resume, upgrade.** The files are on the dev-home volume, so `aidc restart`, `aidc upgrade` and Claude's own `--continue` keep them. `aidc kill` removes them with the volume: hand the server again to a session created anew.
- **The token.** It reaches the container on the exec's standard input. It is never in a command line, the audit log, a tool result, the session's audit directory or `.claude.json`. Anything that can run commands in the session (`session_exec`, `file_get`, the session's own Claude) can read the file, as it must for Claude to use it.

`session_create` takes the same three as `mcp_server`, `mcp_path` and `mcp_bearer`, and hands the server once the session is created. Its `git_name` and `git_email`, given together, are whom the session's git commits as; a session made this way without them has no identity, on either backend, and its commits fail.

`session_send` drives the interactive Claude in the `claude` window (window 0) — the same session `aidc attach` drops you into. Attach to watch in real-time:

```bash
aidc attach <name>
# Ctrl-b 0 → claude window
```

You can type into that window yourself. A reply to a prompt you typed there is still delivered to the orchestrator, prefixed with your prompt and a note that it came from the terminal rather than from `session_send`, so the orchestrator is never left guessing where an instruction came from.

**Which tool to use:**

| Tool | Use when |
|---|---|
| `session_send` | Any task and anything long: edits, builds, tests, multi-step work, back-and-forth with the session's agent — non-blocking; reply delivered into the conversation via webhook. Call repeatedly for a multi-turn sequence |
| `session_invoke` | A short, single-shot question whose answer is needed inline ("what does function X return?") — blocks until done; a fresh Claude, one at a time per session |
| `session_invoke_async` | A short, single-shot question whose answer can land in the conversation later; a fresh Claude, one at a time per session |

## MCP control plane (reference)

**Compatibility:** the MCP interface follows aidc's version number. A release can add tools,
fields or default-off settings; removing or changing an existing tool, field, callback or error
code waits for a major version (v2.0) and is announced in the CHANGELOG. An orchestrator built
against 1.x keeps working through every 1.x upgrade.

When `aidc mcp` is running, an external AI orchestrator on your overlay network gets:

**Tools** (function calls): `session_create` (only with `mcp.session_create: true`, see the config above), `repo_add` (cluster only, for the repos in `mcp.repo_add`), `session_end`, `session_list`, `session_status`, `session_transcript`, `session_exec`, `session_invoke`, `session_invoke_async`, `session_send`, `session_send_status`, `session_watch`, `session_unwatch`, `session_resend`, `session_interrupt`, `session_queue_cancel`, `session_mcp_set`, `repo_status`, `repo_diff`, `repo_log`, `repo_branches`, `file_get`, `file_list`, `file_search`, `file_put`, `audit_get`. (`session_kill` and `session_run` exist as CLI/wrapper capabilities but are deliberately not exposed over MCP: `session_end` removes only sessions the server itself made; `taint_mark` is gone: the policy sidecar writes the taint flag.) Every tool's name, its name on a 3tears mesh (`mesh_name`), its description and input schema are published in [`mcp/published-tools.json`](../../mcp/published-tools.json), generated from the code and held to it by a test. The server is 3tears-mcp's (design 13): every result is the envelope `{ok, data}` / `{ok: false, error, error_code}`, and a failure is also `isError` with its code under `_meta["threetears.mcp/error"]`.

- **What a session is doing.** `session_status` and each `session_list` record say whether the coding agent is `working`, on what (`working_on`), its `repo` and `branch`, when it last replied, where its replies go, and its taint as a typed field (`tainted: {at, trigger, domain}` or null). `session_transcript` returns its completed turns as prompt and reply text only, never tool calls or their results, with known secret shapes redacted and every part capped.
- **Reading the repository.** `repo_status`, `repo_diff`, `repo_log`, `repo_branches`, `file_list`, `file_search` and `file_get` are read-only and run inside the session's dev container as its user, with fixed argument lists (`--end-of-options` before every ref, the repository's fsmonitor, pager, diff drivers and textconv off), a timeout and a byte cap. `file_list`, `file_search` and `file_get` take a `ref` to read a branch or commit instead of the working tree. Paths stay inside the repository: one outside it, or a symlink pointing out, is refused with `outside_repo`.
- **A tainted session takes no more work.** `session_send`, `session_resend`, `session_invoke`, `session_invoke_async`, `session_exec` and `file_put` refuse it with `error_code: "tainted"`, and a prompt queued before the taint is never pasted (`waiting_reason: session_tainted`).
- **Stopping work.** `session_interrupt` sends Esc to a session whose agent is working and says what it was doing and the state of the working tree; `session_queue_cancel` takes back sent prompts that have not been pasted: by `prompt_id` (the one `session_send` returned), by `position`, or all of them.

**Resources** (read-only data): `aidc://sessions`, `aidc://sessions/{name}/status`, `aidc://sessions/{name}/audit`, `aidc://sessions/{name}/audit/{filename}`, `aidc://config`. A client may subscribe to a session's status or the session list and is told when it changes.

**Progress:** with a `progressToken`, `session_create` and `session_invoke` report each phase as progress and as a log line before the result.

**On a 3tears mesh** (`mcp.faces: mesh` or `both`): the same tools as `aidc.<tool>` (each tool's `mesh_name`), behind the mesh registry's per-tool grants, with `AIDC_MCP_ALLOWED_SESSIONS` and the taint gate on top. Blocking `session_invoke` is not offered there (`mesh_name` null), and `conversation_id` is never an argument: it is the caller's, from the identity the hub signed. A failed call raises 3tears' `ToolCallError`: aidc's code is `exc.metadata["error_code"]` and the envelope is `exc.content`; `exc.error_code` is the 3tears platform code where one means the same (`MALFORMED_REQUEST` for `invalid_argument`, `outside_repo` and `path_not_allowed`; `PERMISSION_DENIED` for `out_of_scope`, `create_not_allowed` and `tainted`), else `UNKNOWN` (design 13, "Errors on the mesh"). Every mesh call is in the access log and published as a 3tears audit event; `aidc mcp status` shows the faces, whether the mesh face is registered, how many audit publishes failed, and the deliveries. Every callback carries a `delivery_id`; with the mesh face on it is also published, with the same body, on the server's own subject `<namespace>.tools.events.<pod id>.deliveries`, so an orchestrator consuming both drops the second copy (design 10 D5). The server's own grant publishes that subject, into the registry's `<namespace>-tool-events` stream (memory storage: a broker restart that loses every copy loses what it held, and the webhook copy is the one that survives that). To read it, the orchestrator's agent must be granted this server's pod by the hub: its auth callout passes `tool_pod_event_grants=[<mcp.mesh_pod_id>]` to `build_permissions` for that agent pod, which allows exactly one consumer on the stream, filtered to `<namespace>.tools.events.<pod id>.*` and named `tool_events_consumer_name(<agent id>, <pod id>)`; the agent creates that consumer (durable) itself. See design 13, "The mesh face (built)" and "Mesh delivery (built)".

**Lifecycle:**

```bash
aidc mcp start              # auto-generates a bearer token on first run
aidc mcp status             # show bind + last access
aidc mcp logs --follow      # uvicorn output
aidc mcp token rotate       # new token + restart, prints the new one (an open session with the old token is refused)
aidc mcp token show         # print current token (for the client config)
aidc mcp stop               # tear down
```

**On Kubernetes** (`backend: kubernetes` in your config, or `--backend kubernetes`) the same
verbs run your own server in your namespace, so your sessions keep answering while your
machines are off. `aidc mcp start` puts its token in a Secret in your namespace: the one in
`~/.config/aidc/mcp-token-kubernetes` on this machine (mode 0600), its own and not the Docker
server's (`~/.config/aidc/mcp-token`): an orchestrator tells the two servers' replies apart by
their tokens, and refused every reply while they shared one. A start makes the file when there is
none, from the Secret when the server has one already (so its token, and the orchestrator entry
using it, are kept), and never writes over it (a Secret holding another is replaced, and a
running server restarted). Starting your cluster server from more than one machine needs the
same file on each (a start fills it from the Secret on a machine that has none). `aidc mcp start`
and `status` say so when the two files hold one token; `aidc mcp token rotate --backend docker`
gives the Docker server its own. `aidc mcp token show` prints the file's token. It makes its state claim (`aidc-mcp-state`, on
your disk's class; `kubernetes.mcp_state_size`, default 5Gi) and its config (yours, for the
cluster), then the server: one replica of the `aidc/mcp` image from the cluster's registry
(`aidc k8s build`), under the `aidc-mcp` ServiceAccount `aidc user add` made. It reads every
session's transcripts from your mirror claim, and may reach only the API server: where your
kubeconfig names it (with every control-plane node, when that is one of them), and its
in-cluster address. Start asks the running pod which of them it reaches and uses that one;
when it reaches none (your kubeconfig names an address the cluster does not see: a load
balancer, a tunnel, 127.0.0.1 on the node), start says so: set
`kubernetes.api_endpoints: ["<ipv4>:<port>", ...]`. With that control-plane node down, run
`aidc mcp start` again to move the server to one that answers. `stop` keeps its state and token;
`token rotate` restarts it; `token show` reads the Secret. A user added before 2.0 needs
`aidc user add <name>` run again by an admin, which lets them read that one Secret.

It is reached, always with its token, in the cluster at
`http://aidc-mcp.aidc-u-<user>.svc:7878/mcp` (from any namespace but yours, so none of your
sessions can), and on your network when `mcp.kubernetes.expose: ingress` at
`https://mcp-<user>.<kubernetes.ingress.domain>/mcp`, an Ingress on the same class and wildcard
certificate as your pages (the session name `mcp` is reserved for it). `aidc mcp start` refuses
an exposure the cluster cannot serve (no pages domain, an IngressClass it lacks, the name
taken), and one whose name resolves to a public address: only a VPN/LAN address keeps sessions,
whose proxies reach public addresses, from reaching it. A name your network's DNS answers only
once its Ingress exists is fine: start makes the Ingress, waits for the name (up to
`AIDC_K8S_EXPOSE_DNS_WAIT` seconds, 90 by default) and keeps it only at a private address,
removing it otherwise. It may post replies to your `orchestrator.callback_url` host and port only, resolved on
your machine (or `mcp.kubernetes.callback_address`) and put in the pod's hosts file, since it has
no DNS. When that host is your machine itself, the server is given the address your machine reaches
the cluster from, since a machine on several networks resolves its own name to one the cluster may
have no route to. `aidc mcp start` then asks the running server whether it can open the callback, and
says so when it cannot: replies to `session_send` and `session_invoke_async` would never arrive.
The server is one, started from any of your machines: a start keeps the callback address the
running server reaches when the one this machine gives is one the cluster does not reach (unless
`mcp.kubernetes.callback_address` names it); `mcp.kubernetes.expose`, `mcp.session_create` and
`mcp.repo_add`, not set in this machine's config, keep what the running server has (set, they are applied, off as
much as on); and a start from a machine whose config lacks what the running server uses for its
callback, mesh face or Postgres state store is refused, naming what to set.

**Logs and telemetry:** the server logs through 3tears-observe to `aidc mcp logs`, each tool call's lines carrying one correlation id (`cid`); the access log (`access.log`) stays the record of every request. Nothing is exported unless asked: `AIDC_MCP_OTEL_ENDPOINT` (an OTLP/HTTP collector's base URL) exports one span per tool call, and `AIDC_MCP_METRICS=true` serves per-tool call counts and durations at `/metrics` behind the bearer; they need the server's `otel` and `prometheus` extras, which the default image leaves out.

**Auth:** a single bearer token at `~/.config/aidc/mcp-token` (the cluster server's own at `~/.config/aidc/mcp-token-kubernetes`). Whoever has it can do anything. Dev containers cannot reach the MCP server — it's deliberately one-way.

See [`docs/done/design-08-mcp-control.md`](../done/design-08-mcp-control.md) for the full design.
