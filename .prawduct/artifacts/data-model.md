# Data model

aidc's own files are config YAML and each session's audit dir, documented where they are written.
aidc-mcp's durable state (TRS-25, from 2.0) is one store: a 3tears L3 holding a few tables,
SQLite (`<watcher-state>/aidc-state.sqlite`, one process). The same tables can be on 3tears'
Postgres L3 instead, set by configuration (`mcp.state_l3_url_file`; `AIDC_MCP_STATE_L3_URL[_FILE]`
in the server; built in adoption chunk 21). The Postgres tables are made when missing, from the
same schemas (`store.postgres_tables_ddl`), in a database of the server's own. On Postgres, one
process per store rests on the per-user server's single replica, since the SQLite file's lock
does not apply there.

## Persisted-format questions (asked before the fields were designed)

A persisted format is lock-in, so these were settled first (planning: enumerate the data's
consumers and queries, then design).

1. **Who reads it, and what do they ask?**
   - aidc-mcp after a restart: every saved send queue and every saved webhook (all rows of a
     table); a session's watermark, ledger, send record and prompt origin by key.
   - Tools: `session_status` (a session's queue), `session_resend` (a conversation's ledger and
     watermark), `session_queue_cancel` (a session's queue).
   - A person after an incident: which prompts wait where, what was delivered to which
     conversation, what was dead-lettered and why. 1.x answered this with readable JSON files in
     `watcher-state/`; 2.0 answers it with `python -m aidc_mcp.store` in the server's container,
     which prints the whole store as the same JSON documents.
   - No query reads across sessions except "all queues" and "all webhooks" at start, and "all
     dead letters" for a person. Nothing aggregates.
2. **Columns or documents?** Every 1.x file is a JSON document with a documented shape (design
   10 S4, D7, S6, S7, S8), read by tolerant loaders. Each row keeps that document whole in a
   `document` JSONB column, beside the columns its key is made of. The documented shapes stay the
   contract; a field added to one is a document change, not a table change. Rejected: one column
   per field, which would freeze every shape into DDL for no query that needs it.
3. **Keys.** The natural keys, as 1.x named the files: a session's name, or a session and a
   conversation id. A row's primary key is a text `key` (the session, or the session and the
   conversation joined by U+001F, a character neither ever holds), with `session` (and
   `conversation_id`) as columns of their own. The delivery ledger is one row per
   (session, conversation, fingerprint), keyed the same way. Dead letters are keyed by a fresh
   UUID: there is no natural key, and two can be identical.
4. **Types that survive the move to Postgres.** Only `string`, `uuid`, `jsonb` and
   `datetimetz` columns: the four both 3tears stores keep alike. Times inside documents stay the
   ISO strings and epoch numbers 1.x wrote, since the documents' readers expect them.
5. **Growth and retention.** As 1.x: a send record holds at most 200 entries for 24 hours, the
   pasted-ids record 500; the ledger grows by one row per delivered turn (1.x's file did the
   same); dead letters are kept for a person to read, the newest 1000 of each reason (a channel
   that refuses every copy would otherwise grow them without end), the oldest past that removed
   and the removal logged (`dead_letters_pruned`). A channel's outbox row lives until its copy is
   published or dead-lettered, and so does an async invoke result's webhook row. Nothing is
   evicted silently.
6. **Concurrency and lifetime.** One process per store (the SQLite store's file lock). On
   Docker each MCP has its own state dir (aidc-mcp and aidc-mcp-dev do). On Kubernetes the
   per-user server is one replica and must be replaced, not rolled (`Recreate`; chunk 10). A
   second process on the same file is refused at start, never two writers: the server opens its
   store before serving and, when another process holds it, logs `state_store_unavailable` and
   exits. Any store failure reaches aidc's code as one type, `store.StoreError` (an `OSError`, so
   a caller that logs a failed state write and carries on, as 1.x's did, still catches it).
7. **Versioning.** The store records its own format (the SQLite file's `user_version`, refused
   when it is another's). A new nullable column or a new table is additive; anything else is a
   migration in aidc's code, tested.
8. **Upgrade from 1.x.** The first start on a state dir holding 1.x files reads each one into
   the store (idempotently, so a start killed half way finishes on the next), then moves them to `watcher-state/migrated-1x/` (kept,
   not deleted, so a downgrade can move them back). A file 1.x would have read as empty or
   corrupt is moved without a row, as 1.x would have ignored it, and named in the log once
   (`state_1x_file_unreadable`, after one `state_1x_read_in` counting the files), since 1.x
   logged such a file at every start. Debug captures
   (`watcher-state/screens/`) are not state and stay files.

## Tables

All tables carry `date_created` (immutable) and `date_updated` (`datetimetz`).

| Table | Key | Columns | Document (1.x file it replaces) |
|---|---|---|---|
| `watermarks` | session, conversation | `session`, `conversation_id` | the Watermark (`<s>__<c>.json`) |
| `deliveries` | session, conversation, fingerprint | `session`, `conversation_id`, `fingerprint`; unique index `deliveries_by_conversation` (session, conversation, key), which a conversation's ledger is read through on every delivery pass | none: the row is the fact (`<s>__<c>.delivered`) |
| `reply_openers` | session, conversation, fingerprint | `session`, `conversation_id` | none (new in 2.0): `{"opener"}`, the prompt answered by the first reply with those words, so the same words in answer to another prompt are another reply (MCP-50) |
| `send_queues` | session | `session` | design 10 S4's queue object (`<s>.send-queue.json`) |
| `watches` | session | `session` | design 10 D7's watch object (`<s>.watch.json`) |
| `sent_prompts` | session | `session` | the send record list (`<s>.sent-prompts.json`) |
| `prompt_origins` | session | `session` | the origin record (`<s>.prompt-origin.json`) |
| `joined_batches` | session | `session` | the joined-batch list (`<s>.joined-batches.json`) |
| `pasted_ids` | session | `session` | the pasted prompt ids (`<s>.pasted-prompts.json`) |
| `request_keys` | session, request key | `session` | none (new in 2.0): `{"prompt_id", "fp", "session_instance", "sent_at", "fate", "at"}`, what became of a prompt sent with a `request_key` once it left the queue (design 10 S11); kept, like the ledger |
| `made_sessions` | session | `session` | none (new in 2.0): `{"instance", "made_at", "ending", "ended_at"}`, a session `session_create` made; `ending` (repo, git dir, branch, commit, branches, what was uncommitted) from the moment `session_end` removes it (design 10 S12); replaced when the name is created again |
| `places` | connection | `connection` | none (new in 2.0): `{"kind", "user", "host", "address", "port", "known"}`, where a connection is that `aidc mcp connect` turned on, and the keys its machine is known by; deleted by `aidc mcp disconnect`. The ssh key made for it, and the known-hosts file ssh reads, are files in `places/` beside the store, as ssh takes them from files only |
| `markers` | session, kind | `session`, `kind` | the marker's content (`<s>.working-text-seen`, `<s>.interrupt-reported`) |
| `channel_outbox` | channel, delivery_id | `channel`, `session`, `conversation_id` | none (new in 2.0): a callback's copy for an extra delivery channel until it is published or dead-lettered (design 10 D5); also a `session_invoke_async` result for the webhook, as the pseudo-channel `webhook` keyed by its `delivery_id`, until the webhook takes it or it is dead-lettered |
| `dead_letters` | a UUID | `kind` (`reply`, `send`), `session`, `conversation_id`, `reason` | the dead letter as 1.x wrote it (`dead-letter/*.json`). Reasons new in 2.0: `undelivered:<channel>` (a channel's copy given up on: `channel`, `delivery_id`, `body`), `undelivered:async` (a `session_invoke_async` result the webhook never took: `run_id`, `delivery_id`, `body`; kind `reply`) |

The module is `mcp/src/aidc_mcp/store.py`; the functions that read and write each
document keep their 1.x names and arguments in `transcript.py`, so their callers did not change.
