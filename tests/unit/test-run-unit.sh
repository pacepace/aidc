#!/usr/bin/env bash
# tests/run-unit.sh: the shares CI runs are every suite once, and a failing suite fails the run.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; RUN="$ROOT/tests/run-unit.sh"
pass=0 fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); printf 'FAIL: %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

every=$(cd "$ROOT/tests/unit" && printf '%s\n' *.sh | sort)
is "with no share, every suite" "$every" "$(bash "$RUN" --list | sort)"
is "three shares are every suite, each once" "$every" "$(for k in 0 1 2; do bash "$RUN" --list --part "$k/3"; done | sort)"
bash "$RUN" --list --part 3/3 >/dev/null 2>&1; is "there is no fourth of three" 2 "$?"

printf 'echo "passed: 1"\n' > "$T/good.sh"; printf 'echo "FAIL: the thing"; exit 1\n' > "$T/bad.sh"
out=$(CI='' bash "$RUN" --jobs 2 "$T/good.sh" 2>/dev/null); is "a passing suite passes" "0 1 suites passed, 0 skipped, 0 failed" "$? ${out##*$'\n'}"
out=$(CI='' bash "$RUN" --jobs 2 "$T/good.sh" "$T/bad.sh" 2>/dev/null); is "a failing one fails the run" "1 failed: bad.sh" "$? ${out##*$'\n'}"
is "...and its reason is shown" 1 "$(printf '%s\n' "$out" | grep -c 'FAIL: the thing')"
printf 'compgen -e | grep -vE "^(_|SHLVL|PWD|OLDPWD)$" | sort > "%s/has"\n' "$T" > "$T/env.sh"; compgen -e | grep -vE '^(_|SHLVL|PWD|OLDPWD)$' | sort > "$T/had"
bash "$RUN" "$T/env.sh" >/dev/null 2>&1; is "a suite gets no variable of the runner's" "" "$(comm -13 "$T/had" "$T/has")"
bash "$RUN" "$T/gone.sh" >/dev/null 2>&1; is "one that is not there fails the run" 1 "$?"
printf 'passed: %s  failed: %s\n' "$pass" "$fail"; [ "$fail" -eq 0 ]
