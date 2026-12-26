---
schema: 1
type: feature
scope: login-per-person
date: 2026-12-26
title: a login per person to one aidc user's area, on a cluster
closes: []
---
**Why:** two people who look after one aidc user shared its one login, so neither could be removed without the other (K8S-29).

**What:** `aidc user creds <name> --for <person>` makes a ServiceAccount of their own with the user's rights, but for renewing
only itself; `--list` and `--remove`. The admission policies now match every ServiceAccount of a user's namespace, and are
applied again before a person's login is made where they are older. Docker has no users, so nothing changes there.

**Tried:** on a real cluster 2026-12-26, with a throwaway user and two people. The older policies were applied again and
changed only in whom they match. Each login did what the user's may in the area and nothing in four other namespaces; each was
refused an external IP, a node port, a token Secret, another user's page and volume, and a token of any account but its own.
One renewed hers from a machine of another aidc user; removed, both her logins were refused at once and the other's worked.
The other users' sessions kept running.

## Consumer note
Making the first person's login on a cluster applies the shared admission policies again, so that they cover it. The pages
users may make stay as they were.
