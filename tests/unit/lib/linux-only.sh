#!/usr/bin/env bash
# Sourced by a unit test with a case that runs, for real, something only a Linux container runs
# (GNU tar's handling of a folder's mode, the kernel's own answer for an interface, a timing
# measured for the image), or that is wholly about a program of an image and the image's own
# filesystem. CI runs every suite on Linux; this lets a developer's macOS host run the rest
# (tests/run-unit.sh) and say what it left out.
#
#   linux_only <what>
#       True on Linux. Elsewhere it prints "  SKIP (not Linux): <what>" and is false.
#   linux_only_suite <why>
#       On Linux, nothing. Elsewhere it prints "SKIP (not Linux): <why>" and ends the test, 0.
#
# What is here must not need anything from the test (sourced before its own helpers).

linux_only() {
    [ "$(uname -s 2>/dev/null)" = Linux ] && return 0
    echo "  SKIP (not Linux): ${1:-}"
    return 1
}

linux_only_suite() {
    [ "$(uname -s 2>/dev/null)" = Linux ] && return 0
    echo "SKIP (not Linux): ${1:-}"
    exit 0
}
