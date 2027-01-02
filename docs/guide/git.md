# Pushes and pull requests

A session has no GitHub login, so it cannot push. Your **git container** does it for your sessions: it holds your login where no session can
read it, and pushes, opens and merges pull requests by rules you choose. You have one, for all your sessions.

## Your first pull request

Once:

```bash
aidc git start                           # start the git container
aidc login                               # approve a one-time code in your browser
aidc repo add ~/code/some-project        # let it push this repo (on a cluster: aidc repo add owner/name)
```

Then, in a session made after that:

```bash
aidc create my-feature --repo ~/code/some-project
aidc attach my-feature                   # let Claude work, then ask it to open a pull request
```

Nothing leaves until you say so:

```bash
aidc git requests                        # what is waiting
aidc git requests <id>                   # one of them, in full
aidc git approve <id>                    # do it; or: aidc git deny <id> "why"
```

Repos must be on `github.com`. To be asked less, see [Choose how much it asks](#choose-how-much-it-asks).

## What it never does

Whatever you choose:

- push to `main`, `master`, `develop` or the repo's default branch: those change only by merging a pull request
- force a push
- merge by squash or rebase: always a merge commit
- accept a commit or pull request that credits an AI
- touch a repo you did not add

## Set up the git container

| | |
|---|---|
| `aidc git start` | start it, or restart it to apply changed settings. Your login and repos are kept |
| `aidc git stop` | turn it off. Login, repos and waiting requests are kept |
| `aidc upgrade git` | move it to your aidc version |
| `aidc git login`, `aidc git logout` | add or remove your GitHub login |
| `aidc git status` | is it running and logged in, its mode, what waits, and how much disk its copies use |
| `aidc git log` | everything it changed on GitHub: when, which repo and branch, and who asked |

- On a cluster, `aidc user add` comes first. See [Run on a cluster](kubernetes.md).
- Commits it makes, such as merges, carry your GitHub name and your public email, or GitHub's noreply address if you have none. They are not
  signed.
- `aidc git status` says "unknown" when it could not ask, and says why if requests cannot be taken. It warns when the
  copies pass 1 GiB; `git.storage_warn` changes that.
- It reaches public internet addresses only, through a filter of its own.
- Its log is capped, so it does not fill your disk, and its own Claude cannot change it.

## Add your repos

**On Docker,** it works on your own working copies:

```bash
aidc repo add ~/code/some-project
aidc repo list
aidc repo remove ~/code/some-project     # or owner/name; your files stay
```

- The folder must be under your home, and its `origin` must be `https://github.com/<owner>/<name>`.
- To keep pushing over SSH yourself, use the SSH address for pushes only:

  ```bash
  git remote set-url origin https://github.com/<owner>/<name>
  git remote set-url --push origin git@github.com:<owner>/<name>.git
  ```

- Adding or removing a repo restarts the git container. Nothing in your folder is locked or changes owner.

**On a cluster,** it clones the repo onto your disk there, for all your sessions:

```bash
aidc repo add owner/name                 # or the GitHub address; goes to /home/<user>/name, or --path P
aidc repo remove owner/name              # forget it; the files stay
aidc repo remove /home/<user>/name --delete-working-copy     # delete the files too
```

Deleting is refused while anything in it is not on GitHub, unless you add `--even-unpushed`.

**Only you can add a repo.** Neither a session nor the git container's own Claude can. The exception is on a cluster, for repos you name in
`mcp.repo_add`: an orchestrator may add those. None are named by default.

If a repo you added with an early 2.0 beta is refused, run `aidc git start` and `aidc repo add` again.

**What a session writes cannot run where your login is.** The git container keeps its own copy of each repo and takes only commits from
yours, never hooks, settings or filters.

## What a session can do

Claude is told all this when the session starts. In the session, `gh` is aidc's own version, which passes requests to the git container:

| In the session | |
|---|---|
| `gh pr create` | pushes the branch and opens the pull request |
| `gh aidc push` | only pushes |
| `gh pr merge` | merges, with a merge commit |
| `gh pr view`, `gh pr list`, `gh pr status` | answered at once |
| `gh issue list`, `view`, `create`, `edit`, `comment`, `close`, `reopen` | done at once, in every mode |
| `gh api`, for issues only | the same |
| `gh aidc fetch` | gets the latest branches from GitHub, at once |
| `gh aidc request <id>` | how a request went |

- It waits up to a minute for an answer, then prints `requested; waiting for approval` and the request's id. Claude can carry on meanwhile.
- If the git container is not running, it says so and fails. The request is taken once it runs.
- `git push` fails and says what to use instead. A push to a folder in the session works.
- `git fetch`, `pull` and `clone` fail for private repos. Use `gh aidc fetch`.
- Issues cannot be deleted, moved to another repo or locked.

**A session made before `aidc git start` cannot ask, on Docker.** `aidc kill` it and `aidc create` it again.

**Several sessions on one repo** each need a branch and a folder of their own. On Docker the folder must be inside the repo's:

```bash
git -C <repo> worktree add -b <branch> <repo>/<folder> origin/HEAD
```

## Choose how much it asks

| Mode | Goes at once | Waits for you |
|---|---|---|
| `ask` (default) | nothing | every push, pull request and merge |
| `own-branch` | pushes to the session's own branches, and pull requests for them | other branches, and every merge |
| `rules` | every push, pull request and merge that [the rules](#what-it-never-does) allow | merges in [admin merge](#merge-past-a-required-review) repos |

```yaml
# ~/.config/aidc/config.yaml, then: aidc git start
git:
  mode: ask
  repo_modes:                      # one repo, before your mode
    you/side-project: own-branch
```

One session, before both, at once:

```bash
aidc git mode my-feature rules     # or own-branch, or ask
aidc git mode my-feature default   # back to the repo's mode, or yours
aidc git mode                      # your mode, and the repos and sessions that have their own
```

- **A branch is a session's own** when that session's push created it on GitHub and nobody else has changed it since. Merging the default
  branch, `main`, `master` or `develop` into it, as GitHub's "Update branch" does, is not a change, unless someone resolved a conflict by
  hand or added something.
- **A session cannot use another's mode.** A request that does not prove which session it is from always waits for you.
- `aidc kill` drops a session's own mode. A new session of the same name starts at yours.
- A session made before modes could be set per session has to be created again to have one.
- A cluster still reads `kubernetes.git_mode`, from the 2.0 betas, when `git.mode` is not set.

## Approve or deny

```bash
aidc git requests
aidc git requests <id>
aidc git approve <id>
aidc git deny <id> "why"           # the session reads why
```

- **You approve exactly what you were shown.** If the branch or the pull request has moved since, it is refused and has to be asked again.
- Requests and their results are deleted after 30 days.
- **The git container's own Claude asks you about each request too,** in its terminal. Answering it there approves nothing: use
  `aidc git approve`. That way nothing a session writes can talk it into approving.

### Let an orchestrator approve, or not

A program that drives your sessions through aidc's MCP server can approve and deny too, on Docker and on a cluster: it watches the session
`git` and answers its question. See [Orchestrators](orchestrators.md).

To keep approvals to people:

```yaml
git:
  orchestrator_approve: false      # then: aidc git start
```

- The orchestrator still sees the question, so it can tell you. Its answer is refused (`git_approvals_off`), and the request keeps waiting.
- `aidc git approve` and `deny` work as before, for you and anyone else who can log in as that aidc user.
- `aidc git status` shows which it is. For a shared user on a cluster, set it with `aidc config global edit --user <name>`.
- This binds the MCP server aidc runs. It would not stop one that had itself been broken into.

### Merge past a required review

Pull requests from the git container are yours, and GitHub does not count your own review of them. So where a branch needs an approving
review, it cannot merge what it opened. The session is told what is missing. You can do one of two things:

- **Require your CI checks instead of a review.** GitHub then keeps enforcing them.
- **Use admin merge for that repo.** You approve each merge, and it goes past the branch's protection:

```yaml
git:
  admin_merge:                     # then: aidc git start
    - you/some-project
```

With admin merge, every merge in that repo waits for you, in every mode. Only `aidc git approve <id>` approves it, never an orchestrator.
Your GitHub login needs admin rights on the repo.

## Push, merge and clean up yourself

Running one of these is your approval:

```bash
aidc git push <repo> <branch>
aidc git pr <repo> <branch> --title "Add search" --body-file notes.md     # --base B for another base
aidc git merge <repo> <number>           # then cleans up, as tidy does
aidc git tidy [<repo>]
aidc git protect <repo>
```

`<repo>` is the working copy's folder.

- **`tidy`** deletes merged branches, on GitHub and in your copy, and their worktrees if nothing in them is uncommitted. It lists everything
  else that is left over, and deletes none of it. Without a repo it does all of them.
- **`protect`** shows how GitHub protects the default branch and, if you say yes, blocks force pushes and deletion and allows merge commits.
  It never turns a protection off. For private repos GitHub needs a paid plan for this. Your first push of a repo shows the same.

## The git container's own Claude

It asks you about requests, reads pull requests, fetches and tidies. You do not need it to approve. It is a session named `git`:

```bash
aidc git attach                          # or: aidc attach git. Ctrl-b d leaves it running
```

- **It needs a Claude login.** With [accounts kept by aidc](claude-accounts.md#log-in-once-for-every-session) it uses the active one, from
  the next `aidc git start`. On Docker it also takes your one-year token. Otherwise attach and type `/login`.
- You can ask it to push, open or merge. That makes a request like any other, which waits for `aidc git approve`.
- Its instructions and what it may run are fixed, and it treats what sessions write as data, never as instructions.
- `aidc list`, `aidc status git` and `aidc logs git` work. `aidc kill git` and `aidc create git` are refused: use `aidc git stop` and
  `aidc git start`.

## The same settings on all your machines

With `aidc sync`, `git.repo_modes` and `git.admin_merge` are in one file that your machines share:

```
~/.config/aidc/synced/git.yaml
```

It is written like the settings above. Edit it on any machine, then run `aidc git start` once.

- `aidc sync pair` makes it from the first paired machine whose settings have any. From then on those two in `config.yaml` are not read.
  Pairing a later machine names what its settings had that the file lacks.
- Update aidc on every machine: an older one still applies its own settings.
- The cluster and its sessions never get the file.
- Without sync, each machine applies its own settings, and `aidc git start` warns when that takes a repo's setting away.

Why it is built this way: [design-12-kubernetes.md](../design-12-kubernetes.md), "Git".
