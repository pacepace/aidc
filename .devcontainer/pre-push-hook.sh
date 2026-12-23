#!/usr/bin/env bash
# aidc system pre-push hook (GIT-05): blocks every push inside the dev container but one to a
# local path (a test's own bare repo, say). There is no environment toggle to bypass this from inside
# the container. Where the user has a git container (AIDC_GIT_REQUESTS is its request folder),
# it pushes: gh asks it.

# $2 is the URL git pushes to, after insteadOf and pushInsteadOf, so a local-looking name cannot
# stand for a network one. Only what git can read no other way than as a path: not a bare name,
# nor host:path, nor <helper>::<address>.
case "${2:-}" in
    /*|./*|../*|file://*)
        AIDC_HOOK_NAME=pre-push exec "$(dirname -- "$0")/repo-hook" "$@" ;; # the repo's own, then
esac
echo "aidc: git push is disabled inside the dev container." >&2
if [ -n "${AIDC_GIT_REQUESTS:-}" ]; then
    echo "aidc: ask the user's git container instead: \`gh pr create\` pushes this branch and opens" >&2
    echo "aidc: the pull request; \`gh aidc push\` only pushes. In ask mode the user approves first." >&2
else
    echo "aidc: review and push from the host machine (or the user runs aidc git setup and creates" >&2
    echo "aidc: this session again, to have the git container push)." >&2
fi
exit 1
