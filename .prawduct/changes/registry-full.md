---
schema: 1
type: bugfix
scope: registry-full
date: 2026-12-26
title: aidc k8s build says when the cluster's image registry is full
closes: []
---
**Why:** building beta.38 on a real cluster failed with "invalid content range"; the registry's volume was full.

**What:** the build reads how full the registry is (`k8s_claim_use`): a warning from 80% before it builds, and the same
line, with the command that makes room, when a push fails.

## Consumer note
Nothing to do.
