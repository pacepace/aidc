#!/usr/bin/env bash
# Unit tests for the own-branch mode when someone else merges the base into a session's branch on
# GitHub ("Update branch"; GIT-09): the branch stays the session's when that is all that happened
# to it, and any other change still ends that. The request holder (gitctl/git-requests.sh) and
# gitctl are the real ones, on real git; a folder of bare repos stands in for GitHub.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
GITCTL="$AIDC_ROOT/gitctl"
# shellcheck source=lib/linux-only.sh
. "$SCRIPT_DIR/lib/linux-only.sh"
linux_only_suite "gitctl's rules are about the git image's own filesystem, which another system lays out differently"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

S="$AIDC_ROOT/tests/scratch/gitctl-base-merge-$$"
export GIT_CEILING_DIRECTORIES="$AIDC_ROOT" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
PASS=0 FAIL=0
trap 'rm -rf "$S"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
umask 022
assert_eq() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }

F="$S/forge" R="$S/forge/o/r.git" W="$S/work" REQ="$S/req"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$S/bin"
mkdir -p "$S/bin" "$S/cred" "$S/added" "$F/o" "$REQ"; mkdir -m 0700 "$S/store"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/gh"; chmod +x "$S/bin/gh"
AIDC_GITCTL_REAL_GIT=$(command -v git)
unset AIDC_GITCTL_ROLE AIDC_GIT_REPO_MODES
export AIDC_GITCTL_REAL_GIT AIDC_GITCTL_REAL_GH="$S/bin/gh" AIDC_GITCTL_CRED_HOME="$S/cred" AIDC_GITCTL_TEST_FORGE="$F" \
    AIDC_GITCTL_RUN_STORE="$S/store" AIDC_GITCTL_BUNDLE_DIR="$S/bundles" AIDC_GITCTL_ADDED_LIST="$S/added-repos" \
    AIDC_GIT_REQUESTS="$REQ" AIDC_GITREQ_GITCTL="$GITCTL/gitctl.sh" AIDC_GITREQ_DISK_ROOT="$S" AIDC_GIT_MODE=own-branch
w() { git -C "$W" -c user.name=A -c user.email=a@example.com "$@"; }
r() { git -C "$R" -c user.name=B -c user.email=b@example.com "$@"; }
git -c init.defaultBranch=main init -q --bare "$R"
git clone -q "$R" "$W" 2>/dev/null
printf 'first\n' > "$W/readme"; w add readme; w commit -q -m "first"; w push -q origin HEAD:main 2>/dev/null
echo o/r > "$S/added-repos"
bash "$GITCTL/gitctl.sh" clone o/r "$S/added" >/dev/null 2>&1
GR="$GITCTL/git-requests.sh"
A=$(printf 'a%.0s' $(seq 64)) B=$(printf 'b%.0s' $(seq 64))
printf '%s\n' "$A" | bash "$GR" register one >/dev/null; printf '%s\n' "$B" | bash "$GR" register two >/dev/null
bash "$GR" once

# ask SESSION TOKEN BRANCH: its request to push; the state in GOT, the message in SAID
ask() {
    local id; id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
    jq -n --arg id "$id" --arg s "$1" --arg t "$2" --arg b "$3" --arg r "$W" \
        '{version: 1, id: $id, session: $s, action: "push", repo: $r, worktree: $r, branch: $b, token: $t}' > "$REQ/requests/$id.json"
    bash "$GR" once >/dev/null 2>&1
    GOT=$(jq -r .state "$REQ/results/$id.json") SAID=$(jq -r .message "$REQ/results/$id.json")
}
# The working copy: a branch of its own with one commit, pushed by session one; work done on it;
# what GitHub has taken in, as a session does before it pushes.
new() { w switch -q -C "$1" "$MAIN"; more "$1"; ask one "$A" "$1"; assert_eq "session one makes $1" "done" "$GOT"; }
more() { printf 'more\n' >> "$W/f-$1"; w add "f-$1"; w commit -q -m "Work on $1"; }
take() { w fetch -q origin "$1" && w merge -q -m "Take it in" FETCH_HEAD; }
# GitHub's side, by someone else. set_on BRANCH FILE TEXT: a commit that sets FILE.
tree_with() { # TREE FILE TEXT
    ( export GIT_INDEX_FILE="$S/idx"; rm -f "$S/idx"; r read-tree "$1"
      r update-index --add --cacheinfo "100644,$(printf '%s\n' "$3" | r hash-object -w --stdin),$2"; r write-tree )
}
set_on() { r update-ref "refs/heads/$1" "$(r commit-tree "$(tree_with "$1" "$2" "$3")" -p "$1" -m "Set $2")"; }
# merge_in BRANCH OTHER [FILE TEXT]: "Update branch" with OTHER; with FILE, the merge sets that too.
merge_in() {
    local t; t=$(r merge-tree --write-tree "$1" "$2" | head -n1)
    [ $# = 2 ] || t=$(tree_with "$t" "$3" "$4")
    r update-ref "refs/heads/$1" "$(r commit-tree "$t" -p "$1" -p "$2" -m "Merge branch '$2' into $1")"
}
MAIN=$(r rev-parse main)
r merge-tree --write-tree main main >/dev/null 2>&1 \
    || { echo "SKIP: git $(git version | cut -d' ' -f3) has no merge-tree --write-tree (2.38, which the git image has)"; exit 0; }

echo "=== only the base merged in: still the session's ==="
new upd; set_on main base1 one; merge_in upd main; more upd
ask one "$A" upd
assert_eq "a push that has not taken the merge in fails, and says to" "failed yes" "$GOT $(case "$SAID" in *"merge origin's first"*) echo yes ;; *) echo "$SAID" ;; esac)"
take upd; ask one "$A" upd
assert_eq "...and goes once it has, with nobody asked" "done $(w rev-parse upd)" "$GOT $(r rev-parse upd)"
more upd; ask one "$A" upd; assert_eq "...and so does the next one" "done" "$GOT"
set_on main base2 two; merge_in upd main; set_on main base3 three; merge_in upd main; take upd; more upd
ask one "$A" upd; assert_eq "two such merges in a row change nothing" "done" "$GOT"
set_on main base4 four; merge_in upd main; set_on main base5 five; take upd; more upd
ask one "$A" upd; assert_eq "nor does a base that has moved on since the merge" "done" "$GOT"
r update-ref refs/heads/develop main; set_on develop dev1 one; merge_in upd develop; take upd; more upd
ask one "$A" upd; assert_eq "develop is a base too" "done" "$GOT"
r update-ref refs/heads/trunk main; r symbolic-ref HEAD refs/heads/trunk; set_on trunk trunk1 one; merge_in upd trunk; take upd; more upd
ask one "$A" upd; assert_eq "and so is the default branch, whatever its name" "done" "$GOT"
r symbolic-ref HEAD refs/heads/main
merge_in upd main; take upd; more upd
AIDC_GIT_MODE=rules ask one "$A" upd; assert_eq "in rules mode it goes, as any branch does" "done" "$GOT"
more upd; ask one "$A" upd; assert_eq "...and is the session's own afterwards" "done" "$GOT"
more upd; ask two "$B" upd; assert_eq "another session's push of it still waits" pending "$GOT"

echo ""
echo "=== anything else: no longer the session's ==="
waits() { take "$2"; more "$2"; ask one "$A" "$2"; assert_eq "$1 waits" pending "$GOT"; }
new added; set_on main b6 x; merge_in added main extra "slipped in"
waits "a merge of the base that adds a file" added
AIDC_GIT_MODE=rules ask one "$A" added; more added; ask one "$A" added
assert_eq "...and after a push in rules mode it is still not the session's" pending "$GOT"
new changed; set_on main b7 x; merge_in changed main b7 "not what the base has"
waits "a merge that changes what the base brought" changed
new conflict; set_on main f-conflict theirs; merge_in conflict main f-conflict "by hand"
waits "a merge whose conflict somebody resolved" conflict
new side; r update-ref refs/heads/other main; set_on other b8 x; merge_in side other
waits "a merge of a branch that is no base" side
new ontop; set_on main b9 x; merge_in ontop main; set_on ontop b10 x
waits "a commit on top of such a merge" ontop
new under; set_on under b11 x; set_on main b12 x; merge_in under main
waits "a commit under such a merge" under
new swapped; set_on main b13 x
r update-ref refs/heads/swapped "$(r commit-tree "$(r merge-tree --write-tree main swapped | head -n1)" -p main -p swapped -m "Merge")"
waits "the branch merged into the base" swapped
new three; set_on main b14 x; r update-ref refs/heads/other main; set_on other b15 x
r update-ref refs/heads/three "$(r commit-tree "$(r merge-tree --write-tree three main | head -n1)" -p three -p main -p other -m "Merge")"
waits "a merge of three" three

new unsure; set_on main b16 x; merge_in unsure main; take unsure; more unsure
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" != --write-tree ] || exit 129; done\nexec %s "$@"\n' "$AIDC_GITCTL_REAL_GIT" > "$S/bin/git-old"; chmod +x "$S/bin/git-old"
AIDC_GITCTL_REAL_GIT="$S/bin/git-old" ask one "$A" unsure
assert_eq "a merge this git cannot check waits" pending "$GOT"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
