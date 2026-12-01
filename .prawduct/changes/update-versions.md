---
schema: 1
type: feature
scope: update-versions
date: 2026-12-01
title: aidc update moves between versions on Homebrew too, follows betas only when asked, and leaves nothing behind
---
`aidc update --version vX.Y.Z` and a new `--beta` work on Homebrew installs: the installed
formula is uninstalled and the tap's `aidc@X.Y` (or `aidc`, when the target is the latest
release) installed, the old one put back if the install fails. A pre-release install follows the
newest release including pre-releases (`aidc_newest_release_tag`), so it is offered the next
beta and then the release; a release install follows GitHub's latest only. An installer update
prunes the older versions. The versioned formula now installs `bin/aidc` and declares its
conflict with `aidc` instead of being keg-only with no command. Owner ruling 2026-12-01.

## Consumer note
To try a beta: `aidc update --beta` (Homebrew users switching for the first time from a 1.x
install: `brew uninstall aidc && brew install pacepace/aidc/aidc@2.0`, once). `aidc update` then
keeps a beta install current and returns it to the normal package at the release. A release
install never gets a beta unless asked.
