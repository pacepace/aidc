---
schema: 1
type: feature
scope: beta-releases
date: 2026-12-01
title: Betas can be published without becoming the latest release; 2.0 goes out first as v2.0.0-beta.1
---
A pre-release tag (`vX.Y.Z-beta.N`) is published as a GitHub prerelease cut from `develop`; the
release workflow checks the tag and the prerelease flag agree, accepts a pre-release on
`develop`, and gives it a tap checksum only as `aidc@X.Y`, never `aidc.rb`. `aidc update` now
ranks versions by semver precedence, so a beta sits below its release and a beta user is offered
the release when it ships. VERSION moves to `v2.0.0-beta.1`.

## Consumer note
2.0 is available as a beta: `aidc update --version v2.0.0-beta.1` installs it beside 1.9.10,
and `aidc update --version v1.9.10` goes back. The latest release, `install.sh`'s default and
`brew install aidc` all stay on 1.9.10.
