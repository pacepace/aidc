#!/bin/sh
# install-git-hooks.sh <folder>: aidc's system hooks folder. pre-push and repo-hook are there
# already; this links repo-hook under the name of every other hook git runs.
# Left out, since git acts on their being there at all: push-to-checkout (replaces git's own
# update of the work tree) and proc-receive (answers a protocol). fsmonitor-watchman is run by the
# path core.fsmonitor gives, not from here. Also left out: reference-transaction and
# post-index-change, which git runs several times a commit and few repos have. With them 130
# commits and pushes took 2.0 s, without 1.3 s, with no system hooks 0.8 s (2026-12-23).
set -eu
cd "$1"
for h in applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit \
    prepare-commit-msg commit-msg post-commit pre-rebase post-checkout post-merge post-rewrite \
    pre-receive update post-receive post-update pre-auto-gc sendemail-validate; do
    ln -sf repo-hook "$h"
done
