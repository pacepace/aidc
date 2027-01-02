#!/usr/bin/env bash
# Every link in the README, the guides and the files that point to them leads to a file that is there, and to a heading it has.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
out=$(python3 tests/unit/lib/doc-links.py) || { echo "FAIL: the links could not be read"; echo "passed: 0  failed: 1"; exit 1; }
if printf '%s\n' "$out" | grep '^broken'; then echo "passed: 0  failed: 1"; exit 1; fi
n=${out##*$'\n'}; n=${n%% *}
[ "$n" -ge 40 ] || { echo "FAIL: only $n links read"; echo "passed: 0  failed: 1"; exit 1; }
echo "passed: 1  failed: 0"
