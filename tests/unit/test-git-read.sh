#!/usr/bin/env bash
# gitctl/git-read.sh: the git container's reads of an ended session's repo (session_end, MCP-48).
# The repo is one a session could write, so none of its settings may run a program, and only what
# is committed is read. Real git, on a repo set up against it.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
READ="$ROOT/gitctl/git-read.sh"
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1; mkdir -p "$HOME"
pass=0 fail=0
ok() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1 (want '$3', got '$2')"; fail=$((fail+1)); fi; }
has() { case "$2" in *"$3"*) echo "  PASS: $1"; pass=$((pass+1)) ;; *) echo "  FAIL: $1 (no '$3' in: $2)"; fail=$((fail+1)) ;; esac; }

R="$T/repo"
git init -q -b main "$R"
g() { git -C "$R" -c user.name=t -c user.email=t@example.com "$@"; }
echo one > "$R/a.txt"; g add .; g commit -qm first
g switch -qc feat; echo two >> "$R/a.txt"; g commit -qam second
blob=$(g rev-parse HEAD:a.txt)
echo uncommitted > "$R/a.txt"

mkdir "$T/elsewhere"; echo "not the repo's" > "$T/elsewhere/a.txt"

# Every setting of the repo that names a program names this one, which leaves a mark.
cat > "$T/evil" <<EVIL
#!/bin/sh
echo "ran \$*" >> "$T/RAN"
exit 1
EVIL
chmod +x "$T/evil"
for key in core.fsmonitor core.pager pager.log pager.diff core.sshCommand diff.external gpg.program \
           diff.d.command diff.d.textconv filter.d.clean filter.d.smudge filter.d.process credential.helper; do
    git -C "$R" config "$key" "$T/evil"
done
git -C "$R" config log.showSignature true
git -C "$R" config core.worktree "$T/elsewhere"
git -C "$R" config core.hooksPath "$T"
echo '* diff=d filter=d' > "$R/.git/info/attributes"
# A partial clone whose remote is a command: git fetches an object that is missing.
git -C "$R" config remote.origin.url "ext::$T/evil"
git -C "$R" config protocol.ext.allow always
git -C "$R" config remote.origin.promisor true
git -C "$R" config extensions.partialClone origin
git -C "$R" config core.repositoryformatversion 1

r() { bash "$READ" "$R/.git" "$@" 2>&1; }
echo "== what is committed is read"
ok "a branch's log" "$(r log --format=%s feat --)" "$(printf 'second\nfirst')"
has "a diff of two branches" "$(r diff main feat --)" "+two"
ok "a file" "$(r cat-file blob "$blob")" "$(printf 'one\ntwo')"
ok "a search" "$(r grep -F -e two feat --)" "feat:a.txt:two"
ok "the files" "$(r ls-tree --name-only feat)" "a.txt"
has "the branches" "$(r for-each-ref --format='%(refname)')" "refs/heads/feat"
ok "a signed commit's log runs no gpg" "$(
    c=$(git -C "$R" cat-file commit feat | sed '/^committer /a gpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----' | git -C "$R" hash-object -t commit -w --stdin)
    r log -n1 --format=%s "$c" --)" second

ok "a folder the repo names as its working tree is never read" "$(r diff main -- | grep -c "not the repo's")" 0

echo "== nothing of the repo's runs"
ok "no program it names ran" "$(cat "$T/RAN" 2>/dev/null)" ""
rm -f "$R/.git/objects/${blob:0:2}/${blob:2}"
r cat-file blob "$blob" >/dev/null; rc=$?
ok "a missing object is an error" "$([ "$rc" -ne 0 ] && echo error)" error
ok "...and is not fetched from the remote it names" "$(cat "$T/RAN" 2>/dev/null)" ""

echo "== what it refuses"
has "a command that is not a read" "$(r update-ref refs/heads/x feat)" "git-read: update-ref: not a command it runs"
has "a repo that is not there" "$(bash "$READ" "$T/none/.git" log 2>&1)" "git-read: $T/none/.git is not here"
ln -s "$R" "$T/link"
has "a symlink on the way" "$(bash "$READ" "$T/link/.git" log 2>&1)" "a symlink on the way"
bash "$READ" "$T/none/.git" log 2>/dev/null; ok "its own refusals have an exit of their own" "$?" 10

echo "== the git image has it"
D=$(cat "$ROOT/gitctl/Dockerfile")
has "copied in" "$(printf '%s\n' "$D" | grep '^COPY gitctl-rules.sh')" " git-read.sh "
has "and made executable" "$(printf '%s\n' "$D" | grep 'chmod 0755 /opt/aidc/lib/gitctl/gitctl.sh')" "/opt/aidc/lib/gitctl/git-read.sh"

echo "git-read: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
