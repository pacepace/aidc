---
schema: 1
type: fix
scope: recreate-after-end
date: 2026-12-26
title: make a session again right after it was ended, on a cluster
closes: []
---
**Why:** a program that ends a session and makes it again got a refusal that told a person to wait a minute.

**What:** `aidc create` waits up to two minutes while every claim of the earlier session is being deleted. Claims nobody
is deleting are refused at once, as before.

**Tried:** on a real cluster 2026-12-26: made, ended and made again with nothing between; it waited, and the session was ready.

## Consumer note
Nothing to do.
