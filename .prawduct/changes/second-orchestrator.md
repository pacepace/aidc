---
schema: 1
type: feature
scope: second-orchestrator
date: 2026-12-23
title: a second orchestrator, and the people who share its aidc user
---
**Why:** another product drives aidc as an aidc user of its own, and two people work in that user's
sessions (owner rulings 2026-12-23).

**What:**
- Chunk 01 (`scripts/lib/attach.sh`, CLI-31): `aidc attach` and `aidc git attach` no longer
  disconnect whoever is connected. They refuse, say how long ago the other terminal was used, and
  offer `--share`, `--watch` and `--take-over`; the same program runs in the container on both
  backends.
- Chunk 02 (`scripts/lib/act-as.sh`, `k8s_act_as`, CLI-32): `--user <name>` and `aidc user use` act as
  another aidc user of the cluster, with their login and their settings, which are kept on the
  cluster (`aidc config global edit --user <name>`).
- Chunk 05 (`git.orchestrator_approve`, `EXIT_ORCHESTRATOR_OFF` in `gitctl/git-requests.sh`,
  K8S-31): off, the git container's request holder refuses a decision that is not a person's own,
  and the MCP server answers `git_approvals_off`.
- Chunk 06 (`transcript.ledger_fingerprint`, the `reply_openers` table, MCP-50): every reply callback
  carries `turn_uuid`, and a reply is told from an earlier one by the prompt it answers as well as
  its words. The test that held the old rule (identical content in distinct
  turns is dropped) now holds the new one.
- Chunk 07 (`request_key`, the `request_keys` table, `session_send_status`, MCP-49): a send repeated
  with its key runs nothing and says what became of the first.
- Chunk 08 (`session_end`, `service/ending.py`, `service/made.py`, the `made_sessions` table,
  `gitctl/git-read.sh`, MCP-48): an orchestrator ends a session it made, and reads its branches
  afterwards through the git container. `file_get`, `file_list` and `file_search` take a `ref`.
- Security (`gitctl_agent_git`): the git container's git fetches nothing from a remote a working copy
  names; a copy's own `protocol.ext.allow` outranked `protocol.allow=never`, so a missing object in a
  partial clone ran the remote's command there.
- `aidc upgrade` and `aidc restart` say that a cluster session's inner Docker images and volumes
  are deleted; they said only that its containers stop.
- Security (`_aidc_config_value_ok`, SEC-11): config values are checked before they are written into
  the compose file or a manifest. `claude_mode`, `claude_resume` and `profile` in a repo's own
  `.aidc/config.yaml`, which a session can edit, could carry extra lines into either.

## Consumer note

`aidc attach` used to disconnect other terminals. Now it stops when someone is connected: add
`--take-over` for what it did before, `--share` to join them or `--watch` to look.

An orchestrator now gets a reply whose words it has seen before when it answers another prompt. Spot
repeats by `delivery_id`, never by the text.
