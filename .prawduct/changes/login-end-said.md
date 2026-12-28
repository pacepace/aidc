---
schema: 1
type: fix
scope: login-end-said
date: 2026-12-28
title: a Claude account's login that ends is said, before and after
closes: []
---
**Why:** on a real cluster an account at 3% of its week was unusable because its login had ended the day before. Nobody was
told, and with the other two accounts at their thresholds the broker reported every account at a limit.

**What:** the broker reads the login's own end from Claude Code's stored login and warns from three days before, in every
session's status line and the list. A login that ended is named as that, never as a limit; `account use` refuses it; it is
tried once, not every minute. A usage from before the week's reset is no longer shown.

**Seen on the real cluster (2026-12-28, the released broker):** logging the account in again moved both sessions to it within
the same pass. This
code's list and notice, run read-only against six real logins on a cluster and on Docker, gave each one's true end and the
right command; a new login lasts 30 days. A renewal does not move the login's end: accounts renewed that day still carried the end set at login.

## Consumer note
`aidc claude broker start` after upgrading. `account list --json` gains `login_ends_at`, `login_ends_soon` and `usage_reset`.
