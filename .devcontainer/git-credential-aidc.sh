#!/bin/sh
# git-credential-aidc: what git runs in an aidc session when GitHub asks for a login (the image's
# system git config names it for https://github.com). A session holds none, by design, so a
# fetch, pull or clone of a private repository fails; without this the only words are git's own
# "could not read Username", which read as a login to repair. It gives git no credential (git
# goes on to fail as before) and says on stderr what to do instead. A public repository never
# gets here: GitHub asks for no login.
[ "${1:-}" = get ] || exit 0
cat >/dev/null
{
    echo "aidc: this session holds no GitHub login (by design), so git cannot fetch, pull or clone a"
    echo "aidc: private repository itself."
    if [ -n "${AIDC_GIT_REQUESTS:-}" ]; then
        echo "aidc: in a working copy, \`gh aidc fetch\` has the user's git container fetch origin into it;"
        echo "aidc: then merge or rebase from origin/<branch> as usual. A repository not on this disk yet"
        echo "aidc: is added by the user (aidc repo add)."
    else
        echo "aidc: the user fetches on the host machine (or runs aidc git setup and creates this session"
        echo "aidc: again, to have the git container fetch: gh aidc fetch)."
    fi
} >&2
exit 0
