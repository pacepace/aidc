# Boundary Patterns — aidc

Contract surfaces where components interact. A change that crosses one of these needs its
consumer checked before the work is done — for the first two, the consumer is another program
that ships separately.

## Contract Surfaces

### The MCP tool surface (external consumer)
- **Producer**: `mcp/src/aidc_mcp/tearstools/` (one TearsTool per tool), served by
  `server.py` (3tears-mcp) with the refusals in `authz.py`, and `resources.py`; the envelopes
  are built in `mcp/src/aidc_mcp/service/` (`common.envelope_ok` / `envelope_err`).
- **Consumer**: the orchestrator, over streamable HTTP with a bearer token. It is a
  separate product, developed by another session/agent.
- **Contract**: every tool returns `{"ok": true, "data": ...}` or `{"ok": false, "error": "...",
  "error_code": "<kind>"}` as its content; from 2.0 a failure is also `isError: true` with the
  same code (and `retryable`) under `_meta["threetears.mcp/error"]` (TRS-05). The code set is
  closed (`service/common.py` `ERROR_CODE_DESCRIPTIONS`) and documented in
  `docs/design-10-turn-state-and-sending.md` D6.
- **Rule**: adding a tool or a code is additive and safe; removing one, renaming one, or changing
  what a code means is agreed with the orchestrator first. `session_create` exists only under
  MCP-38. A test fails if any failure path omits a code or invents one.

### The reply callback (external consumer)
- **Producer**: `post_turn` in `mcp/src/aidc_mcp/service/callbacks.py`.
- **Consumer**: the orchestrator's callback endpoint, `POST {callback_url}/api/v1/internal/callback/{conversation_id}`.
- **Contract**: the payload table in design 10 D5 — `content`, `ok`, `source`, `session`,
  `prompt_origin`, `interrupted`, `turn_uuid` (replies only), plus `error_code` on the two callbacks that are notices rather
  than replies, and `speaker` only when `orchestrator.send_speaker` is on.
- **Rule**: fields are added, never repurposed; a receiver that ignores an added field must still
  read the payload correctly. Changes are agreed with the orchestrator before they are built —
  the 2026-09-17 joint test changed this payload three times that way.

### The CLI ↔ the MCP container
- **Producer**: `scripts/` (the CLI), run both on the host and inside `aidc-mcp`.
- **Consumer**: `aidc mcp start`, which decides what that container can see.
- **Contract**: `AIDC_HOST_HOME`, `AIDC_MCP_MOUNTS` (the `<host>|<mount>` list the `-v` flags are
  built from) and `AIDC_MCP_SESSION_CREATE`. Every host path the CLI hands docker is a HOST path;
  every path it writes goes through the matching mount (`aidc_resolve_local`).
- **Rule**: a mount and its reachability entry come from one list (`aidc_mcp_mount_pairs`), which
  produces both the `docker run -v` flags (`mcp_mount_args`) and `AIDC_MCP_MOUNTS` — they were
  written twice once, and a mount was granted that the CLI then called unreachable.

### The CLI ↔ the storage pod (SEC-12)
- **Producer**: `scripts/k8s/storage.sh` on each user's machine, of whatever version that machine has.
- **Consumer**: `storage/zfs-keys.sh` in the `aidc/storage` image, one pod for the cluster, on the version the
  admin last built. Its answers go back to every CLI (`k8s_storage_open`, `send_kept`).
- **Contract**: ConfigMaps in the user's namespace, `storage-request` (`id`, `verb`, `sealed`) and
  `storage-state` (`id`, `result`, `code`, `text`, `key`, `held`, `at`), and `storage-public-key` in aidc's. The
  sealed text is `aidc1 <namespace> <id> <verb> <key>[ <new key>]`, RSA-OAEP with SHA-256. The CLI acts on
  `key` (`open`, `locked`, `missing`), on `at` (older than five minutes is no answer) and on the codes
  `not-sealed-for-this` (asks again) and `wrong-key` (a machine gives up the key it keeps, so it is
  said only when zfs says so).
- **Rule**: verbs, codes and fields are added, never repurposed: an older pod answers `bad-request` to a verb
  it does not know, and the CLI says so. Another sealed text gets another first word. `aidc k8s build` moves
  the pod onto the version it built; build before users update.

### The dev container ↔ the watcher
- **Producer**: the in-container transcript mirror (`.devcontainer/transcript-mirror.sh`), running
  as the container user.
- **Consumer**: the MCP watcher, reading `watcher-state/` and the mirrored transcripts.
- **Contract**: one directory per session under the MCP's state dir, owned by the host user so the
  mirror can write it; Claude Code's JSONL shapes as measured in
  `.prawduct/artifacts/claude-code-measurements.md` and design 10's facts table.
- **Rule**: a change to the shapes the watcher relies on is re-measured against a real session, not
  assumed; ownership of those directories is asserted at create time, loudly.

### A session's Claude Code hook events ↔ the MCP's turn state
- **Producer**: `aidc-hook-event` (`.devcontainer/hook-event.sh`; the git image takes the same file
  through its staged build context), run by Claude Code's SessionStart, UserPromptSubmit,
  Notification and Stop hooks from the managed settings, only for the Claude in tmux window
  `main:claude`, as the container's session user.
- **Consumer**: aidc-mcp (`hook_events.py`, `service/turns.py`), reading
  `<mirror>/<session>/hook-events/`: on Docker the host-mounted state dir, on Kubernetes the
  user's `transcripts` claim, mounted read-only (each session's pod mounts only its own folder).
- **Contract**: one file per event, `<epoch-ns>-<pid>.json`, written temp-then-rename; the hook's
  JSON input with `event` and `at` (UTC, milliseconds) added; names sort in time order. The folder
  starts empty with each session instance (`aidc create`; the git container's main process; on
  Kubernetes the dev pod's mirror step). Retention is the writer's: it keeps the newest 200 event
  files; the reader never removes one.
- **Rule**: the writer never fails or prints (a Stop hook's output is read as a decision); a
  writer that cannot write shows as `hook_events_missing`, never as silence. A new Claude Code
  hook field the reader depends on is measured against a real session first.

### A session's policy sidecar ↔ the user's MCP server: the taint webhook (Kubernetes)
- **Producer**: `proxy/policy/policy.sh`, on a session's first taint, when `AIDC_TAINT_WEBHOOK`
  is set (session-create renders it from the server's Service address).
- **Consumer**: aidc-mcp's taint listener (`server.build_taint_app`, `AIDC_MCP_TAINT_PORT` 7879)
  and `service/taint.py`.
- **Contract**: `POST /taint` with `{"session": "<name>"}`, nothing else; 202 for a session
  name, 400 otherwise, every request in the access log. The NetworkPolicies let the user's proxy
  pods reach that port only.
- **Rule**: a poke is never trusted: the server reads the taint flag itself, and also looks at
  every session's flag on its own, so a lost poke costs at most a minute.

### The user's MCP server ↔ `aidc status`: the frozen mark (Kubernetes)
- **Producer**: `service/taint.py` (session_facts.mark_frozen, mark_freeze_trouble), by exec into
  the session's policy sidecar.
- **Consumer**: `scripts/k8s/lib.sh` k8s_session_frozen, printed by `session-status.sh`.
- **Contract**: `/var/state/frozen` (JSON: `frozen_at`, `by`, `egress_cut`, `trigger`, `domain`)
  once the egress is cut; `/var/state/freeze-trouble` (JSON: `at`, `step`, `error`) while a
  freeze cannot go on, removed once frozen. The reader prints the JSON after `yes ` / `stalled `.
- **Rule**: the frozen mark is written only after every egress rule is cut; a sidecar that cannot
  be read is "unknown", never "not frozen".

### A session ↔ the user's Claude account broker (files in the session's Claude config dir)
- **Backends**: both. In a cluster the broker is a pod and the session's folder is on the
  `claude-config` claim; on Docker the broker is the container `aidc-claude-broker`
  (`scripts/docker/broker.sh`, the same `broker/claude-broker.sh`) and the folder is on the
  volume `aidc-claude-config`, mounted at `/home/vscode/.claude` by a session the broker manages
  (`AIDC_CLAUDE_BROKER=1`, whose managed settings get the same status line, rate-limit hook and
  hold).
- **Producer → consumer**: the broker (`broker/claude-broker.sh`) writes `.credentials.json`
  (access token only), `.aidc-account`, `.aidc-notice` and, while the account is at its hard limit,
  `.aidc-paused` (`{why, until_s}`) into each session's folder; the
  session's Claude and `aidc-claude-usage` read them (`.aidc-paused`: its `hold` hook, and
  aidc-mcp's `headless.paused_why`; both take one past `until_s`, or unreadable, as no pause). `aidc-claude-usage`
  (`.devcontainer/claude-usage.sh`, in the session) writes `.aidc-usage.json`
  (`{account, seven_day, resets_at, at_s}`) and, from its StopFailure rate_limit hook,
  `.aidc-limit.json` (`{account, at_s, kind}`); the broker reads them. aidc-mcp's limit recovery
  (`service/sending.py` limit_menu_pass / _account_switched, through `service/tmux.py`
  limit_accounts, one exec as `vscode` in the session) reads the first line of `.aidc-account`
  and the `account` and `at_s` of `.aidc-limit.json`, to decide whether the session was moved
  off the account a usage limit refused a prompt on.
- **Contract**: every file by temp then rename; the refresh token never in a session's folder;
  a report names the account it measured (the producer's, not the consumer's guess).
- **Rule**: `at_s` is the session's clock: of `.aidc-usage.json`, when the number was measured (its
  call, or its last change), never when the status line was drawn. The broker compares it with its own within a
  freshness window of half an hour; a report naming no account is not counted. aidc-mcp counts
  the session as switched only when both files are read, the account now (`.aidc-account`) and
  the limit record's `account` are both non-empty and differ, and the record's `at_s` is no
  more than 30 s (`_LIMIT_RECORD_SLACK_S`) before the refusal's error line in the transcript
  (the hook and Claude Code share the session container's clock); anything else leaves the limit
  menu for a person. Renaming `account`, dropping `at_s`, writing the record late or not for some
  limits stops that recovery. The session image and the broker image are built by the same
  `aidc k8s build` in a cluster, and on Docker are both tagged with the aidc version
  (`aidc/broker:<version>`, built by `aidc rebuild`), so their versions match.

### A cluster session ↔ the user's MCP server: the account and the lease (the transcript mirror)
- **Producer**: in the session, `aidc-claude-usage` writes `claude-account.json`
  (`{account, notice, at}`); `aidc-hook-event` writes `own-transcripts` (a transcript file name a
  line) and, through the lease (`aidc-claude-lease hook --then`), a `PromptRefused` hook event
  (`{holder}`) in place of a refused prompt's UserPromptSubmit.
- **Consumer**: aidc-mcp (`service/sessions.py` claude_account; the mirror, `user-main.sh`,
  copying only `own-transcripts`' files; `service/sending.py` `_refused_by_lease`).
- **Rule**: the session's clock is never compared with the server's: the refusal is read as the
  first prompt event after the newest event name taken before Enter (the pod's own sequence),
  and the retry a minute later is the server's own clock.

### The user's machines ↔ the cluster: the lease and the synced folders (Syncthing)
- **Producer and consumer**: `aidc-claude-lease` on every side (cluster sessions from their
  managed settings, a machine through `aidc sync lease-hook`), writing and reading
  `<project>/<session id>.aidc-lease` (`{machine, until_s}`), carried by `aidc-claude-projects`.
  `aidc-claude-shared` carries the Claude files between the machines and to the cluster, never from it. `aidc-settings`
  carries `git.yaml` (the git settings per repo, read by `aidc git start`) between the machines only:
  the pod is never given it.
- **Contract**: `until_s` is the holder's clock, read by another machine against its own: a
  lease is good for its 15 minutes give or take the machines' skew and Syncthing's seconds.
- **Rule**: a machine may run an older aidc than the cluster image, so a change to the lease's
  fields is additive and both readers must accept the other's; the folder ids and directions are
  fixed (`scripts/lib/claude-sync.sh`) and changed only with an upgrade note.

### The MCP server ↔ the git container's reader
- **Producer**: aidc-mcp's `repo.py`, for a session `session_end` removed (`EndedRepo`).
- **Consumer**: `gitctl/git-read.sh <git dir> <git command> [<arguments>]`, run as the agent (git).
- **Contract**: the git dir is an absolute path with no symlink in it, the same path in the session
  and in the git container (on Docker only for a repo added with `aidc repo add`). Commands: `diff`,
  `log`, `grep`, `cat-file`, `for-each-ref`, `ls-tree`, `rev-parse`. git's own exit and output, or
  exit 10 with a `git-read: ` line when the repo cannot be read there. No working tree: only commits.
- **Rule**: a git image from before it has no such program (126 or 127), which the server reports as
  `branches_unreadable`, like a git container that is not running.

### The MCP server ↔ the git container's request holder
- **Producer**: aidc-mcp's `service/gitapprove.py`, carrying out an orchestrator's answer to the
  git agent's question; the user's `aidc git approve|deny|requests` uses the same entry point.
- **Consumer**: `git-requests` (`gitctl/git-requests.sh`) running as gitreq in the git container.
- **Contract**: `git-requests list` (a header line, then one waiting request per line, its 32-hex
  id first), `approve <id>`, `deny <id> [why]`; reached on Docker by `docker exec -u gitreq -e
  HOME=/var/lib/gitctl/gitreq aidc-git-dev`, on Kubernetes by `kubectl exec -c gitreq` into the
  git pod. Each verb acts only on a request still waiting. `approve` and `deny` exit 0 when they
  did it; 1 when they ran it and it failed (the result, `failed` with why, is written first: a
  push refused, no GitHub login, the working copy moved); 3 (`EXIT_NOT_WAITING`) when they
  decided nothing: the request was not waiting (decided or gone already), another answer holds
  its lock, or another answer got there first. `show <id>` prints its recorded state on its first
  line, `request:  <id> (<state>)` (pending, running, done, denied, failed).
- **Depends on 1 vs 3**: `gitapprove.carry_out` reports 3 as `already_decided` (the option is
  still chosen, nothing re-sent) and 1 as `failed` (the orchestrator is told to say why). Folding
  3 back into 1 turns every lost race into a reported failure. A git container older than the
  split exits 1 for a lost race, so on 1 carry_out reads `show`: done, denied or running is
  `already_decided`, failed is a failure, pending still waits. `aidc git approve|deny` pass the
  status through. The value 3 is written twice, `EXIT_NOT_WAITING` in gitctl/git-requests.sh and
  in gitapprove.py; mcp/tests/test_git_approve.py fails when they differ.
- **Rule**: the request id always comes from the agent's own question, never from the caller's
  text; the holder refuses these verbs to anything reaching it through sudo or as another user,
  so only an exec from outside the container decides.

### The session compose file
- **Producer**: `scripts/cmd-create.sh` + `proxy/compose.yaml.template`.
- **Consumer**: the host docker daemon, and every later `aidc` command for that session.
- **Contract**: container names `aidc-<session>-<role>`, the session network `aidc-<session>-net`
  (which identifies the session), the labels `aidc.session` / `aidc.role`.
- **Rule**: those names are load-bearing for the MCP as well as the CLI — the network id is how a
  killed-and-recreated session is told from an upgraded one.
