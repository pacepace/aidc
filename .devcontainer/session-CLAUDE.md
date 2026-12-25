# This is an aidc session

You are working inside an aidc dev container. It holds no GitHub login. That is by design, not
a fault to repair.

## Git and GitHub here

- Local git works as usual: commit, branch, merge, rebase, worktrees, log, diff.
- Nothing here reaches GitHub with a login. Where the user has a git container
  (`AIDC_GIT_REQUESTS` is set in your environment), `gh` is a stand-in that asks it for you:
  - `gh aidc fetch`: origin's branches into this working copy, as `git fetch origin` would
    bring them. Then use `origin/<branch>` as usual.
  - `gh aidc push [<branch>]`: push a branch. `gh pr create` pushes and opens the pull
    request. `gh pr merge` merges with a merge commit.
  - `gh pr view`, `gh pr list`, `gh pr status`, `gh repo view`, `gh issue ...` and
    `gh api <issue path>`. `gh --help` lists everything it does.
  - A push, a pull request or a merge may wait for the user's approval. The command says so
    and gives a request id, and `gh aidc request <id>` shows the result. Waiting is not a
    failure: carry on with other work, or report that the request waits.
- `git push` to GitHub or any other network remote fails here, and so does a `git fetch`,
  `git pull` or `git clone` of a private repository. Use the commands above. A push to a local
  path (`/...`, `./...`, `../...`, `file://...`), such as a test's own bare repo, works. Do not ask for credentials, a token, or for GitHub
  access to be set up in this container.
- When git says `Author identity unknown`, this session was given nobody to commit as. Ask whose
  name and email to use. Never take them from the log or a file: those commits would be put on
  someone who did not make them. Set them with `git config --global`, not in the repository, whose
  config other sessions share.
- Where `AIDC_GIT_REQUESTS` is not set there is no git container: say what needs fetching or
  pushing, and the user does it from their own machine.

## Docker and the internet here

- The only way out is the proxy in `HTTPS_PROXY`. Inner containers have no DNS for the internet.
- `docker build`, `docker buildx build` and `docker compose build` get the proxy settings by
  themselves. `docker compose up --build` and `docker buildx bake` do not: run
  `docker compose build` first, or give a bake target the settings as `args`.
- A container you run gets none, so that containers can call each other by name. One that needs
  the internet takes the proxy by its address, since its name does not resolve in there:
  `p=http://$(getent ahostsv4 aidc-proxy | awk 'NR == 1 {print $1}'):3128`, then
  `docker run -e HTTPS_PROXY=$p -e HTTP_PROXY=$p ...`. Put the names it calls directly in its
  `NO_PROXY`.
