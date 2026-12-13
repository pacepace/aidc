---
schema: 1
type: feature
scope: sync-pairing
date: 2026-12-13
title: aidc sync pair configures a machine's own Syncthing; machines share with each other; output styles are synced; a Mac merges a history folder it has under both names; aidc sync prune removes old conversations
---
`aidc sync pair` (`scripts/cmd-sync.sh`, new `scripts/lib/syncthing-local.sh`): this machine's
running Syncthing is configured over its REST API (the GUI address and API key of its own config
file, or `AIDC_SYNCTHING_CONFIG`): the two ignore lists first, then one TCP listener with
discovery, relays, NAT traversal, usage and crash reports off (`--keep-options` leaves them),
each other machine under `sync.peers` as a device dialed at its address, the cluster's pod as one
that dials in, and both folders Send & Receive with exactly those devices. A folder of either id
at another path is refused. With the cluster not answering, the machines are paired and a pod the
folders already have stays. `scripts/k8s/sync.sh` gains two verbs for it: `peers` (the checked
peer list, no cluster asked) and `device-id`.

The shared folder (`scripts/lib/claude-sync.sh`): its names are one list, `AIDC_SYNC_SHARED_NAMES`,
which the ignore list and a cluster session's links (`scripts/k8s/manifests.sh`,
`_k8s_claude_shared_cmd`) are both made from, and `output-styles` is in it. A machine's side is
Send & Receive (it was Send Only); the cluster's stays Receive Only.

`aidc_sync_reconcile`: a history folder present under both this home's name and the Linux name
is merged into the Linux-named one (`_aidc_sync_merge_dir`) instead of being left: a file only
one has is kept, an identical one once, a file that is the start of the other at its longer,
`MEMORY.md` as the lines of both, a lease at its newer, anything else that differs beside the
other as `<name>.sync-conflict-<date>-<time>-aidc<.ext>`.

`aidc sync prune --older-than <age> [--project <text>] [--logs-only] [--dry-run] [--yes]`
(`aidc_sync_prune_list`): conversations whose transcript was last written longer ago than that
are removed with their subagent logs, saved tool output and lease, after being listed and
confirmed; one with anything newer in its folder or a held lease is left, and memory always.

Owner rulings 2026-12-13 ("aidc removes old conversations on request", "Output styles are synced", "The owner's machines sync with each other,
and the shared folder goes both ways between them", "A machine pairs itself"); build plan
`build-plan-sync-pairing.md`, late requirement LR-1.

## Consumer note
On each machine, after updating: `aidc sync setup --hooks`, then `aidc sync pair` (Syncthing
installed and running). `sync.peers` is now the same list on every machine, each machine's own
entry included. A machine paired by hand before keeps working; `aidc sync pair` changes its
shared folder from Send Only to Send & Receive, which is what lets skills, rules, `CLAUDE.md`
and output styles written on one machine reach the others. Security: a machine's shared folder
now accepts changes from its devices, so the cluster not sending rests on the pod's Receive Only
setting rather than on the machine refusing (docs/security-model.md).
