#!/bin/sh
# Runs the repo's own git hook of the name this is called by. The system core.hooksPath (GIT-05)
# makes git look for every hook in /etc/git-hooks and nowhere else, so a repo's own .git/hooks
# never ran, on the receiving side of a local push too. install-git-hooks.sh links it there under
# each hook's name; pre-push-hook.sh runs it once a push is allowed.
name="${AIDC_HOOK_NAME:-${0##*/}}"
unset AIDC_HOOK_NAME
# Where the hooks are: the repository's common dir, since a linked worktree's are its main one's.
# Worked out here where it can be: git runs several hooks a commit, and asking git each time made
# commits six times slower. git gives GIT_DIR to most hooks; without it, it starts them in the
# work tree's top, where .git is a folder unless this is a linked worktree or a submodule.
dir="${GIT_DIR:-.git}"
if [ ! -d "$dir" ] || [ ! -f "${dir}/HEAD" ] || [ -f "${dir}/commondir" ] || [ -n "${GIT_COMMON_DIR:-}" ]; then
    dir=$(git rev-parse --git-common-dir 2>/dev/null) || exit 0
fi
hook="${dir}/hooks/${name}"
[ -f "$hook" ] && [ -x "$hook" ] || exit 0
exec "$hook" "$@"
