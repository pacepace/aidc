---
schema: 1
type: fix
scope: unit-tests-on-macos
date: 2026-12-14
title: the unit suites run on a macOS host, and a grep in a pipe reads all its input
---
`tests/run-unit.sh` runs the shell unit suites (all, or the ones named); on macOS it puts
Homebrew's GNU tools and bash first on PATH and names a missing package. `mcp/tests/conftest.py`
does the same for the Python suite, whose tests run the container's commands on the host.

What failed on macOS and why, each fixed where the cause was:
- Tests that stub iproute2's `ip` were never asked on macOS, where the CLI asks ifconfig and
  route: they now stub `uname` too (`stub_uname_linux`, `tests/unit/lib/stub-tools.sh`).
- Two tests pinned PATH to `/usr/bin:/bin`, which on macOS is bash 3.2 and BSD tools.
- `proxy/squid/healthcheck.sh` died of SIGPIPE (141) when a port took the connection and closed
  it; it now answers 1.
- Cases that run, for real, what only a Linux container runs are left out off Linux and say so
  (`tests/unit/lib/linux-only.sh`): GNU tar's handling of a folder's mode, the kernel's MTU for
  lo, one timing bound, the `/proc` readers of `test_headless.py`, and the two suites about the
  git image's own filesystem rules (`test-git-agent.sh`, `test-gitctl-rules.sh`). CI runs all of
  them on Linux as before.

`make lint` failed under shellcheck 0.12 (SC2337): under `pipefail`, `cmd | grep -q` can report
no match when grep stops at its match while the writer is still writing. shellcheck names only the
files that set `pipefail` themselves; the libraries they source run under it too (the review's
finding), so every `| grep -q` in the shipped scripts now reads all its input
(`grep ... >/dev/null`), and the `grep -m1` filters of `install.sh` and `scripts/lib/update.sh`,
which could fail an install or an update check the same way, take the first match with awk
(`tests/unit/test-install-lookups.sh`).

## Consumer note
Nothing to do. On a Mac, `tests/run-unit.sh` needs Homebrew's bash, coreutils, gnu-sed, gnu-tar,
grep, findutils, gawk and util-linux.
