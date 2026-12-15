#!/usr/bin/env bash
# Run the shell unit suites: all of tests/unit/*.sh, or the ones named.
#
#   tests/run-unit.sh                     every suite
#   tests/run-unit.sh test-k8s-sync.sh    the named ones (a name, or a path)
#
# The suites, like the code they test, are written for bash 4+ and a GNU userland (sed -i,
# stat -c, date -d, flock, timeout). A Linux host has both. On macOS this puts Homebrew's GNU
# tools and bash first on PATH, and says which package is missing when one is.
#
# One line a suite, the failing suites' own FAIL lines and any case left out as Linux-only, then
# the totals; non-zero when any failed.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ "$(uname -s)" = Darwin ]; then
    command -v brew >/dev/null 2>&1 || { echo "run-unit: on macOS the suites need Homebrew's GNU tools (brew not found)" >&2; exit 2; }
    prefix=$(brew --prefix)
    missing=""
    for pkg in bash coreutils gnu-sed gnu-tar grep findutils gawk util-linux; do
        [ -d "${prefix}/opt/${pkg}" ] || missing="${missing} ${pkg}"
    done
    [ -z "$missing" ] || { echo "run-unit: missing Homebrew packages:${missing} (brew install${missing})" >&2; exit 2; }
    gnu=""
    for pkg in coreutils gnu-sed gnu-tar grep findutils gawk; do
        gnu="${gnu}${prefix}/opt/${pkg}/libexec/gnubin:"
    done
    PATH="${gnu}${prefix}/opt/util-linux/bin:${prefix}/opt/bash/bin:${PATH}"
    export PATH
fi

suites=()
if [ "$#" -gt 0 ]; then
    for s in "$@"; do
        case "$s" in
            */*) suites+=("$s") ;;
            *) suites+=("${ROOT}/tests/unit/${s}") ;;
        esac
    done
else
    suites=("${ROOT}"/tests/unit/*.sh)
fi

pass=0
skipped=0
failed=()
for t in "${suites[@]}"; do
    name=$(basename "$t")
    if out=$(bash "$t" 2>&1); then
        case "$out" in
            SKIP*) skipped=$((skipped + 1)); printf 'skip  %s  %s\n' "$name" "${out%%$'\n'*}" ;;
            *) pass=$((pass + 1)); printf 'ok    %s\n' "$name" ;;
        esac
        # A case left out on this system (tests/unit/lib/linux-only.sh) is said, never silent.
        printf '%s\n' "$out" | grep -E '^  SKIP' | sed 's/^/    /' || true
    else
        failed+=("$name")
        printf 'FAIL  %s\n' "$name"
        printf '%s\n' "$out" | grep -E 'FAIL' | head -20 | sed 's/^/      /'
    fi
done
printf '\n%s suites passed, %s skipped, %s failed\n' "$pass" "$skipped" "${#failed[@]}"
[ "${#failed[@]}" -eq 0 ] || { printf 'failed: %s\n' "${failed[*]}"; exit 1; }
