#!/usr/bin/env bash
# Unit tests for the session's pre-push hook (GIT-05): with real git, a push to a local path goes
# through and every other is refused, judged by the URL git resolved, not the one typed.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored); no network is reached
# (the refused pushes stop at the hook, or are given to it directly).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/pre-push-hook-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT INT TERM
mkdir -p "$SCRATCH/hooks" "$SCRATCH/home"
HOOK="$SCRATCH/hooks/pre-push"
cp "$AIDC_ROOT/.devcontainer/pre-push-hook.sh" "$HOOK" && chmod +x "$HOOK"
export HOME="$SCRATCH/home" GIT_CONFIG_NOSYSTEM=1
unset AIDC_GIT_REQUESTS

assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}

git init -q --bare "$SCRATCH/origin.git"
git init -q "$SCRATCH/work"
cd "$SCRATCH/work" || exit 1
git config core.hooksPath "$SCRATCH/hooks"
git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m x
# push <url> [git options...]: "pushed" when the branch (its own: this runs in a subshell, so it is
# named by that) reached the bare repo, else "refused" when
# the hook said so, else what git said.
push() {
    local url="$1" out b="b$BASHPID"; shift
    out=$(git "$@" push "$url" "HEAD:refs/heads/$b" 2>&1)
    if git -C "$SCRATCH/origin.git" rev-parse -q --verify "refs/heads/$b" >/dev/null; then echo pushed
    else case "$out" in *"git push is disabled"*) echo refused ;; *) echo "$out" ;; esac; fi
}
ask() { "$HOOK" origin "$1" </dev/null >/dev/null 2>&1; echo $?; }

echo "=== a local path goes through ==="
assert_eq "an absolute path" pushed "$(push "$SCRATCH/origin.git")"
assert_eq "a relative one" pushed "$(push ../origin.git)"
assert_eq "a file:// URL" pushed "$(push "file://$SCRATCH/origin.git")"
git remote add origin "$SCRATCH/origin.git"
assert_eq "a remote's name for one" pushed "$(push origin)"

echo "=== what counts is where git would push ==="
assert_eq "a network name git rewrites to a local path" pushed \
    "$(push https://host.example/origin.git -c "url.$SCRATCH/.insteadOf=https://host.example/")"
# A transport that lists no refs and takes none: git gets as far as the hook, with no network.
mkdir -p "$SCRATCH/bin"
printf '#!/bin/sh\nwhile read -r l; do case "$l" in capabilities) printf "push\\n\\n" ;; list*) echo ;; "") exit 0 ;; esac; done\n' > "$SCRATCH/bin/git-remote-far"
chmod +x "$SCRATCH/bin/git-remote-far"
PATH="$SCRATCH/bin:$PATH"
assert_eq "a local-looking path git rewrites to another transport" refused \
    "$(push /fake/origin.git -c "url.far://host.example/.pushInsteadOf=/fake/")"

echo "=== everything else is refused ==="
for u in https://github.com/o/r.git ssh://git@github.com/o/r.git git@github.com:o/r.git github.com:o/r.git \
    git://host.example/r aidc::https://github.com/o/r 'ext::sh -c x' file:x File://x bare-name .hidden "" ; do
    assert_eq "'$u'" 1 "$(ask "$u")"
done
assert_eq "no URL at all" 1 "$("$HOOK" </dev/null >/dev/null 2>&1; echo $?)"

echo
echo "pre-push hook: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
