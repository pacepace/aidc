---
schema: 1
type: feature
scope: session-fetch
date: 2026-12-15
title: a session asks the git container for a fetch, and is told how git works where it runs
closes: [pacepace/aidc#117]
---
`gitctl/git-requests.sh`: a new request action, `fetch`. Checked as every request is (the repo
a working copy on the user's disk, its origin on GitHub), run when taken in every mode, as the
pull request reads are, with `gitctl fetch <repo> --expect-repo <slug> --asked-by <id>`; its
result says where origin's branches now are, or carries gitctl's refusal.

`.devcontainer/gh-standin.sh`: `gh aidc fetch` writes that request for the working copy the
session is in, waits as a read does and prints the result. Listed in `gh --help` and in the
refusal of a command the stand-in does not do.

`gitctl/gitctl.sh`: on Docker the verbs that write a working copy (`fetch`, `tidy`, `unpushed`)
hop to `gitwc` for the request holder as they already did for the agent. The holder cannot
write a working copy whose files are not group-writable either, so there its fetch would fail
at the import, as the tidy it runs after a merge did. The sudo rule for it was there. Checked
in real containers on Docker, old image and new, as the holder's user: the old runs the verb
as itself, the new through `sudo -u gitwc`, and the verb completes. (On the host used, the
user's files are group-writable, so the old image's write succeeded there; the failure is on
hosts where they are not.)

`.devcontainer/git-credential-aidc.sh` (new), named in the dev image's system git config for
`https://github.com`: when GitHub asks for a login it gives git none and says on stderr that a
session holds none by design, and to use `gh aidc fetch` (or, with no git container, that the
user fetches on the host). A public repo never reaches it.

`.devcontainer/session-CLAUDE.md` (new), installed as `/etc/claude-code/CLAUDE.md` in the dev
image: the session's managed instructions, about git only. A test holds each command it names
to the stand-in's own `gh --help`.

The smoke suite holds the real path on both backends' harnesses: the holder's `gitctl unpushed`
is traced switching to `gitwc` on Docker, and in a real session `gh aidc fetch` is run at once
in ask mode, a login asked of the session's git names it, and the managed instructions are in
the image. Run on images built from this branch the suite passes; on the released images those
four checks fail. `gh aidc fetch` waits as a change does, since a fetch can be slow, and its
"try again" advice is only for a request the holder never took.

GIT-02 is amended (owner ruling 2026-12-15): the session's own git still reaches nothing.

Seen live 2026-12-15: a cluster session's agent took its failed fetch for broken auth and asked
for GitHub access to be repaired. Checked on that cluster before the change: the holder's user
runs `gitctl fetch` on a working copy there and the session sees origin's new commits.

## Consumer note
After updating: `aidc rebuild`, then `aidc git setup` (the git container takes fetch requests
only from the new image) and `aidc upgrade <session>` (the session's `gh`, the message and the
instructions are in its image). In a session, `gh aidc fetch` where you would run `git fetch`.
Every session's Claude now reads a short managed note about git at start.
