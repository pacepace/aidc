#!/usr/bin/env bash
# Run the shell unit suites: all of tests/unit/*.sh, or the ones named.
#
#   tests/run-unit.sh                     every suite
#   tests/run-unit.sh test-k8s-sync.sh    the named ones (a name, or a path)
#   tests/run-unit.sh --jobs 4            so many at a time (default: one for each processor, at most 12)
#   tests/run-unit.sh --part 0/3          the first of three shares, which together are every suite (CI)
#   tests/run-unit.sh --list              names what it would run, and runs nothing
#
# The suites, like the code they test, are written for bash 4+ and a GNU userland (sed -i,
# stat -c, date -d, flock, timeout). A Linux host has both. On macOS this puts Homebrew's GNU
# tools and bash first on PATH, and says which package is missing when one is.
#
# One line a suite, the failing suites' own FAIL lines and any case left out as Linux-only, then
# the totals; non-zero when any failed. In CI a failing suite's whole output is shown.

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

die() { echo "run-unit: $*" >&2; exit 2; }
jobs=$(nproc 2>/dev/null || echo 4); [ "$jobs" -le 12 ] || jobs=12
part=0 parts=1 list=0 suites=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --jobs) jobs="${2:-}"; shift 2 || die "--jobs needs a number" ;;
        --part) part="${2%%/*}" parts="${2##*/}"; shift 2 || die "--part needs a share, as 0/3" ;;
        --list) list=1; shift ;;
        -*) die "unknown option: $1" ;;
        */*) suites+=("$1"); shift ;;
        *) suites+=("${ROOT}/tests/unit/$1"); shift ;;
    esac
done
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "--jobs needs a number"
[[ "$part" =~ ^[0-9]+$ && "$parts" =~ ^[1-9][0-9]*$ ]] && [ "$part" -lt "$parts" ] || die "--part needs a share, as 0/3"
# The longest first, so that none is left running alone at the end, and the shares come out even.
if [ "${#suites[@]}" -eq 0 ]; then
    while IFS= read -r t; do suites+=("$t"); done < <(wc -c "${ROOT}"/tests/unit/*.sh | grep -v ' total$' | sort -k1,1rn -k2 | sed 's/^ *[0-9]* //')
fi
mine=()
for i in "${!suites[@]}"; do [ $((i % parts)) -ne "$part" ] || mine+=("${suites[$i]}"); done
[ "${#mine[@]}" -gt 0 ] || die "no suite to run"
if [ "$list" = 1 ]; then printf '%s\n' "${mine[@]##*/}"; exit 0; fi

OUT=$(mktemp -d) || exit 2
trap 'rm -rf "$OUT"' EXIT
trap 'exit 130' INT TERM
# Passed, never exported: a suite's own variable of that name would then be in every program's environment.
# shellcheck disable=SC2016  # expanded by the shell that runs the suite
printf '%s\0' "${mine[@]}" | xargs -0 -P "$jobs" -I{} bash -c '
    n=$(basename "$2"); bash "$2" > "$1/$n.log" 2>&1 < /dev/null; echo $? > "$1/$n.rc"; printf "." >&2' _ "$OUT" {}
printf '\n' >&2

pass=0
skipped=0
failed=()
for t in "${mine[@]}"; do
    name=$(basename "$t")
    out=$(cat "$OUT/$name.log" 2>/dev/null)
    # No answer is a failure: a suite that never ran must not pass for one that did.
    if [ "$(cat "$OUT/$name.rc" 2>/dev/null)" = 0 ]; then
        case "$out" in
            SKIP*) skipped=$((skipped + 1)); printf 'skip  %s  %s\n' "$name" "${out%%$'\n'*}" ;;
            *) pass=$((pass + 1)); printf 'ok    %s\n' "$name" ;;
        esac
        # A case left out on this system (tests/unit/lib/linux-only.sh) is said, never silent.
        printf '%s\n' "$out" | grep -E '^  SKIP' | sed 's/^/    /' || true
    else
        failed+=("$name")
        printf 'FAIL  %s\n' "$name"
        if [ "${CI:-}" = true ]; then printf '::group::%s\n%s\n::endgroup::\n' "$name" "$out"
        else printf '%s\n' "$out" | grep -E 'FAIL' | head -20 | sed 's/^/      /'; fi
    fi
done
printf '\n%s suites passed, %s skipped, %s failed\n' "$pass" "$skipped" "${#failed[@]}"
[ "${#failed[@]}" -eq 0 ] || { printf 'failed: %s\n' "${failed[*]}"; exit 1; }
