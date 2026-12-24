#!/usr/bin/env bash
# git-read GIT-DIR GIT-ARGS...: one read of a repo by commit, for aidc's MCP server once the
# session that worked in it has ended (session_end, MCP-48). Run as the agent (git), which holds
# no login.
#
# The repo is one sandboxed sessions could write, its settings included, so git runs as it does
# for every working copy here (gitctl_agent_git, gitctl-rules.sh: no hook, filter, monitor or
# transport of the repo's), with no signature check (log.showSignature would run the repo's
# gpg.program) and an empty folder for a work tree, whatever core.worktree says: only what is
# committed is read. A command that can show a diff gets --no-ext-diff and --no-textconv here, and
# only the reading commands the server uses run at all (mcp/src/aidc_mcp/repo.py).
#
# A line starting "git-read: " on stderr says the repo cannot be read here.
set -u

lib=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
# shellcheck source=gitctl-rules.sh
. "$lib/gitctl-rules.sh"
die() { printf 'git-read: %s\n' "$1" >&2; exit 10; }

[ $# -ge 2 ] || die "usage: git-read <git dir> <git command> [<arguments>]"
dir="$1" cmd="$2"; shift 2
case "$cmd" in
    diff|log) set -- --no-ext-diff --no-textconv "$@" ;;
    grep) set -- --no-textconv "$@" ;;
    cat-file|for-each-ref|ls-tree|rev-parse) ;;
    *) die "${cmd}: not a command it runs" ;;
esac
real=$(realpath -e -- "$dir" 2>/dev/null) || die "${dir} is not here"
[ "$real" = "$dir" ] || die "${dir}: a symlink on the way (it is ${real})"
if [ ! -r "$dir/HEAD" ] || [ ! -r "$dir/objects" ] || [ ! -x "$dir/objects" ]; then
    die "${dir} cannot be read by the git container"
fi
if [ "$lib" = /opt/aidc/lib/gitctl ]; then GIT=/usr/bin/git; else GIT=$(command -v git); fi
empty=$(mktemp -d) || die "cannot make a folder"
trap 'rm -rf -- "$empty"' EXIT
cd -- "$empty" || die "cannot enter ${empty}"
gitctl_agent_git "$GIT" -c log.showSignature=false -c core.pager=cat -c submodule.recurse=false \
    --no-pager --literal-pathspecs --git-dir="$dir" --work-tree="$empty" "$cmd" "$@"
