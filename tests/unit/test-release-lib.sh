#!/usr/bin/env bash
# Unit tests for release/release-lib.sh: the decisions .github/workflows/release.yml makes about
# a tag (pre-release or not, agreement with the release's prerelease flag, the branches it may be
# cut from, which tap formulae it moves) and the version the MCP server reports for it, plus the
# repo's own version files agreeing through that mapping. Pure functions: no network, no git, no
# docker or kubectl reached.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/release-lib-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH"
# shellcheck source=../../release/release-lib.sh
. "$AIDC_ROOT/release/release-lib.sh"

eq() { # desc want got
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}
yes_no() { if "$@" 2>/dev/null; then echo yes; else echo no; fi; }

echo "=== which tags are pre-releases ==="
eq "a beta"                         yes "$(yes_no release_is_prerelease v2.0.0-beta.1)"
eq "an rc without a dot"            yes "$(yes_no release_is_prerelease v1.3.1-rc1)"
eq "a dot-joined rc is one too, so it cannot move aidc.rb" yes "$(yes_no release_is_prerelease v2.0.0.rc1)"
eq "a release"                      no  "$(yes_no release_is_prerelease v2.0.0)"
eq "a release with build metadata"  no  "$(yes_no release_is_prerelease v1.9.11+b.1)"
eq "a beta with build metadata"     yes "$(yes_no release_is_prerelease v2.0.0-beta.1+b.1)"

echo "=== the tag and the release's prerelease flag agree ==="
eq "a beta published as a prerelease"      yes "$(yes_no release_check_prerelease_flag v2.0.0-beta.1 true)"
eq "a beta published as a full release is refused" no "$(yes_no release_check_prerelease_flag v2.0.0-beta.1 false)"
eq "...saying so" "tag v2.0.0-beta.1 is a pre-release; publish it as a GitHub prerelease" \
    "$(release_check_prerelease_flag v2.0.0-beta.1 false 2>&1)"
eq "a release marked prerelease is refused" no "$(yes_no release_check_prerelease_flag v2.0.0 true)"
eq "a release published as one"             yes "$(yes_no release_check_prerelease_flag v2.0.0 false)"
eq "a dry run (no release, no flag) checks nothing" yes "$(yes_no release_check_prerelease_flag v2.0.0-beta.1 "")"

echo "=== the branches a tag may be cut from ==="
eq "a release only from main"          "main"         "$(release_allowed_branches v2.0.0 | tr '\n' ' ' | sed 's/ $//')"
eq "a beta from main or develop"       "main develop" "$(release_allowed_branches v2.0.0-beta.1 | tr '\n' ' ' | sed 's/ $//')"

echo "=== which tap formulae a tag moves ==="
eq "a beta never moves aidc.rb; it starts its line's aidc@X.Y" "unversioned=0 versioned=1" \
    "$(release_formula_plan v2.0.0-beta.1 v1.9.10 "" 0)"
eq "a later beta replaces an earlier beta on aidc@X.Y" "unversioned=0 versioned=1" \
    "$(release_formula_plan v2.0.0-beta.2 v1.9.10 v2.0.0-beta.1 0)"
eq "a beta never replaces a release on aidc@X.Y" "unversioned=0 versioned=0" \
    "$(release_formula_plan v2.0.1-beta.1 v2.0.0 v2.0.0 0)"
eq "the release moves both, over its own beta" "unversioned=1 versioned=1" \
    "$(release_formula_plan v2.0.0 v1.9.10 v2.0.0-beta.1 0)"
eq "a hotfix to an older line leaves aidc.rb" "unversioned=0 versioned=1" \
    "$(release_formula_plan v1.9.11 v2.0.0 v1.9.10 0)"
eq "the first release, no tap yet" "unversioned=1 versioned=1" \
    "$(release_formula_plan v1.0.0 "" "" 0)"
eq "SKIP_UNVERSIONED holds aidc.rb" "unversioned=0 versioned=1" \
    "$(release_formula_plan v2.0.0 v1.9.10 "" 1)"
eq "the same release again re-renders aidc.rb" "unversioned=1 versioned=1" \
    "$(release_formula_plan v2.0.0 v2.0.0 v2.0.0 0)"

echo "=== the tag a formula pins ==="
printf 'class Aidc < Formula\n  url "https://github.com/pacepace/aidc/archive/refs/tags/v1.9.10.tar.gz"\n  sha256 "x"\n' \
    > "$SCRATCH/aidc.rb"
eq "read from its url line"  v1.9.10 "$(release_formula_tag "$SCRATCH/aidc.rb")"
eq "nothing for no formula"  ""      "$(release_formula_tag "$SCRATCH/none.rb")"
eq "the sha256 it pins, from its sha256 line" x "$(release_formula_sha "$SCRATCH/aidc.rb")"
eq "...nothing for no formula" "" "$(release_formula_sha "$SCRATCH/none.rb")"

echo "=== rendering a formula ==="
TMPL="$AIDC_ROOT/release/Formula/aidc@version.rb.tmpl"
SHA_A=$(printf 'a%.0s' $(seq 64)) SHA_B=$(printf 'b%.0s' $(seq 64)) SHA_C=$(printf 'c%.0s' $(seq 64))
eq "MAJOR.MINOR of a beta" 2.0 "$(release_major_minor v2.0.0-beta.3)"
eq "...of a release" 1.9 "$(release_major_minor v1.9.10)"
eq "...a tag that has none is refused" no "$(yes_no release_major_minor garbage)"
eq "a value with a character a template must not get is refused" no "$(yes_no release_check_value 'v1/../x')"
eq "...an empty one too" no "$(yes_no release_check_value '')"
eq "...a tag and a checksum pass" "yes yes" "$(yes_no release_check_value v2.0.0-beta.3) $(yes_no release_check_value "$SHA_A")"
release_formula_render "$TMPL" "$SCRATCH/r.rb" v1.9.10 "$SHA_A"
eq "the versioned template rendered: its class, tag and checksum" \
    "class AidcAT19 < Formula|  url \"https://github.com/pacepace/aidc/archive/refs/tags/v1.9.10.tar.gz\"|  sha256 \"${SHA_A}\"" \
    "$(grep -E '^class |^  url |^  sha256 ' "$SCRATCH/r.rb" | paste -sd'|' -)"
eq "...no placeholder left" "" "$(grep -o '__[A-Z_]*__' "$SCRATCH/r.rb")"
eq "...it installs the aidc command" yes "$(grep -q 'bin.install_symlink libexec/"scripts/aidc"' "$SCRATCH/r.rb" && echo yes || echo no)"
rm -f "$SCRATCH/r2.rb"
eq "a forbidden value renders nothing" "no no" \
    "$(yes_no release_formula_render "$TMPL" "$SCRATCH/r2.rb" v1.9.10 'x/e') $([ -e "$SCRATCH/r2.rb" ] && echo yes || echo no)"

echo "=== the older lines' formulae re-rendered (a fake tap) ==="
TAP="$SCRATCH/tap/Formula"
mkdir -p "$TAP"
# What the tap held before: aidc@1.9 from the old keg-only template (no aidc command), aidc@1.8
# likewise, this line's aidc@2.0 and the unversioned aidc.rb.
old_formula() { # file line safe tag sha
    printf 'class AidcAT%s < Formula\n  desc "AI Dev Connection %s"\n  url "https://github.com/pacepace/aidc/archive/refs/tags/%s.tar.gz"\n  sha256 "%s"\n  keg_only :versioned_formula\nend\n' \
        "$3" "$2" "$4" "$5" > "$1"
}
old_formula "$TAP/aidc@1.9.rb" 1.9 19 v1.9.10 "$SHA_A"
old_formula "$TAP/aidc@1.8.rb" 1.8 18 v1.8.3-rc.1 "$SHA_B"
old_formula "$TAP/aidc@2.0.rb" 2.0 20 v2.0.0-beta.2 "$SHA_C"
old_formula "$TAP/aidc.rb" "" "" v1.9.10 "$SHA_A"
eq "every other line's formula, with the tag and sha256 each pins; not this line's, not aidc.rb" \
    "$TAP/aidc@1.8.rb v1.8.3-rc.1 ${SHA_B}|$TAP/aidc@1.9.rb v1.9.10 ${SHA_A}" \
    "$(release_formula_others "$TAP" 2.0 | sort | paste -sd'|' -)"
eq "a release of the 1.9 line lists the others" \
    "$TAP/aidc@1.8.rb v1.8.3-rc.1 ${SHA_B}|$TAP/aidc@2.0.rb v2.0.0-beta.2 ${SHA_C}" \
    "$(release_formula_others "$TAP" 1.9 | sort | paste -sd'|' -)"
eq "an empty tap lists none" "" "$(release_formula_others "$SCRATCH/no-tap" 2.0)"
# What the workflow does with each: the current template, its own tag and checksum.
release_formula_others "$TAP" 2.0 > "$SCRATCH/others"
while read -r F T S; do release_formula_render "$TMPL" "$F" "$T" "$S"; done < "$SCRATCH/others"
eq "aidc@1.9 re-rendered still pins v1.9.10 at its own sha256, as AidcAT19" \
    "class AidcAT19 < Formula|  url \"https://github.com/pacepace/aidc/archive/refs/tags/v1.9.10.tar.gz\"|  sha256 \"${SHA_A}\"" \
    "$(grep -E '^class |^  url |^  sha256 ' "$TAP/aidc@1.9.rb" | paste -sd'|' -)"
eq "...and now installs the aidc command, not keg-only" "yes no" \
    "$(grep -q 'bin.install_symlink' "$TAP/aidc@1.9.rb" && echo yes || echo no) $(grep -q keg_only "$TAP/aidc@1.9.rb" && echo yes || echo no)"
eq "aidc@1.8 still pins its rc at its own sha256" "v1.8.3-rc.1 ${SHA_B}" \
    "$(release_formula_tag "$TAP/aidc@1.8.rb") $(release_formula_sha "$TAP/aidc@1.8.rb")"
eq "this line's formula is not touched by it" yes "$(grep -q keg_only "$TAP/aidc@2.0.rb" && echo yes || echo no)"
eq "...nor aidc.rb" yes "$(grep -q keg_only "$TAP/aidc.rb" && echo yes || echo no)"
eq "re-rendering again changes nothing" "" \
    "$(cp "$TAP/aidc@1.9.rb" "$SCRATCH/before.rb"; release_formula_others "$TAP" 2.0 | while read -r F T S; do release_formula_render "$TMPL" "$F" "$T" "$S"; done; diff "$SCRATCH/before.rb" "$TAP/aidc@1.9.rb")"

echo "=== a formula in the tap that cannot be read is refused ==="
BAD="$SCRATCH/bad/Formula"
mkdir -p "$BAD"
old_formula "$BAD/aidc@1.9.rb" 1.9 19 v1.9.10 "$SHA_A"
old_formula "$BAD/aidc@1.7.rb" 1.7 17 'v1.7.0";system("x' "$SHA_A"
eq "a tag that is not one: refused, nothing listed" "no" "$(yes_no release_formula_others "$BAD" 2.0)"
eq "...naming the file" yes "$({ release_formula_others "$BAD" 2.0 2>&1 >/dev/null || true; } | grep 'aidc@1.7.rb: the tag it pins cannot be read' >/dev/null && echo yes || echo no)"
eq "...and printing nothing (no formula half re-rendered)" "" "$(release_formula_others "$BAD" 2.0 2>/dev/null)"
old_formula "$BAD/aidc@1.7.rb" 1.7 17 v1.6.0 "$SHA_A"
eq "a tag of another line than its name's is refused (what it pins never changes line)" \
    "aidc@1.7.rb: pins v1.6.0, which is not of the 1.7 line" "$(release_formula_others "$BAD" 2.0 2>&1 >/dev/null)"
# shellcheck disable=SC2016  # a literal $(...): the checksum must never be one
old_formula "$BAD/aidc@1.7.rb" 1.7 17 v1.7.0 'abc$(id)'
eq "a sha256 that is not one is refused" \
    "aidc@1.7.rb: the sha256 it pins cannot be read (got 'abc\$(id)')" "$(release_formula_others "$BAD" 2.0 2>&1 >/dev/null)"
rm -f "$BAD/aidc@1.7.rb"; old_formula "$BAD/aidc@x.rb" x x v1.7.0 "$SHA_A"
eq "a file not named for a line is refused" "aidc@x.rb: not a formula of a major.minor line" \
    "$(release_formula_others "$BAD" 2.0 2>&1 >/dev/null)"

echo "=== the version the MCP server reports (PEP 440) ==="
eq "a release"            1.9.10       "$(release_python_version v1.9.10)"
eq "a beta"               2.0.0b1      "$(release_python_version v2.0.0-beta.1)"
eq "an rc with a dot"     2.0.0rc2     "$(release_python_version v2.0.0-rc.2)"
eq "an rc without one"    1.3.1rc1     "$(release_python_version v1.3.1-rc1)"
eq "a dot-joined rc"      2.0.0rc1     "$(release_python_version v2.0.0.rc1)"
eq "an alpha, no number"  2.0.0a0      "$(release_python_version v2.0.0-alpha)"
eq "build metadata as a local version" 2.0.0b1+sha.abc "$(release_python_version v2.0.0-beta.1+sha.abc)"
eq "a label with no PEP 440 form is refused" no "$(yes_no release_python_version v2.0.0-dev.1)"

echo "=== this repo's version files agree ==="
TAG="$(head -n1 "$AIDC_ROOT/VERSION")"
PY="$(release_python_version "$TAG")"
eq "mcp/pyproject.toml is VERSION in PEP 440 form" "$PY" \
    "$(sed -n 's/^version = "\(.*\)"$/\1/p' "$AIDC_ROOT/mcp/pyproject.toml" | head -n1)"
eq "mcp/src/aidc_mcp/__init__.py (what the server reports)" "$PY" \
    "$(sed -n 's/^__version__ = "\(.*\)"$/\1/p' "$AIDC_ROOT/mcp/src/aidc_mcp/__init__.py")"
eq "mcp/uv.lock" "$PY" \
    "$(grep -A1 '^name = "aidc-mcp"$' "$AIDC_ROOT/mcp/uv.lock" | sed -n 's/^version = "\(.*\)"$/\1/p')"

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
