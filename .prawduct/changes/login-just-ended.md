---
schema: 1
type: fix
scope: login-just-ended
date: 2026-12-29
title: the account list names a login that ended while its last access token is still good
closes: []
---
**Why:** seen on a real cluster an hour after a login ended: the list warned until the end, then said nothing until the
last access token ran out hours later, and the sessions' notice still said the login "ends" at a time gone by.

**What:** in that time the list says `LOGIN ENDED <when>` with the command, and the notice says it ended. The account is
still used until its token runs out.

## Consumer note
`aidc claude account list --json` gains `login_ended`. `aidc upgrade broker` to get it.
