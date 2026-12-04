---
schema: 1
type: feature
scope: claude-account-per-session
date: 2026-12-04
title: one session can be switched to a Claude account of its own; a usage reading with no reset time counts for an hour
---
`broker/claude-broker.sh`: state.json `own` ({session: account}); `use <account> <session>` sets a
session's own account and writes its credentials alone; `use <account>` clears every own account;
`decide_own` moves a session whose own account is at its limit (spent_reason at 100%, not
switch_at) to the next account of the cycle that is not; `forget` and a removed account or session
drop it; `list` shows them (`own` in --json). `spent_reason` takes an optional percent and counts a
usage reading with no reset time only for BROKER_LIMIT_S (found 2026-12-04: a four-day-old 100%
from a weekly limit kept an account spent after its week reset). `scripts/lib/claude-front.sh`:
`aidc claude account use <name> [<session>]` on both backends. Owner ruling 2026-12-04.

## Consumer note
`aidc claude broker start` on each backend after updating puts the broker on this version.
