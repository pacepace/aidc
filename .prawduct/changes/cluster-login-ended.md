---
schema: 1
type: fix
scope: cluster-login-ended
date: 2027-01-01
title: a cluster login renews itself in its last week; one that ended is said in plain words, with how to fix it
closes: []
---
**Why:** a laptop's 30-day login to the cluster ended overnight. `aidc list` printed five of kubectl's internal log lines and
"the cluster did not answer", which was not so, and nothing said what to do. Nothing had warned the day before either.

**What:** every cluster command reads the end date from the login's own file first, with no call to the cluster. A login that
ended stops the command with the date, the file and the command that replaces it. One that ends within a week (or the last
quarter of a shorter one) is renewed in its own file, for as long as it was made for, tried once a day; when it cannot be, that
and the command are said. A login made for a week or less is never renewed by itself: whoever chose that meant it to end. `aidc list`, `aidc status` and the commands that name a session tell a login the cluster refuses (revoked)
from a cluster that does not answer. A command that names a session still goes to one on this machine's Docker. kubectl's log lines are left out of what every command that does not stream says.

**Run for real (2027-01-01):** against a live cluster with a token it refuses, and with a good one.

## Consumer note

Nothing to do.
