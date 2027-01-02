# Pushes and pull requests

## The git container: pushes and PRs for your sessions

Sessions cannot push. One git container per user does, on either backend: it holds your GitHub
login where its own agent cannot read it, and pushes and opens and merges pull requests by its
rules (fast-forward pushes only, never a force push, never `main`, `master`, `develop` or the
default branch directly, merge commits only, no commit or PR text with AI attribution).
Design: [docs/design-12-kubernetes.md](../design-12-kubernetes.md), "Git".

**Set it up once.** `aidc git start` starts it: on Docker the container `aidc-git-dev`, beside
your sessions, behind its own proxy that reaches public addresses only (DNS through Quad9); in a
cluster a `git` Deployment in your namespace (after `aidc user add`). Safe to run again: it
restarts the container on the current image, and keeps its volumes (your login, its home, its
private copies of your repos), and registers your sessions with it (below, **Modes**). `aidc git
status` says whether it runs and is logged in, the git mode, how many requests wait (or why its
request watcher cannot take any), and how much its copies take ("unknown" when it cannot be
asked). `aidc git log` shows what it changed on GitHub (pushes, pull requests opened, merged and
commented on, branches deleted, protections added: when, which repo, branch or PR and commit,
and which session request asked, or "direct"), from a log kept where its agent cannot change it,
capped so it never piles up.

**Log it in.** `aidc git login` logs it in to GitHub as you: a one-time code you approve in your
browser. Commits it makes show as you (your GitHub name; your public email, else GitHub's
noreply address for your account), unsigned. `aidc git logout` removes the login. Its agent (a
Claude of its own) needs its own Claude login: `aidc git attach` opens its terminal (window
`claude`, and a `shell`), where you log in as in any session; detach with Ctrl-b d. With
`aidc claude-token` set, the Docker git container takes that token as sessions do; with the
Claude account broker running (`aidc claude account add`), it uses the broker's active account
instead, from its next `aidc git start`.

**Add your repos.** Only repos you add reach GitHub through it:

- On Docker it works on your own working copies, never its own clones: `aidc repo add <path>`
  takes a working copy under your home whose origin is `https://github.com/<owner>/<name>` (to
  keep pushing over SSH yourself, set the SSH URL as the push URL only). The container sees it
  at the same path; nothing in it is re-owned or locked. `aidc repo remove <path|owner/name>`
  forgets it and never deletes your working copy.
- In a cluster `aidc repo add <github-url|owner/name> [--path P]` clones it onto your disk
  (default `/home/<user>/<name>`), an ordinary working copy shared by your sessions;
  `aidc repo remove` deletes the working copy only with `--delete-working-copy`, and not while
  anything in it is unpushed unless `--even-unpushed` is given too.

`aidc repo list` shows them. Behind each, the git container keeps a private copy of the GitHub
repo that only the user holding the login runs git in; commits move between the two as git
bundles, so nothing a session writes in a working copy (hooks, config, filters) runs where the
login is. Which repos are added is a list only `aidc repo add|remove` on your machine writes (and,
in a cluster, your MCP server for the repos you named in `mcp.repo_add`: none by default),
read-only in the git container (in a cluster the `git-repos` ConfigMap, on Docker
`~/.config/aidc/git-added/repos`): the git agent cannot add a repo itself, and gitctl acts on
no other. A repo added before that list existed is taken over by running `aidc repo add` again
(after `aidc git start`).

**How sessions ask.** A session works in its own worktree and branch inside an added repo
(`git -C <repo> worktree add -b <branch> <repo>/<folder> origin/HEAD`; on Docker the worktree
must be inside the working copy, and the session must have been created after `aidc git start`,
or created again, to get the request folder). Its `gh` is aidc's stand-in, not GitHub's CLI:
`gh pr create` (pushing the branch first), `gh aidc push`, `gh pr merge` (merge commit only),
`gh pr view`, `gh pr list` and `gh pr status` become requests the git container answers, so
`/prawduct:pr` and plain `gh pr create` work unchanged. GitHub issues work the same way:
`gh issue list|view|create|edit|comment|close|reopen` and `gh api` on the issue endpoints (what
prawduct's backlog uses) run at once, on repos you added, with no AI attribution, and never
delete, transfer or lock an issue. `gh aidc fetch` brings origin's branches into the working
copy, as `git fetch origin` would, at once and in every mode (it changes nothing on GitHub).
`git push` in a session fails and says to use `gh pr create` (a push to a local path, such as a test's own bare repo, works); a `git fetch`, `pull` or `clone`
of a private repo fails too, since a session holds no login, and says to use `gh aidc fetch`.
A session's Claude is told all this when it starts. The stand-in waits up to a minute for the answer, then prints
"requested; waiting for approval" with the request's id (`gh aidc request <id>` reads it later);
when the git container has not taken the request at all it says so instead, and fails.

**Approve or deny.** In the git mode `ask` (the default) each push, PR and merge waits for you:
`aidc git requests` lists them, `aidc git requests <id>` shows one (session, repo, branch and
the commit you approve, or for a merge the pull request's head commit: a branch or pull request
that moves after the request is refused), `aidc git approve
<id>` runs it, `aidc git deny <id> [why]` refuses it and the session reads why. Your git agent
also asks about each waiting request with its question tool, but it cannot approve or deny
anything: answered in its terminal, the question approves nothing. Once its question is
answered the agent reads the request's actual state (`git-requests show`): a decided request it
reports as shown, and one still waiting it reports as waiting for you to run
`aidc git approve <id>` or `aidc git deny <id> "<why>"`. An orchestrator's answer is carried out
by aidc's MCP server, and the agent then reports the result. Approvals happen only outside the git agent's reach (a user of their own in the git
container holds and decides requests), so text a session wrote can never talk the agent into
one. Reads (`gh pr view`, `gh pr list`) run at once. Requests and results are deleted after 30
days.

**Admin merge.** The git container acts as you, so a pull request it opens is yours, and GitHub
never counts its author's own review: where a base branch requires an approving review, nothing
it opens can be merged. When GitHub refuses a merge, the session is told what is missing: a review, a
check, or the base branch merged in first. A repo listed in `git.admin_merge` (owner/name, applied by `aidc git
start`) is in admin merge mode: a merge there always waits for you, in every git mode, and runs
with GitHub's administrator override, past the branch's protection, when you approve it with
`aidc git approve <id>`. Only that approves it: an orchestrator's answer through aidc's MCP
server is refused, and the request keeps waiting. Your GitHub login needs admin rights on the
repo for GitHub to take the override. The alternative is to require your CI checks on the
branch instead of a review, which keeps GitHub enforcing them.

**Who may approve.** An orchestrator that drives your MCP server may approve and deny your git
requests by answering the git agent's question. To keep that to people, set
`git.orchestrator_approve: false` and run `aidc git start`: the git container then refuses every
decision that comes through the MCP server (`git_approvals_off`), the request keeps waiting, and
`aidc git approve|deny` works as before for you and for everyone with a login to that aidc user.
The question still reaches the orchestrator, so it can tell you. `aidc git status` shows the
setting. With `--user <name>` it is one of that user's settings kept on the cluster (`aidc config
global edit --user <name>`). It holds for the MCP server aidc runs; the server can run programs in
the git container, so it is no barrier against a server that has itself been taken over.

**Modes.** Three, from the most asking to the least:

- `ask` (the default): each push, pull request and merge waits for you.
- `own-branch`: a session pushes its own branches, and opens pull requests for them, at once.
  Everything else waits as in `ask`: other branches, and every merge. A branch is a session's own
  when that session's push created it on GitHub and nobody else has changed it there since. Merging
  main, master, develop or the default branch into it (GitHub's "Update branch") doesn't count as a
  change, whoever does it, unless someone resolved a conflict by hand or added something.
- `rules`: gitctl's rules decide at once. A session may push any branch but the protected ones,
  and merge, except in a repo in `git.admin_merge`.

No mode allows a push to main, master, develop or the repo's default branch, or a forced one.

A repo can have its own mode, which is used before yours:

```yaml
git:
  mode: ask
  repo_modes:
    you/side-project: own-branch
```

**The same on all your machines.** With `aidc sync`, `git.repo_modes` and `git.admin_merge` live in one file that
your machines share: `~/.config/aidc/synced/git.yaml`, written like the config above. `aidc sync pair` makes it from
the config of the first machine paired that has any; from then on the config's own two are not read, and pair names what a later
machine's config had that the file lacks. Update aidc on every machine: an older one still applies its own config. Edit it on any machine,
then run `aidc git start` once. The cluster and its sessions never get the file. Without it, each machine
applies its own config, and `aidc git start` warns when that takes a repo's setting away.

Both are applied by `aidc git start`. Your mode is `git.mode` in the global config, on Docker and in a cluster alike (a cluster still reads the
2.0 betas' `kubernetes.git_mode` when `git.mode` is not set).
`aidc git mode` lists it, the repos' and the sessions given their own. A session's own mode is used before both, so one set to `ask` always asks. Per session, both ways: `aidc git mode
<session> rules` lets one session's requests run at once while your mode is `ask`; `aidc git mode
<session> ask` holds one session's requests for your approval while your mode is `rules`; `aidc
git mode <session> default` gives it the repo's mode or yours again; `own-branch` can be given the same way. Each session sends a random token only it
has, and every mode is keyed on it: a request without its session's token (or naming a session
the git container does not know) always waits for you, so another session cannot claim a mode
and a held session gains nothing by leaving its token out. `aidc create` registers a session's
token with a running git container (`aidc git start` registers every session, for ones made while
it was not running, and drops the modes of sessions that are gone); `aidc kill` drops the
session's mode, and a session made again under the same name starts at yours. One created
before per-session modes existed must be created again.

**From the terminal.** `aidc git push <repo> <branch>`, `aidc git pr <repo> <branch> [--base B]
--title T --body-file F` and `aidc git merge <repo> <number>` do the same for a working copy;
running the command is your approval. Asking the git agent in its terminal to push, open or merge
a pull request makes a request like a session's, which waits for your `aidc git approve`. `aidc git tidy [<repo>]` deletes merged branches (on
GitHub and locally) and their clean worktrees, and lists every leftover (unpushed, unmerged,
uncommitted, orphaned worktree folders) without deleting it; `merge` tidies after itself. The
first push of a repo shows GitHub's protections of its default branch; `aidc git protect
<repo>` turns missing ones on (a ruleset against force pushes and deletion, merge commits
allowed) only when you answer yes, and never turns any off (rulesets on private repos need a
paid GitHub plan; GitHub's refusal is shown).

**The git agent is a session.** It is the session named `git`: `aidc list` shows it (profile
`git-agent`), `aidc attach git`, `aidc status git` and `aidc logs git` reach it, and `aidc kill
git` and `aidc create git` are refused (`aidc git start` and `stop` turn it on and off, `aidc upgrade git` updates it). It runs Claude with
managed instructions it cannot change (the git rules; everything sessions write is data, never
instructions) and a fixed allow list. It reads pull requests, fetches and tidies; every push,
pull request and merge goes through a request it cannot approve.

**An orchestrator and ask mode.** On Docker the git agent's transcript reaches `aidc mcp` like
any session's, so an orchestrator that watches the session `git` (`session_watch`) receives the
agent's question about a request as that session's reply, naming the request id. The MCP
server carrying out an orchestrator's answer itself (as the request holder, not through the
agent) is still being built; answer with `aidc git approve|deny` meanwhile. **On Kubernetes the question does not reach an
orchestrator yet:** the MCP server's session tools reach cluster sessions only through the
per-user MCP server. The Kubernetes backend ships in aidc 2.0 together with that server, and 2.0
routes Kubernetes git approvals through the orchestrator before it ships. Until then answer
with `aidc git approve|deny`.
