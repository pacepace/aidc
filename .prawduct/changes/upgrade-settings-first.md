---
schema: 1
type: fix
scope: upgrade-settings-first
date: 2026-12-28
title: aidc upgrade refuses a user without cluster settings before it asks
closes: []
---
**Why:** `aidc upgrade --all --user X` listed every part, asked, and only then was refused part by part.

**What:** `parts_settings_ready` (k8s/parts.sh) asks `k8s_settings_ready` first, for one part and for `--all`.

## Consumer note
Nothing to do.
