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

## Consumer note
Making the first person's login on a cluster applies the shared admission policies again, with the page domain of the
admin's config, as `aidc user add` does.
