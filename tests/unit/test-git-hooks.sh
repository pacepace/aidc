#!/usr/bin/env bash
# Unit tests for the session's system git hooks (GIT-05), with real git: a push to a local path goes
# through and every other is refused, judged by the URL git resolved, not the one typed; and a
# repo's own hooks run, though the system core.hooksPath hides them from git.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored); no network is reached
# (the refused pushes stop at the hook, or are given to it directly).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/git-hooks-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/hooks" "$SCRATCH/home"
HOOK="$SCRATCH/hooks/pre-push"
cp "$AIDC_ROOT/.devcontainer/pre-push-hook.sh" "$HOOK"; cp "$AIDC_ROOT/.devcontainer/repo-hook.sh" "$SCRATCH/hooks/repo-hook"
chmod +x "$HOOK" "$SCRATCH/hooks/repo-hook"
sh "$AIDC_ROOT/.devcontainer/install-git-hooks.sh" "$SCRATCH/hooks"
# The system config, as the image has it: it reaches the receiving side of a push too.
export HOME="$SCRATCH/home" GIT_CONFIG_SYSTEM="$SCRATCH/sysgit"
git config --system core.hooksPath "$SCRATCH/hooks"
git config --global user.name t; git config --global user.email t@example.com
unset AIDC_GIT_REQUESTS

assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}

git init -q --bare "$SCRATCH/origin.git"
git init -q "$SCRATCH/work"
cd "$SCRATCH/work" || exit 1
git commit -q --allow-empty -m x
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

echo "=== a repo's own hooks run ==="
# own <repo git dir> <hook> <body>
own() { printf '#!/bin/sh\n%s\n' "$3" > "$1/hooks/$2"; chmod +x "$1/hooks/$2"; }
W="$SCRATCH/work/.git" B="$SCRATCH/origin.git" SAW="$SCRATCH/saw"
own "$W" pre-commit 'exit 1'
assert_eq "a pre-commit that refuses stops the commit" 1 "$(git commit -q --allow-empty -m y >/dev/null 2>&1; echo $?)"
assert_eq "...and --no-verify skips it, as anywhere" 0 "$(git commit -q --no-verify --allow-empty -m y >/dev/null 2>&1; echo $?)"
git worktree add -q "$SCRATCH/linked" -b linked
assert_eq "...in a linked worktree too" 1 "$(git -C "$SCRATCH/linked" commit -q --allow-empty -m y >/dev/null 2>&1; echo $?)"
chmod -x "$W/hooks/pre-commit"
assert_eq "one that is not executable is not run, as git has it" 0 "$(git commit -q --allow-empty -m y >/dev/null 2>&1; echo $?)"
own "$W" commit-msg "cat \"\$1\" > '$SAW'"
git commit -q --allow-empty -m "the message"
assert_eq "a hook gets its arguments" "the message" "$(cat "$SAW")"
own "$B" pre-receive 'exit 1'
out=$(git push "$B" HEAD:refs/heads/no 2>&1)
assert_eq "a local origin's pre-receive refuses a push" "yes" \
    "$(case "$out" in *'pre-receive hook declined'*) echo yes ;; *) echo "$out" ;; esac)"
own "$B" pre-receive "cat > '$SAW'"
git push -q "$B" HEAD:refs/heads/yes 2>/dev/null
assert_eq "...and gets what is pushed on its input" "refs/heads/yes" "$(cut -d' ' -f3 "$SAW")"
rm "$B/hooks/pre-receive"
own "$W" pre-push "cat > '$SAW'; echo \"\$2\" >> '$SAW'"
git push -q "$B" HEAD:refs/heads/own 2>/dev/null
assert_eq "the repo's pre-push runs on a push aidc allows, with its input and arguments" "HEAD $B" \
    "$(cut -d' ' -f1 "$SAW" | paste -sd' ' -)"
own "$W" pre-push 'exit 1'
assert_eq "...and can refuse it" "1" "$(git push -q "$B" HEAD:refs/heads/own2 >/dev/null 2>&1; echo $?)"
own "$W" pre-push "echo ran > '$SAW.net'; exit 0"
assert_eq "...but a network push is refused before it, which never runs" "1 no" \
    "$(ask https://github.com/o/r.git) $([ -e "$SAW.net" ] && echo yes || echo no)"
git init -q "$SCRATCH/live"; git -C "$SCRATCH/live" config receive.denyCurrentBranch updateInstead
rm -f "$W/hooks/pre-push"; echo data > f; git add f; git commit -q -m f
git push -q "$SCRATCH/live" "HEAD:refs/heads/$(git -C "$SCRATCH/live" symbolic-ref --short HEAD)" 2>/dev/null
assert_eq "a push into a checked-out branch still updates its files (no push-to-checkout here)" data "$(cat "$SCRATCH/live/f" 2>/dev/null)"

echo
echo "git hooks: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
