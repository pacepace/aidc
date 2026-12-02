---
schema: 1
type: fix
scope: beta5-leftovers
date: 2026-12-02
title: aidc update refreshes Homebrew and survives its own swap; the admission-policy check retries; two tests no longer flake or leak
---
`cmd-update.sh` loads `lib/git-common.sh` up front (Homebrew removed the old keg before the final
advice was printed) and runs `brew update` before any brew step. `k8s_has_vap` asks up to three
times. `test-gitctl-rules.sh` sets GIT_CEILING_DIRECTORIES so git never climbs into the aidc repo;
`test-git-requests.sh` keeps the best of three timing rounds and gives its restart-marker mutation
10 seconds. A Role comment in manifests.sh now states the MCP token's direction.

## Consumer note
On Homebrew, `aidc update` now finds a new beta without a manual `brew update`.
