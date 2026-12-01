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
trap 'rm -rf "$SCRATCH"' EXIT INT TERM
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
