# Changelog

All notable changes to **aidc** are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Each release also has full notes on the [GitHub releases page](https://github.com/pacepace/aidc/releases).

> Versions prior to 1.0.0 were developed in a private repository. Their entries are
> kept below as the project's development record, but their tags and release pages
> do not exist in the public repo — 1.0.0 is the first public release.

## [Unreleased]

## [2.0.0-beta.46] - 2027-01-02
The forty-sixth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): you see every message a session is given, in full, and
messages use the renamed package `3tears-agent-messaging`.

To use messages: `aidc update`, `aidc rebuild` (on a cluster its admin's `aidc k8s build`), then `aidc upgrade mcp`. A session made by an
earlier version needs `aidc upgrade <name>` before it can join; one with no container, `aidc kill <name>` and to be made again.

### Added
- **Look into a session and you read the messages it was given,** whole, under a line that names who wrote. Of a very long one you see the
  first 3,000 characters or 40 lines. Of many at once, the later ones are a line each.

### Changed
- **The program in each session is `3tears-agent-messaging`.** It was `3tears-connector`, and the service was `3tears-messaging`: both are one
  package now. The service has to be as new as this version.

### Fixed
- **`aidc messages join` says what helps** for a session with no container that was made when no service was set: `aidc kill` and make it
  again. It is not upgraded, as other sessions are.

## [2.0.0-beta.45] - 2027-01-02
The forty-fifth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): your sessions can write to each other, and to other
people's, through a messaging service. Without one nothing is different.

To use messages: `aidc update`, `aidc rebuild` (on a cluster its admin's `aidc k8s build`), then `aidc upgrade mcp`. Set the service
(`aidc messages service <address>`) and sign in (`aidc login messages`). A session that runs already needs `aidc upgrade <name>` after that, then
`aidc messages join <name>`.

### Added
- **Your sessions can write to each other, and to other people's.** Set a messaging service once with `aidc messages service <address>`, sign
  each machine in with `aidc login messages`, and every session you make is an agent of yours, `<you>/<session>`, with nothing more to do. A
  question wakes an idle Claude. On Docker, a cluster, another machine and with no container. With no service set nothing is different. See
  `docs/guide/messages.md`.
- **`aidc messages`** lists whom you can write to. `join`, `leave` and `check` are for a session that runs, `let-in` and `take-out` for other
  people's agents.
- **Sessions an orchestrator makes have messages too.** aidc's server gets a key that can add sessions' agents and do nothing else. Your own
  key never goes into a container, and where the server is given your home folder, an empty folder covers it.
- **A Claude with no login is named, and gets no prompts.** `aidc list`, `aidc status` and `session_status` say "not logged in" and what to do:
  `aidc attach <name>`, then `/login`. `aidc send` and `session_send` refuse with that reason; before, they said the prompt was sent and
  nobody answered. `aidc create` with no container says it at once. This is common on a Mac over ssh, where macOS keeps the login from it.

### Changed
- **`aidc egress add` for a name whose address has changed** makes that relay again, to the new address. Before, it said the port was open.
- **On a cluster, `aidc egress add <IPv4 address>:<port>` opens that address for programs that use the proxy settings too,** as on Docker. Before,
  only the relay's own name worked.
- **On a cluster, two commands may open the same destination of a session at the same moment.** Before, one of them failed. When the cluster
  refuses a destination, the message has its reason.

## [2.0.0-beta.44] - 2027-01-02
The forty-fourth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): sessions run on named connections, which can be Docker
here, one or several clusters, another machine over ssh, or a tmux with no container. From a 2.0 beta, `aidc update`, then `aidc rebuild`
(on a cluster its admin's `aidc k8s build`), then `aidc upgrade mcp`. Running sessions keep working and need nothing.

After `aidc update`, run `aidc upgrade mcp`: an MCP server from before cannot create sessions with this version until you do.
If your config has a `backend:` line, aidc tells you the one command to run.

### Added
- **Connections: the places your sessions run, each with a name.** `local` is Docker on this machine, `cluster` is the cluster in your
  config, and `aidc connection add lab cluster --kubeconfig FILE` adds another. `--on <name>` runs any command there, `aidc connection use
  <name>` makes one the default, and `aidc connection list` says whether each answers. See `docs/guide/connections.md`.
- **Several clusters.** Each has its own login, which renews itself, its own admin login, MCP server token, kept user and open ports.
- **Another machine as a connection.** `aidc connection add mac remote --ssh HOST`, then `--on mac`: any command runs there over ssh, by the
  aidc installed there, on its own Docker. `aidc attach` finds a session there by name. `aidc login mac` sets up ssh, asking for the
  password once, and then does that machine's own logins.
- **Sessions with no container, if you ask for one.** `aidc connection add desk tmux` (or `--ssh HOST` for another machine), then `aidc
  create demo --on desk`: Claude Code as you, in a tmux of its own, to leave and come back to. There is no network filter, git approval or
  record, and aidc says so each time. Claude asks before it acts. It is never the default, and `aidc list` marks it.
- **`aidc send <name> <prompt>`** gives a prompt to such a session, when Claude is waiting for one.
- **An orchestrator can use those places too, once you say so.** `aidc mcp connect mac` lets aidc's server create, list, prompt, read and end
  sessions there, and nothing else, with an ssh key made for that alone. `aidc mcp disconnect mac` takes it away. `session_create` takes
  `connection`, `session_list` shows every place, and such a session is called `demo@mac`. On Docker and on a cluster. The server keeps a
  copy of such a conversation only until the session ends.
- **`aidc connection log`** shows what aidc's server did in a machine's sessions: when, which command and which session, never the prompts.
- **`mcp.allowed_sessions`, `mcp.otel_endpoint` and `mcp.metrics`** are settings now. Before, only the server's own environment had them, and
  aidc's image lacked what traces and measurements need. On a cluster the server is let out to the collector you name, and nowhere else.
- **Everything at once.** `aidc list`, `status`, `audit`, `storage check` and `upgrade --all` cover every connection, all asked at the same
  time. One that is slow or away is named with its reason, and the others are shown. A session is found on any of them by name.
- **The same connections on all your machines,** when they are paired with `aidc sync`. Names and addresses are shared, logins never.
- **`aidc login`: one command for every login.** It shows what is logged in, and logs in to what is not: a cluster, by asking another of
  your machines over ssh for a new login; GitHub; and Claude accounts whose login ended. `--check` only says it. Every message about a
  missing or ended login now ends with it, and in a terminal a command that needs a cluster login offers it and goes on.

### Changed
- **`aidc mcp start` puts changed settings in place.** It restarts a running Docker server when a setting or the image changed, where before
  it said "already running" and ignored them. The first start after this update restarts it once. `aidc mcp status` says when a change waits.
- `aidc audit list` names the connection in its last column: `local` and `cluster`, where it said `docker` and `kubernetes`. When a cluster
  does not answer, `aidc status` still shows the versions of the rest, and no total.
- aidc now stands for **AI Dev Command**. The command, the repo and the package are still `aidc`.
- The README is one page. Everything else it held is in short guides, one per task, in `docs/guide/`.
- `tests/run-unit.sh` runs several suites at a time (`--jobs`), and CI runs them in three shares side by side.

### Removed
- **`--backend` and the config's `backend:`.** `--backend docker` is `--on local`, `--backend kubernetes` is `--on cluster`, and a
  `backend:` line becomes `aidc connection use local` or `aidc connection use cluster`. Typing or keeping the old one says so. A
  `kubernetes:` block works as it is.

### Fixed
- A reply that came back very fast could be passed to your orchestrator as one to something you had typed yourself. Now it waits until the
  prompt is on record as sent.
- On an encrypted folder, the MCP server's key and database-address files are mounted the safe way, like everything else.
- Claude Code 2.1.358 words its folder-trust and permission questions in a new way, and aidc knows them again, in every kind of session.
  `session_status` also says `dialog: permission_menu` while Claude asks for a permission.

## [2.0.0-beta.43] - 2027-01-02
The forty-third 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): a cluster admin who also works on the cluster
keeps two logins apart, and no login is written over another person's. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a
cluster its admin's `aidc k8s build`), then `aidc upgrade mcp`. Running sessions keep working and need nothing.

### Added
- **Your own login for everyday work, the cluster admin's for admin work.** Name the admin's in `kubernetes.admin_kubeconfig`
  (or `kubernetes.admin_context`) and your own in `kubernetes.kubeconfig`. Only setting up the cluster, building and pruning
  its images and managing its users use the admin's, and they say so. If your own login has ended, `aidc user creds <you>`
  replaces it in place. `aidc k8s check` reports both. An admin login that is missing, or for another cluster, is refused before anything is done. With
  neither set, nothing changes.

### Fixed
- `aidc user creds <name>`, with or without `--revoke`, no longer writes one person's login, or the area's shared one, over
  another's in the same file. It refuses before it revokes anything, and asks for another file (`--out`).

## [2.0.0-beta.42] - 2027-01-01
The forty-second 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): your login to the cluster renews itself,
and one that ended says so, with the fix. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's
`aidc k8s build`), then `aidc upgrade mcp`. Running sessions keep working and need nothing.
### Added
- aidc renews your login to the cluster by itself: a cluster command run in its last week puts a new one in the same file. A
  login made for a week or less is not renewed; aidc says once a day when it ends.

### Fixed
- A cluster login that has ended is said in plain words, with how to fix it, by every cluster command; one the cluster
  refuses (revoked, say) by `aidc list`, `aidc status` and the commands that name a session, also when working as another user. Before, `aidc list`
  showed kubectl's own "the server has asked for the client to provide credentials" five times and said the cluster did
  not answer.
- kubectl's internal log lines (`E0101 ... memcache.go:381] ...`) are no longer shown by any cluster command that does not
  stream.
- `aidc sync pair` has Syncthing scan the shared Claude folder, so what a newer aidc newly shares (the status line's script
  in beta.41) syncs at once. Before, it could take an hour on a machine paired earlier.

## [2.0.0-beta.41] - 2026-12-31
The forty-first 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): your git settings per repo are the
same on all your machines. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's `aidc k8s
build`). With `aidc sync`: `aidc sync pair` on each machine, then once `aidc sync start`. Then `aidc upgrade git`.
Running sessions keep working; those made from the new image get the `--admin` hint and the branch tracking.
### Added
- **`git.admin_merge` and `git.repo_modes` sync between your machines.** `aidc sync pair` puts them in
  `~/.config/aidc/synced/git.yaml`, which Syncthing shares between your machines and never with the cluster. Once it is
  there the config's own two are not read. Update aidc on every machine: an older one still applies its own config.
  Without `aidc sync` nothing changes. `aidc sync status` shows whether the file is in step.
- `aidc git start` warns for each repo whose admin merge or own mode it takes away. Before, starting it from a machine
  that lacked the setting dropped it without a word.
### Changed
- **A merge GitHub refuses says what is missing:** a review, checks by name, the base branch merged in first, or a conflict.
  Before, a session saw only GitHub's advice to use `--admin`, which it cannot. `--admin` now names the setting to use.
- `~/.claude/statusline-command.sh` syncs like your hooks: both ways between your machines, and to the cluster.
### Fixed
- **The status line shows in cluster sessions however its command is written.** `aidc sync push-settings` skipped the script
  of a command like `bash $HOME/.claude/statusline-command.sh` and said nothing. It now warns when a script cannot get there.
- A branch made from `origin/develop` tracks its own branch once `gh aidc push` has pushed it, so tools no longer call it diverged.
- An image build no longer hangs when the connection drops while testament is fetched: the fetch's time limit now ends it.

## [2.0.0-beta.40] - 2026-12-29
The fortieth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): in the `own-branch` git mode a
session's branch stays its own when the base is merged into it. From a 2.0 beta, `aidc update`, then `aidc rebuild`
(on a cluster its admin's `aidc k8s build`), then `aidc upgrade git` and `aidc upgrade broker`. Sessions need no restart.
### Changed
- **A session's branch stays its own when someone merges the base into it on GitHub.** In the `own-branch` git mode,
  "Update branch" on a pull request no longer makes the session's later pushes wait for you. It must be a clean
  merge of main, master, develop or the default branch: with a conflict resolved by hand or anything added, they still wait.
### Fixed
- **`aidc claude account list` names a login that has just ended.** For up to eight hours after a login ends its last
  token still works, and the list said nothing in that time.

## [2.0.0-beta.39] - 2026-12-28
The thirty-ninth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): aidc says when a Claude
account's login is about to end. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its
admin's `aidc k8s build`), then `aidc upgrade broker`. Sessions need no restart.
### Fixed
- **aidc tells you when a Claude account's login ends.** From three days before, every session's status line and
  `aidc claude account list` name the account and the command to run. Before, a login ended silently, and once the
  other accounts were at their limits aidc said every account was at a limit, even one with nearly its whole week left.
- `aidc claude account use` refuses an account whose login has ended and says how to log it in. The list no longer
  shows a usage from before the account's week reset.
- `aidc upgrade` for another cluster user who keeps no settings there refuses before it lists the parts and asks, not after.
- **`aidc k8s build` says when the cluster's image registry is full.** It warns before it builds from 80%, and a
  failed push names the command that makes room: `aidc images prune --backend kubernetes`. Before, it only said
  "push failed".

## [2.0.0-beta.38] - 2026-12-26
The thirty-eighth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): a hard limit per Claude
account, and a login per person. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its
admin's `aidc k8s build`), then `aidc upgrade --all`.
### Added
- **Keep part of a Claude account for yourself.** Set `stop_at: 80` on an account in `claude_accounts` and
  sessions never take it past 80% of its week. They move to another account, or pause until there is room,
  say why, and go on by themselves. Nothing changes unless you set it. Sessions made before this version
  pause only after `aidc upgrade`.
- **A login for each person who shares an aidc user, on a cluster.** `aidc user creds <name> --for <person>`
  makes one, `--list` shows who has one, and `--for <person> --remove` ends it at once. Nobody else's is
  touched.
- **`session_invoke` and `session_invoke_async` answer `session_paused`** when the session is paused at a hard
  limit, instead of waiting.
### Changed
- **Making the first person's login updates the cluster's shared safety rules** so that they cover it. What
  they allow stays the same.
### Fixed
- **An idle session no longer hides how much of a Claude account is used.** Its old number could replace a
  busy session's newer one and hold back a switch to the next account.

## [2.0.0-beta.37] - 2026-12-26
The thirty-seventh 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): `repo_add` works from
the running server. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's
`aidc k8s build`), then `aidc upgrade --all`.
### Fixed
- **`repo_add` adds the repo.** In 2.0.0-beta.36 every call for a repo you listed failed with "no such
  folder": the server ran `aidc repo add` without naming the cluster, and it took Docker's.

## [2.0.0-beta.36] - 2026-12-26
The thirty-sixth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): an orchestrator can add
the repos you list. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's
`aidc k8s build`), then `aidc upgrade --all`.
### Added
- **An orchestrator can add a repo on a cluster, if you list it.** `mcp.repo_add` in your config names
  repos (`owner/name`, or `owner/*`) that your MCP server's new `repo_add` tool may put on your disk.
  Nothing is listed by default, and then the tool is not offered: you add each repo yourself with
  `aidc repo add`, as before. `aidc mcp start` applies it.
### Fixed
- **On a cluster a session can be made again right after it was ended.** Its storage takes up to a minute
  to be deleted, and `aidc create` (and `session_create`) refused until then. It now waits for that.
- **`aidc repo add` on a cluster finishes an add that was stopped half way.** Run again, it said the
  repo was already there while the folder still belonged to the git container.

## [2.0.0-beta.35] - 2026-12-26
The thirty-fifth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): a release's pull request
from a session. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's
`aidc k8s build`), then `aidc upgrade --all`.
### Fixed
- **A pull request from `develop` into `main` can be opened through the git container.** It pushed the
  branch first, which `develop`, `main` and `master` never allow, so a release's pull request was
  refused. When GitHub already has the branch at the same commit, it now opens it and pushes nothing.

## [2.0.0-beta.34] - 2026-12-25
The thirty-fourth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): a git mode per repo.
From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's `aidc k8s build`), then
`aidc upgrade --all`.
### Added
- **A git mode per repo, and `own-branch`.** `git.repo_modes` in the config gives a repo its own mode,
  used before yours. The new mode `own-branch`, for a repo, for you or for one session, lets a session
  push the branches it creates and open pull requests for them without your approval. A branch it did
  not create, or that someone else has changed, waits for you, and so does every merge. `aidc git start` applies it.
### Fixed
- **`aidc images prune` keeps every image of a version that still runs anywhere.** It removed the session
  images of an older version while no session ran, and that user's MCP server could then start none.

## [2.0.0-beta.33] - 2026-12-25
The thirty-third 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): whom a session commits as,
and volumes that fill up. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's
`aidc k8s build`), then `aidc upgrade --all`, and on a cluster with sync `aidc sync start` once.
### Added
- **`session_create` takes `git_name` and `git_email`**, whom the session's git commits as, and
  `aidc create` the same as `--git-name` and `--git-email`. A session made through a cluster's MCP
  server had no identity, and Claude there took a name from the history and committed as that person;
  sessions are now told not to.
### Fixed
- **`aidc sync` on a cluster no longer stops for good when its volume fills up.** Its index of your
  conversations outgrew the fixed 1Gi, and nothing said so. It is 10Gi now
  (`kubernetes.sync_size`), `aidc sync start` grows one made before, and `aidc sync status` says how
  full it is and warns from 80%. A larger `mcp_state_size`, `transcripts_size` or
  `claude_config_size` now also grows the volume you already have, at the next start that uses it.
- **Ending a session through a cluster's MCP server no longer reports that it could not remove its Claude
  folder** when the account broker had emptied it. Only the empty folder stays.
- **A turn stopped before Claude wrote anything is always reported to the orchestrator.** About one in ten
  thousand was taken as still running, by a rounding error in comparing two times.
- **`aidc user move` checks that every volume fits before it copies the first**, and names one that is
  too full. It used to find out when it got there, with everything stopped all the while. A new volume
  left by a move that stopped grows with the old one. `aidc k8s build` first.

## [2.0.0-beta.32] - 2026-12-25
The thirty-second 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): fixes, most of them for
clusters. From a 2.0 beta, `aidc update`, then `aidc rebuild` (on a cluster its admin's `aidc k8s build`),
then `aidc upgrade --all`.
### Fixed
- **`aidc repo add` and `aidc create --repo` take a repo not added before, on a cluster whose storage is
  not shown to be encrypted.** The git container was asked whether the repo requires encryption before
  it had a copy, and refused to say. `aidc k8s build`, then `aidc upgrade git`.
- **`aidc list` says "starting" for a cluster session or git container that is not ready yet**, and no
  longer "running" with the columns after it shifted.
- **An audit trail of a tainted Docker session that was never closed is not taken for a finished one.**
  Its taint time was read as its kill time, so with Docker down `aidc audit trim` could remove it.
- **After `aidc user move`, `aidc audit list` still shows when each trail began**, not when it was moved, and
  `aidc audit trim --older-than` goes by that.
- **`aidc user move` and `aidc storage lock` say, before they stop a session, that the images and
  volumes of its own Docker are deleted**, as `aidc upgrade` does.
- **`docker build` inside a session can download packages.** A build step was given no proxy, so nothing it
  installed could be reached. `docker build`, `docker buildx build` and `docker compose build` now pass the
  session's proxy settings, on both backends. Containers you run are given none, as before, and
  `docker compose up --build` and `docker buildx bake` take no such settings. New sessions, and `aidc upgrade`.
- **`session_create` through a cluster's MCP server no longer stops on a missing file.** Every create
  there ended at once with `claude-state-install.sh: No such file or directory`: `aidc create` reads
  two scripts from `.devcontainer/`, and the `aidc/mcp` image did not have them. `aidc k8s build`,
  then `aidc upgrade mcp`.

## [2.0.0-beta.31] - 2026-12-24
The thirty-first 2.0 beta (a GitHub prerelease; the latest release stays 1.9.11): encrypted storage per
user on a self-run cluster, and what a second orchestrator needs. From a 2.0 beta, `aidc update`, then
`aidc rebuild` (on a cluster its admin's `aidc k8s build`), then `aidc upgrade --all`. `aidc attach`
no longer takes a session from someone who is connected (see Changed).
### Added
- **Encrypted storage per user on a self-run cluster with ZFS.** An admin runs `aidc user add <name>
  --encrypted`, and the user `aidc storage setup --cluster`, which makes a key of their own under a
  passphrase and shows a recovery key once. `aidc storage unlock` opens the storage after a restart
  of the server and `aidc storage lock` stops the user's sessions and closes it; `aidc storage keys`
  has a machine of theirs keep the key and send it after a restart, or aidc hold it, so that the
  storage opens by itself; it also changes the passphrase and replaces the key. One
  user's locked storage holds up nobody else's. `aidc user move <name>` moves what a user already has:
  it stops their work, copies, compares and starts it again, and keeps the originals until
  `--delete-old`. Their sessions' temporary files and inner Docker are on it too, so
  `require_encryption` accepts the cluster. Build the new image first: `aidc k8s build`.
- **Work as another aidc user of the cluster.** `--user <name>` on a command, or `aidc user use <name>` for
  the ones after it, is about that user's sessions, repos, git, Claude accounts and MCP server, and
  says so. Their settings are kept on the cluster for everyone who works as them (`aidc config
  global edit --user <name>`).
- **`git.orchestrator_approve: false`** keeps git approvals to people: an approval or denial an
  orchestrator sends through the MCP server is refused (`git_approvals_off`), and `aidc git
  approve|deny` works as before. Unset, an orchestrator may, as until now. `aidc git start` applies
  it and `aidc git status` shows it, on Docker and Kubernetes.
- Every reply posted to an orchestrator carries **`turn_uuid`**, the id `session_transcript` gives
  that turn.
- **`request_key`** on `session_send`: an orchestrator that lost the answer can send the same key and
  prompt again, and the prompt still runs once. The new **`session_send_status`** says what became of
  it (queued, pasted, cancelled, dropped or unknown) and never sends.
- **`session_end`**: an orchestrator can remove a session it made with `session_create`, and no other.
  It is refused while the session is tainted, working, has prompts waiting (`stop_work` ends it
  anyway) or has uncommitted changes (`discard_changes`). The audit trail and the repository stay,
  and the answer lists the branches not on GitHub yet. The repo and file tools go on reading them
  through your git container: run `aidc rebuild` and `aidc git start` once for that (on Kubernetes
  `aidc k8s build`, then `aidc git start`), and on Docker add the repo with `aidc repo add`.
- `file_get`, `file_list` and `file_search` take a **`ref`**, to read a branch or commit instead of the
  working tree.
### Security
- **A repo's settings can no longer make the git container's own git run a command.** A session could
  turn its working copy into a partial clone whose remote is a command (`ext::`), with an object
  missing. The git container's next read of it, as when it looks at a request, ran that command
  there, as the git agent's user (on Docker, for some reads, as yours). That user holds no GitHub
  login. Its git now fetches nothing from a remote a working copy names. Rebuild the git image and
  run `aidc git start`.
### Fixed
- **A long answer from GitHub reaches the session.** One over 128 KiB (a page of 30 or more issues)
  never did, and `gh` in the session timed out. Up to 8 MiB now comes back whole, and a longer one is
  an error. `aidc rebuild` or `aidc k8s build`, then `aidc git start`.
- A queued prompt that went in just as the MCP server stopped was pasted again when it started.
- `aidc mcp start` and `aidc create` could stop without a word on a busy machine, and a repo's
  `require_encryption` could then be read as not set.
### Changed
- **`aidc attach` and `aidc git attach` no longer disconnect whoever is connected.** They stop and exit
  3, and say how long ago the other terminal was used: `--take-over` does what they did before,
  `--share` joins, and `--watch` only looks.
- `aidc k8s build` also moves the storage pod onto the version it built.
- **A reply with the same words as an earlier one is delivered when it answers another prompt.** It
  used to be dropped, so a second "Done." never arrived. A reply read again (a restart, a rewound
  transcript) is still delivered once.

## [2.0.0-beta.30] - 2026-12-23
The thirtieth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10), a security fix alone.
`aidc update` is enough for the sessions you create yourself. If you let the MCP server create
sessions (`mcp.session_create`), also run `aidc rebuild` and `aidc upgrade mcp`.
### Security
- **A config value can no longer add to what `aidc create` makes.** A repo's own
  `.aidc/config.yaml`, which a session can write, could hold a `claude_mode`, `claude_resume` or
  `profile` with a quote and lines of its own, and those lines went into the compose file (Docker)
  or the objects applied to the cluster (Kubernetes) of the next session created from that repo. On
  Kubernetes that was with the login of whoever ran the command. Every setting a
  repo's config is read for now has to have the form its key takes, there and in your own config: a
  value that does not stops the command, naming the file and the key, before anything is made.
- On Kubernetes, `aidc create` refuses a profile or a `taint_response` that is none, as on Docker. A
  misspelt `freeze` was taken there, and the session was never frozen.

## [2.0.0-beta.29] - 2026-12-23
The twenty-ninth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`, then `aidc rebuild`, then `aidc upgrade --all`. If the MCP server runs on Docker,
run `aidc upgrade mcp --backend docker` right after the update (see Fixed).
### Added
- **`storage.encrypted_dir`** in your own config names a folder inside an encrypted mount for what
  aidc and Claude keep on this machine. While it is locked, aidc refuses whatever would write here,
  and a session or the MCP server does not start instead of writing in the clear. On Linux, new
  Docker sessions keep their volumes, their own Docker's storage and `/tmp` in it. Without the
  setting nothing changes.
- **`aidc storage setup <folder>`** makes that folder and names it in your config, and **`aidc
  storage move`** moves what is already here into it: Claude's folder and settings, the audit
  records, the MCP server's state, the sync database and Docker's shared volumes. It asks first,
  compares every copy, leaves links, and asks again before removing the originals.
### Fixed
- A session's proxy that was killed, or lost with the machine, never started again ("Squid is
  already running").
- `aidc update` on a beta still removed the version folder the Docker MCP server runs from: the
  clean-up came from the latest release's installer, which has no such check. It is now this
  copy's own. Updating from 2.0.0-beta.28 or older still removes it once: `aidc upgrade mcp`
  mends that.

## [2.0.0-beta.28] - 2026-12-23
The twenty-eighth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0
beta, `aidc update`, then `aidc rebuild`, then `aidc upgrade --all`, which lists what restarts and
asks. The one rule from here: `update` changes aidc on this machine, `upgrade` what runs.
### Added
- **`aidc upgrade --all`** moves everything of aidc's that runs an older version onto the one
  installed here, on this machine and in your cluster: it lists what restarts and asks, then does
  aidc's own parts first and the sessions last. A tainted session is left.
- **`aidc upgrade git`, `mcp`, `broker` and `sync`** move one of those parts. One that is off stays off.
- **`aidc status`** ends with the version each session and part runs, and which are behind.
- **`aidc git start` and `aidc git stop`**, as the other services have. `aidc git setup` still works.
### Changed
- `mcp`, `broker` and `sync` are no longer names a new session can take, as `git` was not.
### Fixed
- `aidc update` removed the older version's folder while the Docker MCP server still ran from it,
  which then could not create sessions. That folder is kept until the server is upgraded; on
  Homebrew, which removes it itself, `aidc update` says to run `aidc upgrade mcp`.

## [2.0.0-beta.27] - 2026-12-23
The twenty-seventh 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0
beta, `aidc update`, then `aidc rebuild`. On a cluster, then `aidc git setup`, and an admin runs
`aidc user add <user>` again for each user. Running sessions need no upgrade for it.
### Added
- **`aidc storage check`** says whether each place that holds a repo's content is on an encrypted
  disk, on your machine and on your cluster. It changes nothing.
- **`require_encryption: true`** in a repo's `.aidc/config.yaml`, or in yours for every repo:
  `aidc create` and `aidc repo add` refuse it while any of those places is not shown to be
  encrypted. On a cluster an admin declares encrypted storage classes and nodes with the annotation
  `aidc/encrypted=true`.
### Changed
- On a cluster, `aidc create --repo` and `aidc repo add` ask your git container whether the repo
  requires encryption, which an older one cannot answer: run `aidc git setup` after updating.
- A cluster user's MCP server may read storage classes and nodes, to see what is declared encrypted
  (`aidc user add <user>` again, by an admin; without it only repos that require encryption are refused).

## [2.0.0-beta.26] - 2026-12-23
The twenty-sixth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0
beta, `aidc update`; then `aidc rebuild`, and `aidc upgrade <session>` for each running session
that should run its repo's git hooks.
### Changed
- **A repo's own git hooks run in its sessions.** aidc's push check had turned every repo's
  `.git/hooks` off, so a pre-commit check never ran there, nor a test origin's `pre-receive`.
  They now run as they do on your machine, the repo's `pre-push` after aidc's check. A check
  that fails in the container (on Docker, one naming a tool only your machine has) now stops the
  commit there; `git commit --no-verify` skips it. Four rare hooks are left out: `push-to-checkout`,
  `proc-receive`, `reference-transaction` and `post-index-change`.
### Fixed
- **A plugin installs in a session that has had its marketplace for a while.** Claude ignores a
  marketplace recorded from another source than the settings give now (another ref, say), so the
  install failed as "not found". It is now added again from the settings' source, and the install
  tried once more.

## [2.0.0-beta.25] - 2026-12-22
The twenty-fifth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0
beta, `aidc update`; then `aidc rebuild`, and `aidc upgrade <session>` for each running session
that should install its plugins or push to local paths. The first start after that takes a few
seconds longer for each plugin it installs.
### Added
- **`aidc create --conversation <id|latest>`: move a conversation into a session.** A new cluster
  session starts a new conversation, so carrying on one from your machine meant typing `/resume`
  with its id in the session. Name it at create, or `latest` for this machine's newest of the
  repo, and the session's Claude starts in it, once all of it has synced. One still open on a
  machine with `aidc sync`'s hooks, or in a cluster session, is refused; without the hooks aidc
  cannot tell, so exit Claude first. Both backends.
- **A session installs the plugins its settings and its repo's enable.** A repo's
  `.claude/settings.json` could turn a plugin on, and a cluster session ran without it, saying
  nothing. Missing ones are now installed before Claude starts, from the marketplaces those
  settings declare and Anthropic's own; one that cannot be is named with why. On Docker with your plugins shared, it
  says to install it on your machine.
### Changed
- **`git push` to a local path works in a session.** Every push was blocked, so tests that push to
  a bare repo on the container's own disk could not run. A push to `/...`, `./...`, `../...` or
  `file://...` now goes through; every network push is refused as before.
### Fixed
- **`aidc repo list` shows every repo on your cluster disk.** It looked six folders down, so one
  added at a deeper path (the same place as on your machine) was left out.
- **`aidc create` on Kubernetes no longer fails with `metadata.annotations: Too long`.** The Claude
  state a session starts from was copied with this machine's Claude caches, which had grown past
  what the cluster accepts. They are left out: a session fetches its own.
- **A Docker session no longer runs your machine's `aidc sync` hooks.** They were copied in with
  your settings and failed there (`aidc: not found`) at every prompt and turn. New sessions start
  without them.
- **`aidc restart` waits up to 60 seconds for a session on a busy machine**, not 10, after which
  it reported a restart that had worked as failed.
- **`aidc sync push-settings` no longer lets one machine's settings silently replace
  another's.** The template sessions start from is the pushing machine's own `settings.json`,
  so a push from the wrong machine gave every new session (and, with `--sessions`, running
  ones) that machine's settings. The cluster now records which machine pushed its template; a
  push from another machine with different settings asks first, and with no terminal pushes
  nothing. `--replace-template` replaces it without asking.

## [2.0.0-beta.24] - 2026-12-16
The twenty-fourth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0
beta, `aidc update`; then `aidc rebuild` and `aidc git setup` (the git container's request
holder and settings carry admin merge). Sessions need no upgrade. To go back,
`aidc update --version v2.0.0-beta.23`.
### Added
- **Admin merge, for a repo you name.** The git container opens pull requests as you, and GitHub
  never counts an author's own review, so a base branch that requires an approving review
  blocked every merge it was asked for. A repo listed in `git.admin_merge` now has every merge
  wait for you, whatever the git mode, and `aidc git approve <id>` merges it past the branch's
  protection with GitHub's administrator override. An orchestrator's approval through the MCP
  server does not count, and the git agent cannot ask for the override. Off unless you list a
  repo; run `aidc git setup` after changing it.
- **`aidc sync push-settings` says which running sessions keep an older `settings.json`, and
  offers to update them.** A pushed template reached only new sessions, silently. Each running
  session whose copy differs is listed, with whether it was changed in the session, and on your
  yes (or `--sessions`) the template is written there, the old copy kept as
  `settings.json.aidc-before`; the session's Claude reads it at its next start. `--no-sessions`
  only lists.

## [2.0.0-beta.23] - 2026-12-15
The twenty-third 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0
beta, `aidc update`; then `aidc rebuild` and `aidc git setup`, and `aidc upgrade <session>` for
each running session (the session's `gh`, its git message and its instructions are in its
image). To go back, `aidc update --version v2.0.0-beta.22`.
### Added
- **A session can ask for a fetch: `gh aidc fetch`.** A session holds no GitHub login, so its
  own `git fetch` of a private repo fails, and until now only you or the git agent could
  refresh origin for it. `gh aidc fetch` has your git container fetch origin into the working
  copy the session is in. It runs at once in every git mode, since it changes nothing on
  GitHub.
- **A session's Claude is told how git works there.** The dev image now carries managed
  instructions (`/etc/claude-code/CLAUDE.md`): what goes through the git container, what
  fails in a session, and never to ask for credentials.

### Fixed
- **A failed `git fetch` in a session says what to do.** A fetch, pull or clone GitHub wants
  a login for ended with git's "could not read Username for 'https://github.com'", which a
  session's agent read as a login to repair. It now says first that a session holds no login
  by design, and names `gh aidc fetch`.
- **On Docker, the tidy after a merged pull request runs as your own uid.** The request holder
  ran it as its own user, which cannot write a working copy whose files are not
  group-writable; it now runs as your uid, as the git agent's tidy does.

## [2.0.0-beta.22] - 2026-12-15
The twenty-second 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). It replaces
v2.0.0-beta.21, whose account broker wrote no session's login on a cluster. From a 2.0 beta,
`aidc update`; then `aidc rebuild`, `aidc claude broker start`, `aidc mcp stop` and
`aidc mcp start`, and `aidc upgrade <session>` and `aidc git setup` for what is running. To go
back, `aidc update --version v2.0.0-beta.20`.
### Fixed
- **A long conversation name no longer stops prompts reaching a session.** Claude Code draws a
  conversation's name into the top line of its input box, and a name too long for the line
  takes all of it. aidc then did not recognize the input box, and every prompt sent to the
  session waited in the queue (`screen_unrecognized`). A conversation an orchestrator opens is
  named after its first prompt, so this was the usual case. After updating: `aidc rebuild`, then
  `aidc mcp stop` and `aidc mcp start`.
- **A cluster's account broker writes sessions' logins again.** v2.0.0-beta.21's broker makes its
  temp files in a folder of its own on the sessions' volume, and on a cluster it was not allowed
  to make that folder, so every pass failed and a session's login stopped being renewed (it kept
  working until its current token ran out, hours later). The broker's start now makes the folder
  for it. After updating: `aidc rebuild`, then `aidc claude broker start`. Docker was not
  affected.

## [2.0.0-beta.21] - 2026-12-14
The twenty-first 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`; then `aidc rebuild` and `aidc claude broker start` on each machine, and
`aidc upgrade <session>` and `aidc git setup` for what is running. To go back,
`aidc update --version v2.0.0-beta.20`.
### Fixed
- **`aidc sync push-settings` no longer pushes a hook that cannot run in the cluster.** A hook
  runs in a session exactly as your `settings.json` writes it, and one whose script the cluster
  did not have failed every call it guards (a `PreToolUse` hook on Bash stopped every Bash
  call). Each hook is now checked first: its script must be under a synced part of `~/.claude`
  (`hooks/`, for one) and exist. A hook that names any other file under a home directory stops
  the push and is named with the reason (a program elsewhere, or one found on your PATH, is
  taken to be in the session too); `aidc sync push-settings --skip-hooks` pushes the template
  without such hooks, naming each. A path written with this machine's home is pushed as
  `~/.claude/...`, and a script the sync has not delivered yet is named after the push.
- **The account broker no longer opens a name in a session's folder for writing.** Its temp
  files were made inside the session's own folder, where a prompt-injected session could swap
  one for a link to an account's stored login, and the write would have overwritten that login
  (damaging it, not leaking it). They are now made in a folder of the broker's own on the same
  volume and renamed into place. A session's usage report, limit event and the files the broker
  compares before writing are each read by one open that refuses a link and does not wait on a
  pipe, so a pipe left there cannot stall a pass (#106).
- **A check made with `grep -q` in a pipe could miss a match.** Under `pipefail` the pipe fails
  when grep stops at its match while the command before it is still writing, so a long list
  (image digests, a cluster's namespaces) could read as "not there". Every such check now reads
  all its input, and the installer's first-match filters no longer fail an install that way.
- **squid's health check answers "unhealthy" (1) when its port closes the connection**, where it
  died of a signal before.

### Added
- **`tests/run-unit.sh` runs the shell unit suites, on macOS too**, where it puts Homebrew's GNU
  tools and bash first on PATH. The few cases that only a Linux container can run are left out
  there and named; CI runs everything on Linux.

## [2.0.0-beta.20] - 2026-12-14
The twentieth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`; then `aidc rebuild`, `aidc claude broker start`, `aidc sync setup` on each machine
that syncs Claude history, `aidc sync start` for the cluster, and `aidc upgrade <session>` and
`aidc git setup` for what is running. To go back, `aidc update --version v2.0.0-beta.19`.
### Added
- **Hook scripts are synced.** `~/.claude/hooks/` now travels with skills, commands and the
  rest: between your machines both ways, and to the cluster, never from it. The settings
  template `aidc sync push-settings` leaves for cluster sessions names your hooks as
  `~/.claude/hooks/...`; without the scripts every tool call such a hook guards failed in a
  session. After updating: `aidc sync setup` on each machine, and `aidc sync start` once for the
  cluster, whose Syncthing takes its list of names only then; then `aidc upgrade <session>`.
### Fixed
- **A session keeps working when its Claude account is switched.** Claude Code 2.1.339 and later
  stop a conversation that continues under another account than it began with and wait for a
  typed answer, so a session working on its own stalled at every switch ("This session belongs
  to another account, so nothing was sent"). The dev and git images now set
  `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`. `aidc rebuild`, then `aidc upgrade <session>` and
  `aidc git setup`, put it in place.
- **A switch no longer sets off a second one.** A call sent on the old account that answered
  just after a switch had its weekly usage counted for the new account, which could then look
  spent and be moved away from at once. Usage is now counted by when the call was sent.
- **`/status` in a session shows the account it is on.** Claude Code keeps the login's email
  and organization from the first login, so after a switch it showed the old account. The
  broker now updates them with the account (`aidc claude broker start` to put the new broker
  in place).

## [2.0.0-beta.19] - 2026-12-13
The nineteenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`; then on each machine that syncs Claude history, with Syncthing installed and
running, `aidc sync setup --hooks` and `aidc sync pair`. `sync.peers` is now the same list on
every machine, each machine's own entry included. To go back, `aidc update --version
v2.0.0-beta.18`.
### Added
- **`aidc sync pair` sets up this machine's own Syncthing.** It configures the running Syncthing
  over its own API: one TCP listener with discovery, relays, NAT traversal, usage and crash
  reports off (`--keep-options` leaves them as they are), each other machine under `sync.peers`
  as a device dialed at its address, the cluster's pod as one that dials in, and both folders
  shared with exactly those. A folder of either id at another path is refused. With the cluster
  not answering, the machines are still paired.
- **Machines share with each other, not only through the cluster.** Each machine's shared folder
  (`CLAUDE.md`, rules, skills, agents, commands, output styles, keybindings) is now Send &
  Receive, so what is written on one machine reaches the others; the cluster's side stays
  Receive Only. A machine paired by hand keeps working until `aidc sync pair` is run on it.
- **A peer's `cluster_address`.** When the cluster reaches a machine at another address than the
  other machines do, give both: `address` is what the machines dial, `cluster_address` what the
  pod dials.
- **Output styles are synced** (`~/.claude/output-styles`), and linked into cluster sessions.
- **A Mac that has a history folder under both names merges them.** A folder under this home's
  name and the Linux name is merged into the Linux-named one: a file only one has is kept, an
  identical one once, a file that is the start of the other at its longer, `MEMORY.md` as the
  lines of both, and anything else that differs beside the other as a
  `.sync-conflict-<date>-<time>-aidc` copy. Nothing is deleted when a merge cannot finish.
- **`aidc sync prune --older-than <age>`** removes conversations last written longer ago than
  that, with their subagent logs, saved tool output and lease, after listing them and asking
  (`--dry-run` lists only, `--yes` does not ask, `--project <text>` narrows it, `--logs-only`
  keeps the transcripts). A conversation with anything newer in its folder or a held lease is
  left, and memory always.
### Changed
- **A machine's shared folder now accepts changes from its devices.** That the cluster never
  sends rests on the pod's Receive Only setting rather than on the machine refusing
  (`docs/security-model.md`).
### Fixed
- **`aidc sync status` shows the pod's peers and folder states.** It read only the first line of
  each answer from the pod's Syncthing, which spreads its answers over many lines, so against a
  real pod it printed neither.

## [2.0.0-beta.18] - 2026-12-11
The eighteenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update` and `aidc rebuild`, then `aidc mcp stop` and `aidc mcp start`, then on each Docker
machine `aidc upgrade <session>` for each session, `aidc git setup` if you use the git container,
and `aidc claude broker start` if the broker runs. Upgrade the MCP server first: an older one
takes a session whose networks moved for a new session.
### Fixed
- **No network aidc makes on Docker can land on your LAN any more.** aidc left each network's
  range to Docker, and Docker can pick a `192.168.x.0/20` that covers a home or office network;
  the machine then sent that network's traffic into the bridge and lost its own devices. Every
  network aidc makes on Docker now has a fixed range: each session's two and the git container's
  two take a free `/24` of `docker_network_pool` (default `172.29.0.0/16`), and the account
  broker's is `claude_broker_subnet` (default `172.29.254.0/24`). A range is free when no Docker
  network and no route of the machine Docker runs on (a LAN, a VPN) overlaps it; one that does is
  refused, naming it, instead of falling back on Docker's ranges.
- **Networks an older aidc made are moved.** `aidc upgrade <session>` moves a session's (the whole
  session goes down and comes back; the MCP server still knows it as the same session, its queued
  prompts and replies kept, including while its network is briefly missing; its live TCP relays,
  `aidc egress add`, are joined to the new networks), `aidc git setup` the git container's,
  `aidc claude broker start` the broker's. A network is placed by its IPv4 range: an IPv6 one a
  dual-stack daemon adds beside it does not count as off the pool.

## [2.0.0-beta.17] - 2026-12-10
The seventeenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`, then `aidc k8s build` and `aidc upgrade <session>` for each cluster session.
### Fixed
- **`aidc upgrade` brings beta.16's proxy fix to a session made before it.** beta.16 changed the
  step a session's proxy runs first, but `aidc upgrade` moved only that step's image, not what
  it runs, so a session made before beta.16 kept the step that fails after a node reboot
  (beta.16's notes said the upgrade brought it; it did not). The upgrade now gives every step
  of a session's proxy the command a new session's gets.

## [2.0.0-beta.16] - 2026-12-09
The sixteenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`, then `aidc k8s build` and `aidc upgrade <session>` for each cluster session.
### Fixed
- **A cluster session's proxy comes back after its node restarts.** A node reboot restarts a
  session's proxy pod in place, and its first step (copying squid's files into the folder the
  pod keeps) failed on the blocklist the refresher had since replaced, so the proxy never
  started and the session could reach nothing. The step now keeps the refresher's blocklist
  and copies squid's own files again. Sessions get it at their next `aidc upgrade`.

## [2.0.0-beta.15] - 2026-12-04

The fifteenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`.

### Fixed
- **`aidc images prune --backend kubernetes` checks every image it kept is whole afterwards.**
  After beta.14's release prune, the cluster's registry still held beta.14's squid and broker
  tags but not one of the platform images each pointed to, and the cluster could not pull them
  (mended by building them again). The prune now checks each kept image, every manifest it
  lists and every layer, and fails naming the build that mends one with a part missing, instead
  of leaving it for a session's pull to find.

## [2.0.0-beta.14] - 2026-12-04

The fourteenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`.

### Added
- **Switch one session's Claude account:** `aidc claude account use <name> <session>` puts that
  session alone on the account. It keeps it while the others move (automatically, or with
  `aidc claude account use <name>`, which still switches every session, that one included),
  until you switch it again; at that account's limit (100%) it moves to the next account in
  your order. `aidc claude account list` shows which sessions have their own account.

### Fixed
- **A usage reading with no reset time no longer holds an account spent for ever.** An account
  that hit its weekly limit, where Claude gave no reset time, stayed "at its threshold" after its
  week reset, and the broker kept switching away from it. Such a reading now counts for an hour,
  as a limit with no reset time does.

## [2.0.0-beta.13] - 2026-12-04

The thirteenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`.

### Fixed
- **A host relayed with `aidc egress add` is reached through the session's proxy too.** Tools
  that send their traffic through the proxy settings (`HTTPS_PROXY`: curl, Node, Python, an MCP
  client) got the proxy's refusal for a relayed host and needed a `NO_PROXY` entry. The proxy now
  resolves a relayed name to its relay and lets it through, on both backends. `aidc upgrade`
  brings a running session's proxy and relays along.
- **Your Docker and cluster MCP servers each have their own token.** An orchestrator with both
  registered refused every reply ("ambiguous token") while they shared one. The cluster server's
  token is now `~/.config/aidc/mcp-token-kubernetes`, filled from the running server's on first
  use, so its orchestrator entry keeps working; `aidc mcp start` and `status` say when the two
  still match, and `aidc mcp token rotate --backend docker` gives the Docker server its own.

### Added
- **Domain relays:** `aidc egress <session> add '*.example.org:443'` relays the domain and every
  name under it to one address (a reverse proxy serving many sites). On Docker those names are
  reached through the proxy only.

## [2.0.0-beta.12] - 2026-12-03

The twelfth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`.

### Fixed
- **`aidc upgrade` on Docker names every image by this version's tag in the session's compose
  file**, also when a sidecar's image did not change (a release can rebuild an image byte for byte
  the same under a new tag, and then nothing is recreated). The file kept the old tag, and a later
  recreate would have failed once `aidc images prune` removed it.
- **`aidc egress <session> add` on the cluster reaches a destination that is your own machine**:
  a name your machine resolves to one of its own addresses is relayed to the address your machine
  reaches the cluster from, as the MCP server's callback already is, so a session can reach a
  service on the machine you run aidc on (an orchestrator's own MCP server, say) when that machine
  is on several networks and the cluster has no route to the address its name resolves to.

## [2.0.0-beta.11] - 2026-12-03

The eleventh 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`, then `aidc upgrade <session>` for each session.

### Changed
- **`aidc upgrade` moves the whole session onto this version's images**, on Docker and on the
  cluster: its proxy (squid, refresher, policy, audit, and on the cluster the names forwarder)
  first, then its dev container. Before, only the dev container moved and the proxy stayed on
  the version the session was made with until `aidc kill` and `aidc create`. The proxy's state,
  the taint flag included, is kept (it is on a volume that outlives the proxy); its settings stay
  the ones the session was made with. The session has no network for the seconds the proxy takes.

### Fixed
- **Your git container could not start once its home filled up.** Its Claude Code updates itself
  and keeps its last versions (about 400 MB each) in the git container's 1Gi home; when it was
  full, a restart left the git container failing to start ("Disk quota exceeded"), so
  `aidc create --repo` and sessions' push and PR requests stopped. Its home is now 4Gi, and
  `aidc git setup` grows a smaller one where the storage class allows it (never shrinking one).
- **`aidc upgrade` refuses a tainted session**, on both backends. On Docker a recreated dev
  container came back out of its freeze; a tainted session is looked at, then killed.

## [2.0.0-beta.10] - 2026-12-03

The tenth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`.

### Fixed
- **`aidc mcp start` from a cluster user's machine** says only which image the running server
  has, instead of advising `aidc k8s build` and a stop and start of the shared server, which a
  cluster user cannot and need not do.

## [2.0.0-beta.9] - 2026-12-03

The ninth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`.

### Fixed
- **`aidc mcp start` from another of your machines no longer takes down your cluster MCP
  server's setup.** The server is one, and each start applied that machine's config: a machine
  with no `mcp.kubernetes.expose` removed the server's address on your network, one with no
  `mcp.session_create` stopped offering `session_create`, one with no `orchestrator.callback_url`
  removed the callback, and one that resolves the callback to an address the cluster has no
  route to stopped every reply. Now `mcp.kubernetes.expose` and `mcp.session_create`, when this
  machine's config does not set them, keep what the running server has; the callback, the mesh
  face and the Postgres state store, when this machine's config lacks what the running server
  uses, refuse the start and name what to set; and a running server keeps the callback address
  it reaches over one the cluster does not (unless `mcp.kubernetes.callback_address` names it),
  saying so. A read the cluster does not answer refuses the start.
- **`aidc git setup` says "Next: `aidc git login`" only when GitHub does not accept the login**,
  on Docker and on the cluster; logged in, it says so.
- **`aidc images prune` from a cluster user's machine** says the cluster's registry is its
  admin's to prune and that nothing was removed, instead of "no registry".

## [2.0.0-beta.8] - 2026-12-03

The eighth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`.

### Fixed
- **`aidc rebuild` (and `aidc k8s build`) from a cluster user's machine** no longer fails with
  "no ready registry": a user's kubeconfig cannot see the registry or build, which is the
  cluster admin's step. It now says so, checks that this version's images are in the cluster
  (as `aidc create` does), and says `aidc upgrade <session>` moves a session onto them; it fails
  only when an image is missing, naming the admin's step.
- **`aidc update`'s advice** names `aidc rebuild` for the cluster, which works for an admin and
  a user alike, not the admin-only `aidc k8s build --force`.

## [2.0.0-beta.7] - 2026-12-03

The seventh 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10). From a 2.0 beta,
`aidc update`, then `aidc mcp start` so your cluster MCP server takes the fix.

### Fixed
- **Replies from your cluster MCP server reach an orchestrator on your own machine.** When
  `orchestrator.callback_url` names your machine, the server was given the address your machine
  resolves its name to, which on a machine on several networks can be one the cluster has no
  route to: `session_send` and `session_invoke_async` replies then timed out and never arrived,
  with nothing said. `aidc mcp start` now gives it the address your machine reaches the cluster
  from (`mcp.kubernetes.callback_address` still sets another).
- **`aidc mcp start` checks the callback from inside the cluster**, and says when the server
  cannot reach it, with what to set: a callback the cluster cannot reach no longer goes unseen.

## [2.0.0-beta.6] - 2026-12-02

The sixth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10): on the cluster,
working on a repo is `aidc create <name> --repo <owner/name>` then `aidc attach <name>`. From a
2.0 beta, `aidc update` (on Homebrew from beta 4 or earlier, `brew update` first).

### Added
- **`aidc create <name> --repo <owner/name|GitHub URL|local copy>` on the cluster**, as on Docker,
  and `aidc create <name>` run inside a local copy of a GitHub repo. Your git agent clones the
  repo onto your cluster disk if it is not there yet, and the session starts in it: working on a
  repo is `aidc create` then `aidc attach`, with no `aidc repo add` first and nothing made on
  your machine.
- **The orchestrator's `session_create` takes `repo` on the cluster too**, as `owner/name` or its
  GitHub URL, for a repo already on your disk (the MCP server cannot clone: add a repo once from
  your machine with `aidc create --repo`).

### Fixed
- **A session name on both this machine and the cluster is never picked for you**: `aidc attach
  <name>` (and every command naming a session) used to go to the cluster's silently; it now
  refuses, saying to choose with `--backend docker` or `--backend kubernetes`.
- **`aidc list` with both Docker and a cluster is one table**: each session's WHERE says `this
  machine` or `cluster`, and STATUS is `running` or `stopped` on both. It no longer prints "No
  active aidc sessions." above the cluster's sessions. `aidc status` with no name shows the same
  table and one count (`Total sessions: 2 (1 on this machine, 1 in the cluster)`).
- **A cluster service is never moved onto an image the cluster lacks.** `aidc mcp start`,
  `aidc claude broker start` and `aidc git setup` on a cluster check this version's image can be
  pulled before they touch the running service, and refuse, naming `aidc k8s build`, when it
  can't. A failed build no longer takes your MCP server, broker or git agent down.
- **The cluster create's last line** is just `aidc attach <name>`.

## [2.0.0-beta.5] - 2026-12-02

The fifth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10): `aidc update` on
Homebrew finds new betas by itself and ends cleanly. From a 2.0 beta, `aidc update`.

### Fixed
- **`aidc update` on Homebrew refreshes Homebrew's copy of the tap first** (`brew update`), so a
  new release is there to install, and no longer prints an error after swapping itself out (it
  loads everything it needs before Homebrew removes the old keg).
- **`aidc user add` and `aidc user creds` retry the cluster's admission-policy check**, so one
  stale reply from the cluster no longer stops a user's setup.
- **Tests:** the git agent's rules test can no longer leave worktrees and branches in the real
  repo when interrupted, and the git requests test measures its timing so a busy machine cannot
  fail it.

## [2.0.0-beta.4] - 2026-12-02

The fourth 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10): the cluster MCP
server can be reached on your network (`mcp.kubernetes.expose: ingress`) where the network's DNS
answers for a name once its Ingress exists. From a 2.0 beta, `aidc update`; then
`aidc k8s build` and `aidc mcp start --backend kubernetes`.

### Fixed
- **`mcp.kubernetes.expose: ingress` on a network whose DNS answers for an Ingress's host only
  once the Ingress exists.** `aidc mcp start` used to require the name to resolve before making
  the Ingress, so it could never be exposed there. It now makes the Ingress, waits for the name
  (up to `AIDC_K8S_EXPOSE_DNS_WAIT` seconds, 90 by default) and keeps it only at a private
  address, removing it otherwise; a name that already resolves to a public address is still
  refused before anything is made.

## [2.0.0-beta.3] - 2026-12-01

The third 2.0 beta (a GitHub prerelease; the latest release stays 1.9.10): Docker and
Kubernetes at parity. From a 2.0 beta, `aidc update` moves to it; then rebuild the images
(`aidc rebuild`, `aidc k8s build`), restart the MCP servers and `aidc images prune`.

### Upgrading
- **One MCP token for both servers.** `~/.config/aidc/mcp-token` is now the source: the first
  `aidc mcp start --backend kubernetes` after upgrading puts that file's token into the cluster's
  Secret, restarting the cluster server if the Secret held another. Callers that read the file
  keep working; anything that kept the old cluster token must read the file again. Starting the
  cluster server from two machines needs the same token file on both.
- **Git settings.** `git.mode` and `git.storage_warn` now apply on both backends;
  `kubernetes.git_mode` and `kubernetes.git_storage_warn` still work as fallbacks.
- **Untagged images.** Images built before this version carry no aidc label, so
  `aidc images prune` cannot tell those untagged ones are aidc's: `docker image prune` clears
  them once.

### Added
- **Docker and Kubernetes at parity.** The cluster create takes `--trust-repo-config`,
  `--resume` and `--no-resume`, checks this version's images are in the cluster before making
  anything (refusing, with `aidc k8s build`, when they are not), warns when a taint freeze
  needs your MCP server and it is not running, and says when `share_plugins` or
  `share_scratchpad` is on but cannot apply. The Docker create takes `--cpu`, `--memory`,
  `--cpu-limit`, `--memory-limit` and `--gpu` (the CPU request is the session's CPU weight).
  `aidc status` with no name covers both backends; every command that serves a backend takes
  `--backend`; `aidc rebuild --backend kubernetes` rebuilds the cluster's images; `aidc config
  <session>` reads a cluster session's settings; `aidc sync` refuses `--backend docker`, with why.
  The README's "Docker and Kubernetes" lists each difference that stays and why.
- **`aidc k8s teardown --yes [--dry-run]`** removes what `aidc k8s setup` made (the system
  namespace, its registry and the registry's data) once no user remains.
- **`aidc images prune`** also removes aidc's own untagged images on Docker (every aidc build is
  labelled `org.aidc.image`).

### Fixed
- **Starting the cluster MCP server locked callers out of the Docker one.** Both used the
  token file, and a cluster start rewrote it with the cluster's token.
- **The tap's older `aidc@X.Y` formulas** are re-rendered from the current template on every
  release, so every line's formula provides the `aidc` command.
- **`aidc mcp token show --backend kubernetes`** prints the token file, the source.

## [2.0.0-beta.2] - 2026-12-01

The second 2.0 beta, a GitHub prerelease like the first: the latest release stays 1.9.10.
From beta 1 (installer): `aidc update --version v2.0.0-beta.2`. From a 1.x Homebrew install,
once: `brew uninstall aidc && brew install pacepace/aidc/aidc@2.0`. From then on `aidc update`
follows each beta and, at 2.0.0, puts you back on the plain `aidc` formula; `aidc images prune`
removes the images of older versions.

### Added
- **Moving between versions with `aidc update`, on Homebrew too.** `aidc update --version vX.Y.Z`
  and the new `aidc update --beta` work for Homebrew installs: aidc uninstalls the installed
  formula and installs the tap's `aidc@X.Y` (or `aidc`, for the latest release), putting the old
  one back if the new one does not install. A beta install's `aidc update` follows the next
  beta and then the release (GitHub's latest skips pre-releases), and reaching the release puts
  a Homebrew user back on the unversioned `aidc`. A release install never gets a beta unless
  asked. An installer update removes the older versions' folders.

### Fixed
- **`aidc@X.Y` links the `aidc` command.** The versioned formula was keg-only with no
  `bin/aidc`, so linking it gave no command; it now installs `bin/aidc` and declares the
  conflict with `aidc`, so the two are swapped, never both left installed.
- **`aidc images prune [--dry-run] [--backend docker|kubernetes]`.** Removes aidc's images of
  older versions, on either backend, keeping the current version's, any newer version's (an
  older CLI must not remove them from a shared registry) and any a container or pod still uses.
  Run again after a failure, it finishes the job. In a cluster it also removes the untagged builds a rebuild under the same version left
  in the registry (keeping every manifest a kept image's index lists), collects their layers and
  restarts the registry so it forgets them. It refuses while `aidc k8s build` is running.

## [2.0.0-beta.1] - 2026-12-01

A beta of 2.0, published as a GitHub prerelease: the latest release stays 1.9.10. Install it with
`aidc update --version v2.0.0-beta.1` (or `install.sh --version v2.0.0-beta.1`), and go back
with `aidc update --version v1.9.10`; Homebrew users get it only from `aidc@2.0`. A 2.0 beta
runs against an unreleased 3tears commit, pinned in `mcp/pyproject.toml`.

### Upgrading: Claude accounts on Docker (aidc 2.0)
The Claude account broker now runs on Docker too. Nothing changes until you add an account:
sessions keep their own `/login` or your long-lived token. To use it:
1. `aidc rebuild` (the dev image gains the broker's status line and rate-limit hook; the git
   image the amended limit report).
2. `aidc claude account add <name>` for each account: it builds `aidc/broker` and starts the
   broker container `aidc-claude-broker` the first time.
3. New sessions use it; existing ones keep their login until `aidc kill` + `aidc create`.
   `aidc git setup` moves the git agent to it.
On Kubernetes rebuild the broker and dev images (`aidc k8s build`) for the fixes below, then
`aidc claude broker start` and upgrade sessions.

### Upgrading: git approvals out of the git agent's reach (aidc 2.0)
Requests are now held and decided by a user of their own in the git container, `gitreq`; the
git agent can no longer approve, deny, push, open or merge a pull request, log the container
out, or change a mode. To upgrade:
1. Build the new git image: `aidc rebuild` on Docker, `aidc k8s build --only gitctl` on
   Kubernetes.
2. Run `aidc git setup` on each backend. It restarts the git container with its settings file
   (Docker) or adds the `gitreq` container and the `git-settings` ConfigMap (Kubernetes), and
   hands the existing request folder to `gitreq` with what is in it.
3. Create your sessions again (`aidc kill <name>`, `aidc create <name>`): a session's `gh`
   checks that the request folder is `gitreq`'s, so an older session's `gh pr create` says the
   folder is not set up.
4. Give sessions their own git mode again if you had (`aidc git mode <session> rules|ask`):
   per-session modes start again from your mode.
What changes in use:
- Answering the git agent's question in its terminal no longer approves. Once its question is
  answered, the agent reports the request's actual result (`git-requests show`, which now
  prints the holder's result). A decided request it reports as shown, naming no command; a
  request still waiting it reports as waiting for your `aidc git approve <id>` or
  `aidc git deny <id> "<why>"`, run on your machine. It
  checks the repo's protections for every request, never reusing an earlier check.
- On Docker an orchestrator approves by answering the git agent's question: `session_send git
  "Approve"` (or `"Deny: <why>"`) decides the waiting request the question names, as `gitreq`,
  and the result's `git_request` says what happened. Any other answer to such a question is
  refused unsent (`git_answer_unclear`), as is one to a question naming several requests
  (`git_request_ambiguous`), and a plain Approve or Deny sent while the agent has no question
  open (`git_request_not_waiting`): no request waits for it. When neither the agent's
  transcript nor its screen can be read, whether a question is open cannot be told, and the
  answer is refused as `git_transcript_unreadable`, retryable. A request already decided (by
  you, or by another answer that reached it first) is `git_request.already_decided` in the
  successful result, not an error. An approval the git container ran that failed (a push
  refused, not logged in to GitHub) is reported as a failure, `git_request.code`
  `git_request_not_decided` with `failed: true` and the container's reason, never as already
  decided: `git-requests approve|deny` now exit 3 when they decided nothing because the
  request was not waiting, and 1 only for a run that failed. A plain Approve or Deny sent while
  the agent's question names no request id aidc can read is refused,
  `git_request_not_named`, never queued as a prompt behind the menu. When another dialog
  (a permission prompt) replaces the question after Enter, the result names it (status
  `dialog_open`, `question_answered: true`, `dialog`) rather than saying the screen could not
  be read or that the question is still open. When the git container's answer cannot be
  confirmed either way (it did not say it was done, and neither the request's result nor
  the waiting list could be read after), the result is `git_request_outcome_unknown` and
  says to check the request before answering again, never to send the answer again. Two
  answers sent together (from two orchestrator sessions) are decided and put to the question
  menu one at a time; a second answer for the same request returns at once, status
  `answer_in_progress` (`git_request.in_progress`), having done nothing, rather than wait out
  the first one's push. A request decided (by this answer or another) whose question was
  already answered, with no menu left on screen or one about another request, is status
  `decided_no_question` and says not to re-send, never that the question is still open in
  the git agent's terminal; another request's menu is never touched. A permission prompt in
  the menu's place before anything was chosen is status `dialog_open` with
  `question_answered: false` (`dialog_on_screen`). Each tmux command of the menu answer is
  stopped after 15 s (`menu_timed_out`: whether the option was chosen is not known), so a
  hung exec cannot hold up later answers. On Kubernetes this comes with the per-user MCP
  server.
- The git image's build context now takes the sessions' own `gh` stand-in, transcript mirror and
  hook writer from `.devcontainer/`; build it with `aidc rebuild` or `aidc k8s build`, not with a
  bare `docker build gitctl/`.
- Asking the git agent to push, open or merge a pull request makes a request too, which waits
  for your `aidc git approve`.
- `gh issue list|view|create|edit|comment|close|reopen` and `gh api` on the issue endpoints work
  in sessions and in the git agent, through the git container. They run at once, on repos you
  added only, with no AI attribution, and never delete, transfer or lock an issue.
- `aidc logs git --component gitreq` shows the request holder's log on Kubernetes.
- The `gh` stand-in takes `-C <dir>`, as `git -C` does: `gh -C <working copy> pr create ...`
  (also right after the subcommand, and anywhere in a `gh issue` call). Real gh has no `-C`. The
  git agent must not `cd` (Claude Code asks before a cd followed by git, and nobody answers in
  the git container), and the stand-in finds its working copy from a folder, so the agent names
  the folder instead. Sessions have it too, because the stand-in is the same file. It gives no
  new access: the holder still checks every request, whatever folder it came from.
- The git agent never changes folder: its hook refuses `cd`, `pushd` and `popd`, and, with a
  reason saying what to write instead, any call Claude Code would stop at its own safety prompt
  for (unquoted globs, redirects outside `/dev/null` and `/tmp`, writes to protected paths,
  commands it cannot parse), which nobody is there to answer.
- The git agent no longer stops at a "Do you want to proceed?" prompt for a call its allow list
  allows, such as `git -C <worktree> log` reading a working copy outside its own folder. Its
  hook now allows explicitly each call that is on the list and passes its checks, instead of
  leaving it to Claude Code's own check, which asked with nobody there (three times in live
  runs). Calls off the list are still refused, and so are the safety shapes the hook knows; its
  question tool is left alone, so the question still opens. This is wider than before: a listed
  call that trips a Claude Code safety prompt the hook does not know (one a later Claude Code
  adds, say) now runs, where it used to be refused. So the hook logs every call it allows, with
  the rule that matched, to `~/.cache/gitctl/hook-allow.log` in the git container, and records
  the Claude Code version its known shapes were checked against (2.1.332), to check again on
  each upgrade. The agent's security does not rest on the list (`git` alone can run any
  command): it holds no credential, and gitctl checks every request.
- `session_exec` answers `timeout` when a command that left a child running in the background
  times out, instead of failing with `PermissionError` from killing it; the failed kill is
  logged.
- The git agent's Claude runs in `~/work` in the git container, not in its home. Claude Code
  trusts a home folder for one run only, so after every restart the agent stopped at the
  folder-trust prompt with no one there to answer it. Each start now marks `~/work` trusted and
  onboarding done in the agent's `~/.claude.json`, keeping its login and the rest of the file;
  when it cannot, one line in the agent's claude window names the file and the step that failed.
  The first start after the upgrade begins a new conversation (the old one stays in the home's
  project folder); restarts after that resume it as before.
- `session_status` no longer calls a session's Claude `starting` while it waits at the
  folder-trust prompt or at the prompt for a folder added with `--add-dir` ("Adding a new
  directory"): it shows `turn: "idle"`, `why: "claude_not_at_prompt"`, and the new `dialog`
  field is `trust_prompt` or `add_dir_prompt` (it is absent otherwise). A hook that says a turn is running
  still decides. `session_interrupt` no longer sends Esc to that screen, which would exit Claude.

### Upgrading: the MCP server on 3tears (aidc 2.0)
The MCP server is now served by 3tears-mcp (design 13). Tool names, arguments, descriptions
and the envelope are unchanged; what an MCP caller sees differently:
- **A failed call is now an MCP error result.** The envelope `{ok: false, error, error_code,
  data?}` is still the content (as text and as `structuredContent`), and the result now has
  `isError: true` with the same code under `_meta["threetears.mcp/error"]`
  (`{code, message, retryable, argument?}`). `retryable` is design 10 D6's new Retryable column:
  `cli_failed` and `invoke_busy`. A caller that branches on the envelope keeps working; one
  that treats `isError` as a transport failure should read the envelope first.
- **Input schemas are self-contained.** An optional parameter is listed as `type: [<type>,
  "null"]` rather than `anyOf: [<type>, null]`, and schema titles are gone. Null for an optional
  argument and a whole number sent as text (`"5"`) are still accepted, as before; leaving the
  argument out and sending a real number are the forms to use. Other arguments a schema refuses
  answer `INVALID_ARGUMENTS`, naming the argument, before the tool runs.
- **`published-tools.json` gives each tool's `mesh_name`** (`aidc.<tool>`), its name on a
  3tears mesh; the local names are unchanged.
- **Progress**: with a `progressToken`, `session_create` and `session_invoke` send
  `notifications/progress` for each phase, beside the log line each phase already sent.
- **Live resources**: a client subscribed to `aidc://sessions/<name>/status` (or
  `aidc://sessions`) on its MCP session is sent `notifications/resources/updated` when a prompt
  goes in, a reply is delivered, or the session is created or interrupted (a scoped server
  reports only the sessions in its scope).
- **Scoped servers**: a resource of a session outside the scope is refused as a JSON-RPC error
  rather than read as a JSON body holding `error`; `aidc://config` is not listed there.
- **Logs go through 3tears-observe**, each tool call's lines carrying a correlation id; the
  access log is unchanged. Tracing export (`AIDC_MCP_OTEL_ENDPOINT`) and metrics
  (`AIDC_MCP_METRICS=true`, at `/metrics`) are off unless configured.
- **Kill and create every session again after upgrading.** A 2.0 session's Claude reports its
  state through Claude Code hooks (busy, idle, waiting on a permission prompt); aidc no longer
  reads the screen for it. A session created before 2.0 reports nothing: `session_status` shows
  `turn: "unknown"` (`why: "session_predates_hook_events"`) and `session_send` refuses it with
  the new error code `session_outdated`. The git agent is not killed and created: rebuild its
  image and set it up again (`aidc rebuild`, then `aidc git setup`).
- **Three error codes are retired**: `claude_not_running`, `paste_failed` and
  `turn_not_finished`. Only the synchronous `session_run` returned them, and it is no longer
  offered; `session_send` queues a prompt Claude cannot take yet and says why in
  `waiting_reason` (where `claude_not_running` stays a reason). A caller that branches on them
  can drop those branches; nothing sends them.
- **Only the session's own Claude reports its state**: the one in tmux window `main:claude`. A
  headless `session_invoke` run, or a `claude` started in another window of the session, no
  longer moves its busy and idle state. A session whose Claude runs aidc's hooks but writes no
  event (its transcript mirror missing or not writable) reports `why: "hook_events_missing"`
  after two minutes and logs it once.
- **One process per state dir**: `aidc-mcp`'s state is a SQLite file (`aidc-state.sqlite`) in
  its state dir, read in from 1.x's files on the first start (they move to `migrated-1x/`; a file
  that cannot be read is named in the log). A second server on the same dir stops at start
  with `state_store_unavailable` in its log.
- **A rotated token** (`aidc mcp token rotate`) refuses an MCP session opened with the old
  token on its next message.
- **`file_put` overwrites an existing file** (#76: it failed on every overwrite in sessions on
  the current image).
- **The audit resources work**: `aidc://sessions/<name>/audit` and `.../audit/<file>` read the
  session's audit trail in its audit sidecar. They looked for an `audit:` line `aidc status`
  does not print, and for a host folder the `aidc-mcp` container does not mount, so they
  answered "audit dir not found" for every session. The listing's `audit_dir` is the trail's
  host folder (on Kubernetes `pvc:<namespace>/<claim>`), and a file's `path` its place in the
  sidecar (`/var/aidc/audit/<file>`).

### Upgrading: the MCP server on a 3tears mesh (aidc 2.0)
The MCP server can now also serve its tools on a 3tears mesh, as a tool server on NATS, beside
its MCP endpoint or instead of it (design 13). Nothing changes until you turn it on: the
default is the MCP endpoint alone.
- **`mcp.faces`** in the aidc config: `local` (the default, the MCP endpoint), `mesh`, or
  `both`, served by one server over one service (one set of queues, webhooks and deliveries).
  `aidc mcp start` passes it to the server as `AIDC_MCP_FACES`, and refuses a value it cannot
  serve before anything changes.
- **The mesh face's settings**, read only when `mcp.faces` is `mesh` or `both`:
  - `mcp.mesh_nats_url`: the mesh's NATS, `nats://<host>:<port>` (or `tls://`).
  - `mcp.mesh_namespace`: its subject namespace (`3tears` when empty).
  - `mcp.mesh_pod_id`: the tool pod id the mesh registered for this server.
  - `mcp.mesh_issuer`: the issuer the hub verifies that pod's identity with.
  - `mcp.mesh_key_file`: this server's Ed25519 identity key, a PKCS#8 PEM file (`~` expands).
    It is mounted read-only into the server, at `/aidc-mesh/identity-key.pem`.
  - `mcp.mesh_customer_id`: optional; the customer claim of the server's own identity token
    (3tears' platform-pod value when empty).
  - `mcp.mesh_jwks_root_key`: the hub's JWKS root public key, which the server pins to verify
    the hub's signed key set (not a secret). Passed as `THREETEARS_HUB_JWKS_ROOT_PUBLIC_KEY`.
  - On Kubernetes, how the server's pod reaches the mesh's NATS (the pod has no DNS):
    - `mcp.kubernetes.nats_address`: NATS's IPv4 address as the cluster reaches it (its
      Service's cluster address when it runs in the cluster); otherwise the URL's host is
      resolved on your machine;
    - `mcp.kubernetes.nats_namespace` and `mcp.kubernetes.nats_pod_label` (`app=nats`): NATS's
      own pods when it runs in the cluster.
  The server mints its own identity token from the key, presents it to NATS (callout auth)
  and on its registration, and answers only calls the mesh's registry forwarded with a
  hub-signed caller identity and a proxy assertion for that call (3tears' rule: no other way
  in).
- **On the mesh a tool is `aidc.<tool>`** (`published-tools.json`'s `mesh_name`). The
  registry's per-tool grants decide who may call each one; a caller without a grant is refused
  by the registry (`TOOL_NOT_AUTHORIZED`) and never reaches aidc. `AIDC_MCP_ALLOWED_SESSIONS`
  still limits the server's sessions on top of the grants, and the taint gate holds, as on
  the MCP endpoint.
- **Blocking `session_invoke` is not on the mesh**: it cannot be cancelled from there, and it
  would sit inside the registry's call deadline. `published-tools.json` gives it a null
  `mesh_name`. Use `session_invoke_async`, and `session_interrupt` with `target: "headless"`.
- **`conversation_id` is not an argument on the mesh.** It is the caller's conversation, as
  the hub signed it into the call's identity: the mesh's schemas leave it out, and a call that
  sends one is refused with `invalid_argument`. A tool that reports back to a conversation
  (`session_invoke_async`) is refused the same way when the call carries none.
- **How a mesh caller reads a failure.** On 3tears' `ToolCallClient` a failed call raises
  `ToolCallError`. aidc's own code (design 10 D6) is `exc.metadata["error_code"]`, and
  `exc.content` is the envelope `{ok: false, error, error_code, data?}`, unchanged. Where one
  of 3tears' platform codes means the same thing, it is `exc.error_code`:
  `MALFORMED_REQUEST` for `invalid_argument`, `outside_repo` and `path_not_allowed` (fix the
  call), `PERMISSION_DENIED` for `out_of_scope`, `create_not_allowed` and `tainted` (the
  authorizer's refusals). Every other aidc code has no platform code and arrives as
  `UNKNOWN`, so branch on `exc.metadata["error_code"]`. Earlier builds left `exc.error_code`
  `UNKNOWN` for every aidc failure, and the older 3tears client they were built on dropped
  the metadata and content altogether. The MCP endpoint is unchanged: its protocol code stays
  aidc's own.
- **Progress and log lines** of `session_create` reach a mesh caller that asks for them, as
  they reach an MCP caller.
- **Every mesh call is in the access log** (`mesh_call`: the tool, the outcome, the verified
  caller, its conversation, why a refused call was refused), including calls refused before
  any tool ran. Each one is also published as a 3tears agent-audit event (`tool.call`). The
  access log stays the record. A publish that fails is counted, and `aidc mcp status` shows
  the count.
- **Every callback carries `delivery_id`** (design 10 D5), on the webhook too, mesh or not.
  It is the same on every retry, and on the mesh copy below. A reply's id is derived from the
  reply, so the same reply re-read after a restart has the same id. A `session_resend` gets a
  new one. The field is additive: a receiver that does not read it is unchanged. The
  `session_invoke_async` result carries it too, beside its `content` and `ok`.
- **With the mesh face on, every callback also goes out on the mesh**, with the same body, on
  the server's own subject `<namespace>.tools.events.<pod id>.deliveries`: 3tears' tool-pod
  event subject for the server's pod (`Subjects.tool_pod_events(<pod id>, "deliveries")`),
  held in the registry's `<namespace>-tool-events` stream (memory storage, bounded by age and
  bytes; a broker restart that loses every copy loses what it held, so the webhook stays the
  copy that survives that). It is published to
  JetStream with the `delivery_id` as its message id. It is retried on the webhook's schedule
  and dead-lettered apart from the webhook (dead-letter reason `undelivered:mesh`), and
  delivered once there from the same watermark. It never holds back the webhook: the webhook's
  delivery, its record and the next reply go on as before while the mesh copy is retried by a
  task of its own, from a durable outbox that a restart resumes with the same `delivery_id`.
  A consumer of both copies handles the first and drops the other by `delivery_id`. The
  server's own grant publishes the subject; an orchestrator reads it as an agent the operator
  granted the server's pod (`tool_pod_event_grants`), through the one consumer that grant
  names (design 10 D5).
- **`mcp.mesh_pod_id` must be the canonical uuid of the server's tool pod** (its
  `tool_pods.id`: lowercase, hyphenated). Any other spelling refuses the server at start
  (`server_start_refused`, reason `mesh_config`), naming the canonical form when the value is a
  uuid written another way.
- **A mesh identity key that does not load refuses the server at start** (unreadable, or not
  an Ed25519 PEM), logged as `server_start_refused` with reason `mesh_config`.
- **Dead letters are bounded**: the newest 1000 of each reason are kept (the webhook's, and
  each channel's), the oldest past that removed and the removal logged (`dead_letters_pruned`).
- **`aidc mcp status`** reads the server's own `/status` (behind the bearer). It shows the
  faces, and with the mesh face on: whether the face is connected and registered, its tools,
  any the registry refused, its failed audit publishes, and its deliveries on the subject
  (published, failed attempts, dead-lettered).
- **The server's state can be on Postgres** (TRS-25):
  - `mcp.state_l3_url_file` names a file whose first line is a `postgresql://` DSN. The server
    then keeps the same collections on 3tears' Postgres L3 instead of the SQLite file in its
    state dir, and makes the tables it needs when they are missing.
  - The database (or the DSN's schema) must be that server's alone.
  - The DSN is never on a command line: on Docker the file is mounted read-only. On Kubernetes
    it is the Secret `aidc-mcp-state-l3`, replaced on every start; a changed DSN restarts the
    server. The pod's egress to Postgres is the policy `aidc-mcp-state-l3`, set by
    `mcp.kubernetes.state_l3_address`, `state_l3_namespace` and `state_l3_pod_label`, as for
    NATS.
  - Unset, nothing changes. A state dir moved to Postgres does not carry its SQLite file's
    rows over.
- **On Kubernetes** `aidc mcp start` with the mesh face on keeps the key in the Secret
  `aidc-mcp-mesh-identity`, replaced on every start; a changed key restarts the server. It
  allows the pod's egress to NATS in a policy of its own, `aidc-mcp-nats`, and removes both when
  the mesh face is off.
- **One image**: `aidc/mcp` now carries the mesh face's packages (the NATS client, the
  3tears tool server, registry client and agent-audit), so it is larger. A server serving
  only its MCP endpoint loads none of them except the modules of the NATS client and 3tears-epoch,
  which 3tears-mcp imports when they are installed, and it connects nowhere.

### Upgrading: your MCP server in the cluster (aidc 2.0, Kubernetes)
- **Each session's transcripts and Claude Code hook events reach your MCP server** through a
  claim of yours, `transcripts`, made by the first `aidc create` or `aidc git setup` that needs
  it (`kubernetes.transcripts_size`, default 10Gi, on the session class). Each session mounts only
  its own folder of it, at `/var/aidc/transcript-out` as on Docker. Sessions created before this
  have no mirror: kill and create them again, and run `aidc git setup` for the git agent.
- **`aidc mcp` runs your own server in the cluster** when your config's backend is kubernetes
  (or with `--backend kubernetes`): start, stop, status, logs, token rotate and token show, as
  on Docker. Before the first start: an admin runs `aidc user add <you>` again (your Role may now
  read your MCP token's Secret, by name), and `aidc k8s build` builds the `aidc/mcp` image, which
  now carries the aidc CLI, kubectl and yq. Your token is kept in that Secret and copied to
  `~/.config/aidc/mcp-token`. New settings: `kubernetes.mcp_state_size` and
  `kubernetes.api_endpoints` (README, Kubernetes backend). Start asks the running server's
  pod which allowed API server address it reaches (your kubeconfig's, and every control-plane
  node's when that is one of them) and uses that one, restarting the server only when that
  address changed; when it reaches none, start says to set `kubernetes.api_endpoints`, with the
  error it met. With that control-plane node down, run `aidc mcp start` again.
- **Reaching it:** in the cluster at `http://aidc-mcp.aidc-u-<user>.svc:7878/mcp`, from any
  namespace but yours; on your network with `mcp.kubernetes.expose: ingress` at
  `https://mcp-<user>.<kubernetes.ingress.domain>/mcp`, on your pages' class and certificate,
  only where that name resolves to a private (VPN/LAN) address.
  Always with the token. It may post only to your `orchestrator.callback_url` host and port
  (`mcp.kubernetes.callback_address` when the cluster reaches it at another address). A session
  may no longer be named `mcp` on Kubernetes.
- **A tainted cluster session is frozen by your MCP server** (taint response `freeze`, the
  default): its policy sidecar tells the server on its own port, and the server, which also
  looks at every session's flag each minute, cuts every way out of the session and marks it.
  `aidc status` says `freeze: FROZEN`, or `PENDING` while your server is not running.
  `aidc egress add` and `aidc network add` refuse a tainted session. The first `aidc create`
  makes your MCP server's Service (its address is the webhook's), and `aidc mcp stop` keeps
  it. Create sessions again to give them the webhook.
- **`session_create` and `session_mcp_set` through your cluster server** (with
  `mcp.session_create: true`): a session made there needs no repo (it starts at your disk's top,
  `/home/<user>`), keeps running and answering with your machines off, and reports the cluster
  create's steps as progress. Its git identity is not bridged from a machine: set it in the
  session.
- **A session's hook events are pruned by the session's own hook writer** (the newest 200 are
  kept), no longer by the MCP server, which only reads them; on both backends.
- **Build the `aidc/mcp` image through aidc** (`aidc rebuild`, `aidc k8s build`): its build
  context now stages the CLI beside it, so a bare `docker build mcp/` fails.
- **Your Claude accounts, set up once for every cluster session.** `aidc claude account add
  <name>` starts your Claude account broker (`claude-broker`, in your namespace) and runs
  Claude's own login in it; every session created after that starts logged in, with the active
  account. `aidc claude account list|use|remove` and `aidc claude broker
  start|stop|status|logs`. With several accounts the broker moves on to the next one as each
  reaches its weekly threshold, or a session hits its rate limit (`claude_accounts`,
  `claude_account_switch: auto|wait`), and a session keeps its conversation. Build its image
  first: `aidc k8s build` (it builds `aidc/broker`). No admin step is needed.
- **A cluster session's Claude config dir moved** to its own folder of a new claim of yours,
  `claude-config` (`kubernetes.claude_config_size`, default 20Gi, on the session class), which
  the broker writes credentials into; a session's conversations and memory are now your disk's
  `.claude/projects`, shared by all your sessions (one history per repo); each session's
  transcript mirror (what your MCP server delivers from) and audit trail still hold only its own
  conversations, the ones its Claude's hooks named. A new cluster session starts a new
  conversation; a restarted or upgraded one resumes its own newest (by id), never another
  session's in the same repo. Create sessions again
  to move them: a new session's Claude config is filled once from the old home's (login and
  settings kept); conversations stay in the old home claim until the session is killed. `aidc
  git setup` moves the git agent's Claude config, its own history included. Kill also removes a
  session's Claude config dir.
- **Until you add an account**, a cluster session logs in itself (`aidc attach`, `/login`), or
  gets the one-year inference token `aidc claude-token setup` stores (from `claude setup-token`)
  as `CLAUDE_CODE_OAUTH_TOKEN`, from a Secret of its own, when no broker runs.
- **One Claude history per repo across the cluster and your machines** (`aidc sync`): a
  Syncthing pod in your namespace (`aidc sync start|stop|status|logs`, image
  `docker.io/syncthing/syncthing`, pinned) syncs your disk's `.claude/projects` with each
  machine's `~/.claude/projects` both ways (`aidc-claude-projects`), and takes each machine's
  shared Claude files from `~/.claude` one way (`aidc-claude-shared`), reaching only the machines under `sync.peers`, over your LAN or VPN; `aidc sync
  setup --hooks` on each machine (ignore list, the conversation lease hooks, a Mac's alias
  folders), `aidc sync reconcile`, `aidc sync push-settings`. Cluster sessions link the synced
  `CLAUDE.md`, `rules/`, `skills/`, `agents/`, `commands/` and `keybindings.json`, take a
  conversation's lease, and start a new conversation rather than continue one open elsewhere.
  A prompt sent to a cluster session whose conversation is open on another of your machines
  waits, `waiting_reason: "conversation_held_elsewhere"`, tried again each minute until that
  machine has let it go. Two Syncthing folders: `aidc-claude-projects` (conversations and
  memory, both ways) and `aidc-claude-shared` (CLAUDE.md, rules, skills, agents, commands,
  keybindings: from your machines to the cluster only, read-only in sessions). Run `aidc sync
  setup --hooks` again on each machine: the hooks now call the `aidc` on your PATH.
  Create sessions again for these.
- **`session_status` and `session_list` give `claude_account`** for a cluster session whose
  login is your broker's: `{account, notice, at}`, the notice saying what needs you (a switch
  waiting, a failing renewal, no account that can be used); null otherwise.
- **A prompt refused at an account's usage limit is sent again on the next account.** Claude
  Code's limit menu ("What do you want to do?") used to stay up after the broker had moved the
  session to another account, holding every queued prompt, and the refused prompt was never
  run. Once the session's account has changed since the limit, aidc closes the menu and puts
  the refused prompt back at the head of the session's queue, on both backends, with no one at
  the keyboard; nothing queued after it goes in first, even when the menu is slow to close. Where it has not (`claude_account_switch: wait`, or every account spent) the
  menu stays for you, and `session_status` and `session_list` name it (`dialog:
  "limit_menu"`).
- **A cluster session's status line** runs through aidc (it reports the weekly usage to the
  broker), and still shows your own (`settings.json` statusLine) with the account's name.

### Upgrading
- **The orchestrator's config section is now `orchestrator:`.** In `~/.config/aidc/config.yaml`,
  rename the top-level section holding `callback_url` (and `send_speaker`,
  `turn_settle_seconds`) to `orchestrator:`, keys unchanged, before restarting `aidc-mcp`, or callbacks stop with an error naming `orchestrator.callback_url`
  and the section still to rename; `aidc mcp start` warns about it too.
- **The sender header takes effect when `aidc-mcp` is updated and restarted**, with no session
  kill or create of its own. A prompt queued by the earlier `aidc-mcp` gets its header when the queue is loaded, unless it
  is already in a session's input box.

### Fixed
- **A `session_invoke_async` result is no longer lost when the webhook fails.** It was POSTed
  once; it is now delivered as a reply is: retried on the same backoff and 30-minute budget with
  the same `delivery_id`, stopped at once by a permanent 4xx, and, when it cannot be delivered,
  kept as a dead letter of its own (reason `undelivered:async`, the body held once). A result
  still being retried when `aidc-mcp` restarts is sent again after the restart, with the same
  `delivery_id`. With the mesh face on, its copy on the mesh subject is retried and
  dead-lettered as a reply's copy is, and never delays the webhook. The body is unchanged.
- **`session_status` names a session that does not exist `no_such_session`**, as every other
  tool does, on both backends. It returned `cli_failed` whenever `aidc status` refused, so a
  caller could not tell a missing session from a CLI that failed. Any other failure, or one
  where whether the session exists cannot be told, is still `cli_failed`.
- **The git agent gets the broker's login the first time it moves to the broker.** Filling its
  new Claude folder from its old one copied the old folder's 0755 over the 0770 aidc gave it, so
  the broker could not write the agent's credentials ("could not write git's credentials") until
  the next `aidc git setup` (Docker) or pod start (Kubernetes). The fill now leaves the folder's
  owner and mode as made.
- **`aidc mcp start` finds the image build made on this machine when your kubeconfig names
  another address for the cluster.** `aidc k8s build` recorded the digests it pushed under the
  builder kubeconfig's API server URL only, so a user kubeconfig that reaches the same API
  server through a load balancer, a tunnel or 127.0.0.1 got "no record here of the ... image's
  last build" and a running server kept its old image. The digests are now recorded under the
  cluster's CA certificate too, and start finds them under either. Run `aidc k8s build` once
  more for the record to carry the CA.
- **An answer to the git agent that lost a race to another answer is not reported as failed
  when the git container is older than the MCP server.** A git container from before the
  not-waiting exit status exits 1 when another answer decided the request first, and the MCP
  server reported "carried out and FAILED". On exit 1 the server now reads the request's
  recorded result: done or denied by the other answer is `already_decided`; only a failed one
  is a failure.
- **`--help` on a session verb is its help, and nothing else.** `aidc kill --help` (and
  `-h`, and the same for attach, logs, status, restart, upgrade, proxy, network, egress and
  refresh) asked the configured cluster for a session named `--help`, said "the configured
  cluster did not answer" when kubectl refused that name, and printed the Docker help. A
  `--help` after a session's name, as in `aidc kill demo --help`, was ignored by the verb, which
  ran on the session. Now `-h` or `--help` anywhere on the line prints the help of the backend
  `--backend` names, else your default backend's and then the other's, and asks no backend.
  A cluster that answers the lookup with an error (Forbidden, say) is now said to have
  answered with that error, not to have not answered.
- **A usage report is credited only to the account that produced it.** After a session's first
  call hit one account's weekly limit and the broker switched it, its status line reported that
  account's week under the new account's name, and the broker marked the new account at its
  threshold. The status line now skips numbers from a call older than the switch, and the
  broker counts no report carrying another account's week. A report whose call answered after
  the switch is the named account's even when another account's week resets at the same hour
  (Claude rounds reset times to the hour), so two such accounts each keep their own usage and
  threshold; only a report the status line could not judge, carrying another account's usage
  and reset time both, is left out.
- **The status line no longer shows the old account's week under the new account's name**
  right after a switch (`week 100% [second]`). It leaves the number out until the new
  account's first call, the user's own status line included.
- **A session's limit event is authoritative.** A weekly limit hit in a session makes that
  account's usage 100% until its week resets; `aidc claude account list` shows each usage
  number's source and age, so an hours-old 70% is not trusted blindly.
- **Renewal no longer runs a prompt every minute for an hour.** Claude Code refreshes only in
  its last minutes before expiry; a prompt that found the token not due yet is now logged once
  as such and tried again in that window, never as `could not renew ...: ok`. A real failure is
  still recorded and shown.
- **Renewal of an account at its weekly limit is no longer a failure every minute.** Claude
  refuses the renewal prompt then. The broker now judges a renewal by the stored token (Claude
  Code refreshes before the call it refuses), takes a limit refusal before Claude's own refresh
  window as not due yet, waits for that window after any other early failure, and clears a
  recorded failure when the token is found renewed already. A renewal that fails inside the
  window is still shown as RENEWAL FAILING.
- **`aidc mcp start` puts a running cluster MCP server on an mcp image rebuilt under the same
  tag.** It restarted the server only when its API address changed, so an image from `aidc k8s
  build --force` was taken only by a stop and a start. The build now records the digest of each
  image it pushes in `~/.local/state/aidc/k8s-images`, and start puts that digest on the
  server's pod template: a new one replaces the pod, the same one leaves a running server
  alone. Without a record on this machine (the image was built elsewhere) start keeps the
  server as it is and says so.
- **`aidc claude broker start` runs a broker image rebuilt under the same tag.** It said
  "deployment unchanged" and kept the old pod; now it restarts the broker then, as `aidc git
  setup` does the git container. Its accounts are kept.
- **`aidc claude account use --help`** (and every other `aidc claude` verb with `--help` or
  `-h`) prints the help instead of passing `--help` to the broker as an account name.
- **A turn nobody sent is no longer credited to the orchestrator's last prompt.** A prompt
  Claude Code held while it worked and ran next (a person typing then, or the git container
  pasting a new request's notice) opened a turn delivered with `prompt_origin`
  `"orchestrator"` and the id of the orchestrator's earlier prompt. It is now delivered as
  typed at the terminal (`"terminal"`, the prompt quoted), as when Claude is idle; a held
  prompt the MCP pasted still answers its own prompt id.
- **A new cluster session starts at Claude's prompt.** Its first `~/.claude.json` is seeded as
  on Docker, from this machine's minus its account and every other project's state (an empty one
  when there is none, as for a session your MCP server makes), with onboarding marked done and
  the session's start folder trusted. This project's state is found under this machine's path
  (a Mac's `/Users/<you>/...` too) and carried to the session's `/home/<user>/...`. A session
  launched with bypassed permissions (claude_mode `yolo`, the default, or `bypassPermissions`)
  skips the bypass-permissions warning too (`skipDangerousModePermissionPrompt`, in its managed
  settings). It used to open on the theme picker, the security notes, the folder-trust prompt
  and that warning.
- **The git agent's question reaches the orchestrator in ask mode** (Docker and Kubernetes).
  Its Claude ran in `dontAsk`, which refuses AskUserQuestion, so the question came out as plain
  text and an orchestrator's Approve or Deny decided nothing. It now runs in the default mode,
  and its managed PreToolUse hook denies whatever the managed allow list does not allow, so
  it may do what it could before, plus one thing the list always meant to allow: writing its
  pull request texts under `/tmp`. The list said `Write(//tmp/**)`, a rule Claude Code accepts
  but matches nothing against, so every write there was refused; it now says `Edit(//tmp/**)`,
  which covers Write, Edit and NotebookEdit. A Bash command using `$'...'` or `$"..."` quoting,
  or a `#` comment, is refused, as a command substitution is. Rebuild the gitctl image.
- **An orchestrator's answer to the git agent's question lets the agent go on.** The answer
  decided the git request, but its text waited to be pasted behind Claude's question menu, which
  takes no typed text, so the agent sat on its question and could ask about nothing else. Now
  the MCP server also chooses the same option in that menu (arrow keys, the pointer read back,
  then Enter) and pastes nothing: `session_send` says status `answered_question`. When the menu
  cannot be answered, the decision still stands and the result says so (status
  `question_open`, `question_answered: false`, `question_not_answered`: why). It counts the
  question answered only when the screen, read again after Enter, shows Claude's input box or
  a question about another request: an empty or unreadable capture is `screen_unread`, and a
  failed key press `keys_not_sent`. Which question is open is decided in one place for the
  answer, the menu and session_status: the menu on screen when the screen can be read (the
  transcript copy lags it), else the question the agent's current turn waits on, never one a
  cut-off turn left unanswered. The question's
  options suit both readers: Approve reads "Carry out this request (decided outside the
  agent: by the orchestrator, or with aidc git approve)", and the agent names the approve or
  deny command only when `git-requests show` says the request is still pending after its
  question. A full send queue no longer refuses such an
  answer (it is not queued). Rebuild the gitctl image.
- **session_status tells a question from a permission prompt.** Claude Code raises the same
  notification for both; a session on its question menu now says why `waiting_on_question`
  (and dialog `question`), and `waiting_on_permission` is kept for permission prompts. A prompt
  queued behind the question waits as `claude_asking_question`, and one behind another dialog
  no longer claims session_status names a first-launch screen.
- **A watch no longer delivers a turn that ended before it started.** A turn cut off in an
  earlier Claude run is closed by Claude Code's own "No response requested." line only when the
  next prompt comes; the watcher delivered that as a fresh reply. It is history, and skipped:
  any such turn whose last line is older than the watch's anchor (set when the watch starts,
  and again when it is registered after an MCP restart) by more than 30 seconds, the slack for
  the session's clock and the MCP server's, is not delivered.
- **A prompt is no longer held behind Claude's startup hint.** With the cursor drawn over the
  hint's first letter (Claude Code 2.1.332), the MCP server read the hint as unsent text and held
  every prompt to a new session as `input_has_text`.

### Changed
- **A pasted prompt says who sent it.** Every prompt `session_send` pastes opens with
  `[Sent through aidc by <sender>, from conversation <id>. Not typed at this terminal.]`, then a
  space and the prompt, so the session's Claude never reads an orchestrator's or a person's send
  as typed at its terminal. The sender is "the orchestrator", or "a person, through the
  orchestrator" when `sent_by` is set; the conversation is the call's own `conversation_id`. In a
  batch each prompt keeps its own header. A prompt starting with `/` or `!`, or an empty one, goes
  in as given. Queue previews, dead letters, notices and `working_on` show the prompt, not the
  header. Design 10 S8.

### Added
- **The Claude account broker on Docker** (`aidc claude account add|remove|list|use`,
  `aidc claude broker start|stop|status|logs`), the same broker and switching as on Kubernetes:
  accounts on a volume only the broker mounts, the active account's credentials without the
  refresh token in each broker session's own Claude config dir, switches reaching running
  sessions with the conversation kept, renewal by Claude Code itself, the git agent included.
  A broker session's audit trail holds its Claude conversations as any other session's does:
  its audit sidecar mounts the session's folder read-only and copies them from its `projects/`
  (they are no longer on dev-home, where it reads them for other sessions).
- **`sender_label` on `session_send`**: optional, names the sender in the header (one line,
  brackets removed, at most 120 characters). Declared in the input schema.

## [1.9.11] - 2026-12-23

A security fix alone.

### Upgrading
- **`aidc update` is enough for the sessions you create yourself.** If the MCP server creates
  sessions (`mcp.session_create`), also run `aidc rebuild`, then `aidc mcp stop` and
  `aidc mcp start`. Existing sessions keep the compose file they were created with; make a session
  again (`aidc kill`, `aidc create`) if you do not trust the repo config it was created from.
- **Run `aidc config` after the update.** It names a value in your own config that is now refused,
  such as an `audit_dir` with an apostrophe or a dollar sign in it.

### Security
- **A repo can no longer add to what `aidc create` makes.** Two files a session can write were
  copied unchecked into the compose file of the next session created from that repo, where a quote
  and lines of their own could add a service: `claude_mode` and `claude_resume` in the repo's
  `.aidc/config.yaml`, and `user.name` and `user.email` in its `.git/config`. Every setting a
  repo's config is read for now has to have the form its key takes, there and in your own config:
  a value that does not stops the command, naming the file and the key, before anything is made.
  The git name and email are escaped, and not used at all with a line break in them. 2.0.0-beta.30
  has the same protection.

### Changed
- The MCP server's dated exception for `certifi` is gone: the release it let in early is past the
  14-day wait. The installed versions are the same.

## [1.9.10] - 2026-10-25

### Upgrading
- **Takes effect when `aidc-mcp` is updated and restarted.** Sessions need no kill or create.
- **Downgrading:** drain or cancel the send queues first. An older `aidc-mcp` ignores the saved `in_box` mark, so a batch already pasted into an input box would load as waiting and could be pasted a second time.

### Changed
- **Prompts queued while a session is busy go in together.** When the session is next free,
  aidc pastes every waiting prompt as one message, in send order, with `" [next message] "`
  between them (a newline would submit the first one alone), instead of one prompt per turn.
  The person's and the agent's prompts go in the same batch.

### Added
- **`prompt_id` on every `session_send` return**, queued or sent, stable for that prompt and kept
  across an `aidc-mcp` restart.
- **`session_queue_cancel(name, prompt_id)`** takes back that one prompt and answers `outcome`:
  `cancelled`, `already_pasted` (too late, with `pasted_at`) or `unknown`. A prompt is either in
  the pasted batch or cancelled, never both. `position` still works.
- **The reply callback names the prompts it answers**: `prompts` (`prompt_id`, `sent_by`,
  `conversation_id`, in paste order) and `pasted_at`, the time their batch was pasted. A prompt
  joined into a running turn (`deliver: "join"`) is named by the reply that turn ends with. The
  `prompt_dropped` and `prompt_waiting` notices carry `prompts` for their one prompt.
  `session_status`'s `send_queue` lists each waiting prompt's `prompt_id`.

## [1.9.9] - 2026-10-24

### Fixed
- **A session's compose file is no longer kept in `/tmp`.** `aidc create` renders it to
  `~/.local/state/aidc/sessions/<name>.yaml` (mode 0600, in a 0700 directory), where a reboot
  or a disk cleanup cannot take it. `aidc upgrade`, `aidc network` and `aidc kill` read it from
  there for the session's whole life. Before, they read `/tmp/aidc-<name>.yaml`, and once that
  was gone `upgrade` refused and the only way forward was `kill` + `create`.
- A session made by an earlier aidc whose `/tmp` copy still exists has it moved into place the
  first time `upgrade` or `network` reads it. A session whose copy is already gone
  still has to be recreated, and `aidc upgrade` now says so, naming both places it looked.
- A session created through aidc-mcp (`session_create`) wrote the file inside the server
  container's own `/tmp`, so the host never had it and could not upgrade that session at all.
  It now lands in the host path, owned by the operator.
- `aidc kill` on a session whose containers are already gone removes its leftover compose
  file, which carries the session's secrets.
- A session created through aidc-mcp now has its audit files (the config snapshot,
  `meta.json`, the Claude state seed) handed to the operator. They were left owned by root:
  the ownership fix was given the path inside the server container, which it could not map.
- Going back to v1.9.8 or earlier: those versions look only in `/tmp`, so copy each
  `~/.local/state/aidc/sessions/<name>.yaml` to `/tmp/aidc-<name>.yaml` first.

## [1.9.8] - 2026-10-23

### Added
- **`session_status` says what a busy agent is working on, and since when.** While the agent
  is working it now reports `started_by` (`prompt`, `background_task`, `session_message` or
  `system`), `turn_started_at`, and `last_activity` (the agent's newest step, such as
  `{"kind": "tool_use", "name": "Bash", "at": "…"}`, so a long silence shows as one).
  `session_interrupt`'s `was_running` carries the same fields, and so does a `session_send`
  that queues because the agent is busy, so the caller can decide what to do in one call.
- **`session_send` can join the turn in flight: `deliver: "join"`.** The prompt is pasted now
  and the agent takes it in at its next step; the result says `status: "joined_turn"`, and the
  answer comes in that turn's final reply. Use it for a correction, an answer the agent is
  waiting for, or "what are you on?". The default, `deliver: "queue"`, is unchanged. A join never
  jumps a prompt already queued, and holds off, queueing the prompt and naming the reason in
  `join_declined`, whenever a paste would be unsafe: a dialog, unsent text in the input box,
  Claude not running, the agent list selected, an interrupt not yet reported.
- **`session_status` lists the session's headless runs** (`headless_runs`: each
  `session_invoke` / `session_invoke_async` with its `run_id`, `started_at`, `prompt`, `pid`,
  and `orphan` for one no call waits on, such as a run left from before an `aidc-mcp` restart).
- **`session_interrupt` can stop a headless run: `target: "headless"`**, with every process it
  started, leaving the agent alone. The default, `target: "agent"`, is unchanged.

### Changed
- **One headless run at a time per session.** While a `session_invoke` or
  `session_invoke_async` runs (or one is found in the container from before a restart), another
  is refused at once with the new `error_code: "invoke_busy"`, naming the running one.
- **The tool descriptions say plainly which tool to use.** `session_invoke` and
  `session_invoke_async` are for short, single-shot questions; anything long, anything that edits
  files or runs builds or tests, goes to `session_send`. The server's instructions and the README
  say the same. A `session_invoke` result now includes `elapsed_s`, with a `warning` when it ran
  over a minute.

### Fixed
- **`session_invoke` was not fresh.** The dev image's `aidc-claude` wrapper resumed the
  project's conversation for headless runs too, so every invoke loaded the resident agent's
  whole conversation and could act on its work. Headless runs never resume now. The MCP also
  asks for that explicitly, so sessions on an older image are fresh without an upgrade.
- **A `session_invoke` its caller gave up on kept running and editing files.** When the call is
  cancelled, its MCP session closed, or its connection dropped, the run is now stopped inside
  the container with every process it started, not only the host's `docker exec`, and the stop
  is logged. A client that abandons a call without any of those cannot be seen; the one-at-a-time
  rule and `headless_runs` cover that case. `session_invoke` still has no time limit.
  `session_invoke_async` keeps its 30-minute limit, and past it the run is now stopped in the
  container too.
- **A `session_invoke` answer could be delivered as the session's reply.** A headless run
  writes its own transcript into the session's project folder, and the reply watcher could take
  it for the session's newest conversation: the orchestrator then received the invoke's answer
  as if the agent had said it, and could miss the agent's next reply. Headless runs'
  transcripts are now never treated as the session's. Also, an `invoke_busy` refusal names the
  running run's pid, and a call stopped with `session_interrupt` says it was stopped rather than
  "claude failed".
- **`session_status.working_on` named the wrong prompt** during a turn that a background task's
  notification or another session's message started: it showed the person's previous, already
  answered prompt. It now names what opened the turn, saying so when that was not a person.
- **A paste could land in a turn that had just started.** A background task's notification, or
  another session's message, read as "idle" until the agent wrote its first line, so a queued
  prompt pasted in that second went into the new turn instead of waiting for it. Such a turn
  reads as busy from its first line now.
- **A prompt Claude Code held and ran as the next turn** kept its send record for 24 hours,
  where the same words typed by a person would later have been taken for the orchestrator's.

## [1.9.7] - 2026-10-22

### Security
- **The MCP server's image no longer ships a certifi that trusts a compromised CA root.**
  certifi 2026.7.22 still carried `emSign ECC Root CA - G3`, eight of whose intermediate CAs
  have compromised keys (GHSA-6q48-6c7w-9gw2, critical). aidc-mcp now locks certifi 2026.10.19,
  which drops that root and keeps the unaffected emSign roots.
  That release is younger than the 14-day supply-chain cooldown, so it is admitted as a
  single, dated exception in `mcp/pyproject.toml`, with the reason beside it.
- **PyJWT 2.13.0 -> 2.15.1** in the MCP server's lock, clearing the fourteen PyJWT advisories
  open against it (critical, high and medium: HMAC/PEM and JWK key confusion, a BOM bypass,
  ReDoS, RecursionError denial of service, JWKS redirect and fetch amplification). aidc-mcp
  does not use PyJWT itself; it comes in through the MCP SDK.
- A re-lock can no longer quietly bring either package back below these versions: both now
  have a version floor that makes such a lock fail.

### Changed
- **The MCP server runs on MCP SDK 2.3** (from 1.30). Its tools, their schemas, resources,
  bearer-token auth, bind address and port, and webhook delivery are unchanged. A client on
  protocol 2025-11-25 sees the same handshake, tool list and results as before. Three
  things differ at the edges:
  - `serverInfo.version` now reports aidc-mcp's own version instead of the SDK's.
  - A client on the newer 2026-07-28 protocol hears that the open-webhook list changed through
    its `subscriptions/listen` stream.
  - Reading `aidc://sessions/<name>/audit/..` is now refused as an unknown resource instead of
    answering "path traversal denied".
- Every other dependency of the MCP server is upgraded to its newest release outside the
  14-day cooldown. Among them: starlette 1.7.0, uvicorn 0.54.0, sse-starlette 3.5.0,
  cryptography 50.0.2 and websockets 17.2. The SDK now brings in mcp-types, httpx2 and
  opentelemetry-api (tracing is inert unless you configure an OpenTelemetry SDK), and no longer
  needs httpx-sse or pydantic-settings.

## [1.9.6] - 2026-10-22

### Fixed
- **A prompt waited minutes for a session that sat idle at its prompt with a background agent
  running.** When the mouse rested on a row of Claude Code's background-agent list, or the row
  was selected from the keyboard, Claude Code draws the pointer `❯` on it. aidc did not recognize
  that screen and queued the prompt as `screen_unrecognized` until the agent finished (five
  minutes in the case reported). The prompt now goes in while the agent keeps running, and aidc
  presses Enter only after the pasted text shows in the input box. If it shows late, aidc submits
  it on its next check instead of holding it as someone's unsent text. When someone has selected
  a row in that list from the keyboard, where a typed `x` stops an agent, the prompt waits with
  the new reason `agent_list_selected`. A session whose own turn is running still queues.
- **`session_send` took 12-15 seconds to answer.** An orchestrator that re-opens a session's
  webhook before each send made the MCP forget what it knew of the session's earlier transcripts,
  and the new watcher read all of them again on the server's event loop, holding up the send
  (and every other call) for seconds on a long-lived session. That knowledge is kept now, the
  earlier transcripts are read in a worker thread, and slow readings of the session no longer
  stretch the send's 5-second wait for it to be free.
- **The malware blocklist had lost two of its three feeds.** abuse.ch now requires a per-user
  Auth-Key for every export, and its URLhaus and ThreatFox downloads answer 410 Gone, so the
  refresher was building the list from HaGeZi TIF alone. URLhaus data now comes from the
  malware-filter project's keyless mirror of it (gitlab, with its github copy as a fallback).
  ThreatFox has no keyless source and is no longer a feed. HaGeZi TIF, about 40 MB, gets
  300 seconds to download instead of 60, which a loaded machine ran out of part-way through.
  The refresher's summary line drops its `threatfox=` count, and it now logs a `WARN <feed>:`
  line when a feed fails or yields no entries. The URLhaus entries now come from a single
  maintainer's mirror rather than from abuse.ch; `docs/security-model.md` explains what that
  means for tainting. **Existing sessions keep their old refresher**, which now fetches HaGeZi
  only, until they are recreated with `aidc kill <name>` and `aidc create <name>`. `aidc upgrade`
  does not move them: it replaces only the dev container and leaves the proxy stack, the
  refresher included, as it was.

## [1.9.5] - 2026-10-19

### Fixed
- **The MCP could drop a session's reply to you while you worked in it by hand.** Its guard
  against an orchestrator and a session answering each other forever counted every reply, so a
  long stretch of prompts typed at the terminal, with Claude's task notifications between them,
  tripped it and the next reply was dead-lettered instead of delivered. Only replies to the
  orchestrator's own prompts count toward that cap now, and a prompt you type (or one sent for a
  person) ends the run. A much larger backstop still counts every reply: past 100 with no
  15-minute pause, replies are held back whoever prompted them.

## [1.9.4] - 2026-10-19

### Fixed
- **A session could silently stop saving its conversation.** When the shared memory folder
  (`~/.claude/projects/<repo>`) was missing as a container started, Docker recreated it owned by
  root, so Claude could not write its transcript: resume lost everything since, and the MCP never
  saw the session's replies. The container now takes back any such folder from root each time it
  starts, along with a root-owned scratchpad folder under `/tmp/claude-<uid>` (set to 0700), and
  only when your host user is the container's user, so it never takes a folder that is yours.
  `aidc create`, `aidc upgrade` and `aidc restart` warn if it is still not writable.
- **`aidc-claude` could exit with "No conversation found to continue".** It resumed whenever a
  transcript file existed, even one with no messages in it. It now resumes only when there is a
  conversation to resume.
- **A repo whose path held `_`, a space or other punctuation lost its memory and its replies.**
  aidc named the project folder by replacing only `/` and `.`, but Claude Code replaces every
  character that is not a letter or digit, so the memory mount, resume and the MCP's transcript
  mirror all pointed at a folder Claude never wrote. They now use Claude's rule. A session already
  on such a path needs `aidc kill` and `aidc create`.

## [1.9.3] - 2026-10-19

### Fixed
- **`aidc create` run from your home directory failed with "invalid profile '# ~/.profile: …'".**
  yq takes its first argument for a file to read when a file by that name exists in the current
  directory, so reading the `profile` setting from `~` printed `~/.profile` instead. Any setting
  whose name matched a dotfile in the directory you ran aidc from could be misread the same way.
  aidc now tells yq explicitly which argument is the query (`--expression`) wherever the installed
  yq supports it.

## [1.9.2] - 2026-10-15

### Fixed
- **Playwright's Chromium could not launch in a session.** The dev image lacked the system
  libraries and fonts Chromium needs, so `npx playwright install chromium` downloaded the
  browser but launch failed with "Host system is missing dependencies to run browsers", and
  only `sudo npx playwright install-deps chromium` fixed it. The image now carries exactly what
  that command installs on Ubuntu 26.04 (Playwright 1.63's list). The browser itself is still
  a per-project download, so it matches each project's Playwright version.

## [1.9.1] - 2026-10-15

### Fixed
- **Prompts held as `screen_unrecognized` on Claude Code 2.1.300.** While background agents run,
  Claude Code lists them under the status rows (`● main`, `◯ general-purpose …`). The screen
  reader counted those rows as foreign content below the input box, so it reported no box and
  `session_send` queued every prompt with no paste attempted. The agent list is now set aside
  before the rows below the box are counted; a row with an unmeasured glyph still fails closed.

## [1.9.0] - 2026-10-15

### Added
- **What a session is doing, as typed fields.** `session_status` gains `working`, `turn`, `why`,
  `working_on`, `claude_running`, `last_reply_at`, `repo`, `branch`, `head`, `tainted`
  (`{at, trigger, domain}` or null), `audit_dir` and `watched_conversation_id`, beside `raw` and
  `send_queue`. `session_list` gains `sessions`: one record per session (name, status, profile,
  started, tainted, repo, branch, claude_running, working, watched_conversation_id, queue_depth),
  built from docker rather than the CLI's table; `raw` stays. Container health is not activity.
- **`session_transcript(name, last_n, since_uuid)`.** A session's completed turns as prompt and
  reply text: never tool calls, tool results or thinking. Each turn has its uuid and time; the
  prompt is cut at 2,000 characters, the reply at 6,000, the whole result at 30,000; `earlier`,
  `later` and `next_since_uuid` page through. Known secret shapes are redacted.
- **Read-only repository tools.** `repo_status`, `repo_diff`, `repo_log`, `repo_branches`,
  `file_list` and `file_search` run inside the session's dev container as its user, with fixed
  argument lists: `--end-of-options` before every ref, a pattern only as `-e`'s value, every path
  after `--` with `--literal-pathspecs`, `core.fsmonitor=false`, no pager, `--no-ext-diff
  --no-textconv`, a timeout inside the container and a byte cap (a diff at 200,000 bytes; `cut`
  says so).
- **`session_interrupt(name)`** stops the coding agent mid-turn (Esc) and says what it was
  working on and the state of the working tree; with nothing running it does nothing and says so.
- **`session_queue_cancel(name, position)`** takes back sent prompts that were never pasted (one,
  or all), keeps each in the send dead-letter dir, and says what is running.
- **`session_send` returns `reply_goes`**: `here`, `elsewhere` (another conversation holds the
  session's webhook) or `nowhere` (no webhook), the field form of its `delivery` sentence.
- **The tool list is published** as `mcp/published-tools.json` (name, description, input schema),
  generated from the code (`uv run python scripts/publish_tools.py`) and held to it by a test.
- **Error codes `tainted` and `outside_repo`** (design 10, D6).
- **An orchestrator can give a session's Claude an MCP server on its own API.** `session_mcp_set`
  takes a session, a server name, a path and a bearer token, and writes one HTTP MCP server into
  the session's Claude state: the token in a file of its own (mode 0600), a helper that prints it
  as the `Authorization` header, and an entry in `.claude.json` that holds no token. The host is
  `metallm.callback_url`; a caller gives only the path. The entry is written after the first
  start has installed the seed that strips `mcpServers`, and it stays through `aidc restart`,
  `aidc upgrade` and `--continue`. A new token for a server the session already has is read by a
  running Claude with no restart; a server it did not have is there after Claude restarts, and
  the result says which. The token is never in a command line, the audit log or a tool result.
  `session_create` takes the same as `mcp_server`, `mcp_path` and `mcp_bearer`.

### Changed
- **A tainted session takes no more work.** `session_send`, `session_resend`, `session_invoke`,
  `session_invoke_async`, `session_exec` and `file_put` refuse it with `error_code: "tainted"` and
  `data.tainted`, in one place that covers every client. A prompt queued before the taint is held
  with `waiting_reason: session_tainted` and never pasted.
- **`file_get` is confined to the session's repository.** It was `cat` on any path the container
  user could read. The path is now resolved inside the container: a path outside the repository,
  or a symlink in it that points out, is refused with `outside_repo`. It takes `offset` and `limit`
  (100,000 bytes by default, 200,000 at most) and returns `size`, `returned`, `more` and
  `next_offset`; `path` is the resolved path.
- **`audit_get` works.** It looked for an `audit:` line `aidc status` never printed and failed
  every call. It reads the policy sidecar's events directly, returns the typed `audit_dir`,
  `count`, and the newest 500 events with `cut`.

- **The MCP server needs Python 3.14**, the version its image ships; CI tests 3.14 only.

### Removed
- **`taint_mark` is no longer an MCP tool.** Taint is the policy sidecar's finding about where a
  session went; an orchestrator marking it was not a policy signal. The flag is still written by the
  policy sidecar, and by hand if a person wants one.

### Fixed
- **aidc-mcp no longer burns a core while a large session is watched.** The watcher polls every
  two seconds, and on every poll with nothing new it read and parsed the session's whole
  transcript and every earlier transcript beside it, to see whether Claude had moved to a new
  file. With one watch on a session holding 668 MB of transcripts the server ran at about 85%
  of a core, around the clock, and each pass held every tool call for about twelve seconds. A
  transcript is now parsed once: an unchanged file is not opened again, and a file that grew has
  only its new lines parsed, after the part already parsed is checked by its hash. Measured on a
  copy of that session: 82% of a core idle and 20% while the transcript grew, before; 1% and 4%
  after. The first poll after the server starts still reads every file once.
- **A prompt sent after `/clear` is pasted as soon as Claude is free.** aidc read a local slash
  command (`/clear`, `/model`, `/login`) as a prompt that opened a turn, and since Claude never
  replies to one, the turn looked unfinished. Every prompt queued behind a `/clear` then waited
  as `claude_busy` until the transcript had been quiet for 10 minutes, or longer while anything
  else wrote to it. A local command now opens no turn, and its send record is released when it
  arrives.
- **`session_send` says which conversation gets the reply.** A session has one webhook, and its
  replies go to the conversation that opened it. A send from any other conversation was told the
  reply would come back to it, and waited for one that went elsewhere. The return now names the
  conversation the reply goes to (`watched_conversation_id`) and says that `session_unwatch` then
  `session_watch` move the replies.
- **A long prompt sent by the MCP is no longer delivered as if a person typed it.** Claude Code
  (2.1.277 on) can transcribe a paste inside a `<pasted_content>` wrapper, and aidc compared that
  wrapped text with what it had sent. It found no match, so Claude's reply arrived under the note
  "the user typed the following prompt directly into the session's terminal". aidc now ignores
  the wrapper when it encloses the whole prompt.

## [1.8.3] - 2026-09-29

### Fixed
- **Messages an orchestrator sends reach a session whose Claude has a name again.** Claude Code
  2.1.284 draws the session's name into the border of its input box. aidc no longer recognised
  the box, so every `session_send` to that session waited in the queue and never pasted, while
  prompts typed at the terminal went through. The waiting messages paste as soon as aidc-mcp
  runs this version; none are lost.

## [1.8.2] - 2026-09-29

### Fixed
- **A slow tool call no longer freezes the MCP server.** The MCP's simpler tools
  (`session_list`, `session_status`, `session_exec`, `file_get`, `file_put`, `audit_get`,
  `taint_mark`) and its resources ran on the server's single event loop, so while one waited on
  the aidc CLI or a command in the session, nothing else ran: reply callbacks, transcript
  watchers and every other client's calls waited too, up to `session_exec`'s full timeout. They
  now run in worker threads.
- **Docker inside a session recovers cleanly when fuse-overlayfs is slow to start.** The fallback
  to `vfs` started a second daemon before the first had exited, which could fail and leave the
  session without Docker until the watchdog retried.

## [1.8.1] - 2026-09-29

### Fixed
- **`aidc list` and the MCP's `session_list` answer in under a second again.** The listing asked
  Docker for every column, including each container's size on disk, and Docker measured the
  sessions' files to answer. With two large sessions `aidc list` took over two minutes, and
  `session_list` failed with "timeout after 60s". It now asks only for the name and status.

### Changed
- **Docker inside a session uses about a tenth of the disk.** The session's own Docker stored
  every layer of every image and container as a full copy (the `vfs` driver), so a session
  running a compose stack grew to 70-85 GB. New sessions use `fuse-overlayfs`, which stores only
  what each layer changes, and fall back to `vfs` only where fuse does not work. An existing
  session switches when its dev container is recreated (`aidc upgrade`, or `aidc kill` +
  `aidc create`); either way its inner Docker starts with empty storage and re-pulls images.

## [1.8.0] - 2026-09-22

### Added
- **A proxied session can reach a TCP service the host can reach, and nothing else.** Name it —
  `egress_tcp:` in `~/.config/aidc/config.yaml`, `aidc create --egress-tcp host:port`, or
  `aidc egress <session> add host:port` on a running session — and a small relay answers to that
  name on the session network and forwards to that one address and port. The session connects
  exactly as it would outside (`psql "…@db.internal.example:5432/…?sslmode=require"`), TLS stays
  end to end, and every connection is logged to a file named after the host and port (e.g. `egress-db-internal-example-5432.log`) in the audit dir. The
  name is resolved on the host, so ZeroTier, VPN and split-horizon names work. Enforcement stays
  on: this is the narrow alternative to `--egress direct` or attaching a network. Relays survive
  `aidc restart` and `aidc upgrade`; `aidc status` and `aidc egress <s> ls` list them.

- **Your Claude Code status line shows inside sessions.** `settings.json` was bridged, so the
  session ran its `statusLine` command, but a script the command names under `~/.claude` existed
  only on the host and the line stayed empty. `aidc create` now bridges that script read-only at
  the same path.

### Security
- **A session can no longer plant a hook that runs on your machine.** `~/.claude/settings.json`
  was bind-mounted read-write into every session, and that file carries `hooks` your host Claude
  Code runs, so an agent could have added one. The file is now copied into the session when it is
  created (preferences you change inside stay inside; host changes reach sessions created after).
  The status-line script `~/.claude/statusline-command.sh` is bridged read-only, and only that
  file. A session created before this release keeps its live mount through `aidc upgrade`;
  `aidc kill` + `aidc create` closes it.
- **A repo's own `.aidc/config.yaml` can no longer widen the sandbox.** That file (and a
  workspace's) is writable from inside the session it configures, and aidc applied everything in
  it: `egress: direct`, `networks`, `ports`, `dns_servers`, `audit_dir` (which the policy
  container mounts read-write, so a repo could point it anywhere on the host), `notify_webhook`,
  the `share_*` host mounts, and a softer `taint_response`. From those files aidc now applies only
  settings that cannot widen the sandbox, plus anything that only tightens it; the rest is listed
  by `aidc create` (and `aidc config`) and ignored. Move those settings to your own config, or
  pass `aidc create --trust-repo-config` if you wrote the file and want it applied as written.

- **The MCP server's Python dependencies are upgraded past ten published security advisories**
  (anyio, cryptography, mcp, pydantic-settings, starlette, among them a critical TLS host-name
  spoofing issue in anyio). Rebuild the image to pick them up: `aidc rebuild`, then restart
  `aidc mcp`.
- **New package versions wait 14 days, in aidc and inside sessions.** Most malicious releases (a
  hijacked maintainer account, a typosquat) are found and pulled within days. The MCP server's
  dependency lock never takes anything published in the last two weeks, and the dev image sets the
  same rule as a system default for uv, pip and npm, so it also covers what the agent installs
  inside a session. A project's own config still governs that project, and one command can
  override it (`uv --exclude-newer false`, `pip --uploaded-prior-to <now>`,
  `npm --min-release-age=0`). Claude Code is exempt and stays current; so are the Go, Rust and
  Python toolchains and system packages. poetry and pipenv are now installed as uv tools. The
  rule binds pip 25.3+; Ubuntu's own pip (25.1, which ignores it silently) is upgraded and the
  build checks every interpreter. Needs `aidc rebuild` and `aidc upgrade <session>`.

- **Subdomains of known-malware domains are blocked too.** Squid matched the list's domains
  exactly, so `www.<listed-domain>` and every other subdomain went through, and the taint
  detection, which only sees requests squid blocked, never saw them. A listed domain now blocks
  its subdomains, as the feeds intend.

### Fixed
- **The proxy no longer drops every connection for ~20 seconds when the malware list refreshes**
  ([#34](https://github.com/pacepace/aidc/issues/34)). Squid loaded the 2.7M-domain list itself,
  so each new list (at session start and every 6 hours) needed a squid reload, and a reload is a
  restart: any request in that window failed, Claude's own API calls included, and a malware
  request in it could not taint the session. Squid now asks a small lookup helper that reads the
  list on disk and picks up a new one the moment it lands, so squid never reloads for it. The
  helper uses about 4 MB. Needs `aidc rebuild` and new sessions (`aidc kill` + `aidc create`),
  since `aidc upgrade` keeps a session's proxy.
- **`aidc create --port` works on a machine that has never run `aidc proxy`.** Declared port
  forwards use the `aidc/forwarder` image, which only `aidc proxy` built; compose then tried to
  pull it from a registry where it does not exist. `aidc create` now builds it when it is needed.
- The safety-model doc gave `notify` as the default taint response; it is `freeze`.
- **A `false` setting in config.yaml is no longer ignored on machines with `yq` installed.** The
  yq-based reader used `.key // ""`, and yq treats `false` like a missing key, so `tld_taints:
  false`, `claude_resume: false` and `share_*: false` silently kept their defaults wherever `yq`
  was on PATH (the awk fallback read them correctly). The config unit tests now run under both
  parsers.

## [1.7.0] - 2026-09-17

### Security
- **A dev container can no longer reach the MCP control plane.** Each session's Squid allowed
  every destination for local sources, and `aidc mcp` listens on a host interface, so a sandboxed
  agent could reach the server that drives every session through its own proxy; only the bearer
  token stood in the way. `aidc create` now passes `mcp.bind_address` / `mcp.port` to the
  session's Squid, which denies that address and port ahead of its allow rule (and refuses to
  start if the rule does not land). Sessions created earlier get it on `aidc kill` + `aidc create`.

### Fixed
- **A Stop hook that pushes back no longer makes the watcher report a reply as finished
  early.** When a Stop hook blocked Claude's stop (prawduct's gates do this routinely),
  Claude Code wrote the block into the transcript and Claude kept working, but the watcher
  read the block's feedback line as a new prompt and delivered the text before it as the
  finished reply. The rest arrived later as an unprompted second message. The pushback now
  reopens the turn, and a reply is held while its Stop hooks are still running (up to two
  minutes), so the orchestrator gets one reply when Claude really stops. A hook that crashes
  without blocking no longer counts as a pushback.
- **A reply to a background task's notification is no longer labelled as answering a prompt
  that was interrupted before Claude wrote anything.**
- **Replies are no longer lost when `aidc-mcp` restarts.** Webhooks lived only in memory, so a
  restart silently stopped every one: a prompt resumed from the send queue was answered and the
  answer never came back. Webhooks are now saved and reopened at startup, and a reply written
  while the MCP was down is delivered once.
- **The first reply after Claude restarts inside a session is no longer lost.** Claude starts a
  new transcript file when it restarts, and the watcher moved onto it anchored at its end, so a
  prompt Claude answered before the watcher caught up never came back. The watcher now picks up
  from when it last saw activity.
- **A reply is no longer lost when Claude's transcript is damaged.** If the file the watcher is
  reading loses the line it resumes from (a torn write when a session is killed mid-write, or a
  compaction), it now delivers the replies left in that file before following Claude onto a new
  one. `session_resend` also looks in a session's earlier transcripts, so a reply from before a
  restart can still be fetched.
- **A prompt pasted while Claude was busy gives its send record back.** Claude Code answers such a
  prompt inside the running turn without recording it as a prompt, so its record used to sit for
  24 hours, where the same words typed by a person could match it and be delivered as the
  orchestrator's own.
- **`session_create` refuses a path outside the directory you exposed.** `repo` and `workspace`
  become host bind mounts in the new session, but the server checked them against its own
  filesystem: a caller naming a path that exists in both (`/mnt`, which on WSL2 is every Windows
  drive, `/srv`, `/tmp`) would have had the host's directory mounted read-write into the session
  it just created. They must now be inside the home you exposed, and `aidc create` says "not
  reachable from here" instead of claiming a real host path does not exist.
- **`aidc mcp status` says whether this server offers `session_create`**, read from the running
  container rather than the config, since the two differ until a restart.
- **`session_create` is offered only when you turn it on.** `mcp.session_create: true` mounts your
  home into the `aidc-mcp` container, which is what lets it read a repo and write Claude's
  per-project memory for a session it creates. Off (the default) the tool is not registered at all,
  so an orchestrator plans without it rather than calling something that cannot work.
- **`session_create` through the MCP works at all.** The `aidc-mcp` image was missing
  `envsubst` and the docker compose plugin, which `aidc create` needs, so the tool
  failed at the door in every released image. A test keeps the image's packages in step
  with what the CLI requires.
- **Sessions created through the MCP use your host paths, not the MCP container's.**
  `aidc mcp` runs the CLI inside its own container, where `HOME` is `/root`, so a
  session it created pointed its audit dir and its transcript mirror at `/root/...` on
  the host — and its replies, written where nothing was reading, never reached the
  orchestrator. `aidc mcp start` now passes the host's home and state dir, and every
  host path is derived from those, and directories it creates through those mounts are
  given the owner of the tree they were made in — created as root, the session's own
  mirror (which runs as the container user) could not write into them. Verified end to
  end: a session created the way `session_create` does it now has a mirror it can write.
  Restart `aidc mcp` to pick this up. Per-project Claude memory is not shared for such a
  session (the MCP container cannot reach the host's home) and says so.
- **`aidc create` says which config files it read**, and the profile, taint response
  and audit dir they produced, so a session created on the defaults is not silent.
- **`aidc kill` says when it detaches another session's container** from a network it
  is removing.
- **Sessions created through the MCP read your global aidc config.** They used to fall back to the
  defaults, ignoring the profile, taint response and audit dir the host is configured with.
- **`aidc kill` no longer leaves a session's networks behind.** With an `aidc proxy` port
  forward active (or another session attached with `aidc network`), `docker compose down` left
  the network in place and still exited successfully. Kill now removes forwarders first, makes
  sure both session networks are gone, and fails loudly if one cannot be removed. `aidc create`
  clears a network an older kill left behind.
- **A re-created session is no longer handed the old session's waiting prompts.** Each queued
  prompt records which session instance (the session's network) it was accepted for, so a
  session killed and created again under the same name does not get them, while `aidc upgrade`
  keeps them.

### Changed
- **Whether a session is busy now comes from Claude's transcript, not from watching the
  screen.** The MCP used to wait for the tmux pane to stop changing for 1.5 s, which depends on
  Claude Code animating something while it works. The transcript now decides. The screen is read
  only for what the transcript cannot show: text a person has typed but not sent (a prompt now
  waits instead of being pasted on top of it), whether Claude is at its input prompt at all (a
  startup, login or trust screen holds prompts), and, when the transcript shows a turn in progress
  that has gone quiet, whether the status bar still says Claude is working. After a paste, the
  session counts as busy until the transcript shows the prompt arrived. `session_run` reads its
  replies from the transcript too, and the pane-scraping code is gone.

- **A prompt sent to a session is never dropped.** The send queue used to give up on a prompt
  after about four hours of waiting, the moment Claude was not running, or after three failed
  pastes, and lost everything it held when `aidc-mcp` restarted. Now a queued prompt waits as
  long as its session exists, is held while Claude restarts, retries failed pastes without a
  limit, and is saved to disk and resumed when the MCP starts. It leaves the queue only by being
  pasted, or when its session is killed (then it goes to the dead-letter dir). `session_send`
  queues instead of refusing when Claude is not running or a paste fails, and refuses only a
  session that does not exist.
- **A prompt that can never be pasted is reported back.** When a session is removed while
  prompts wait for it, each prompt's conversation gets a callback with `ok: false`,
  `error_code: "prompt_dropped"` and the prompt's text, instead of silence.
- **You can see why a prompt is waiting.** `session_send` returns a `waiting_reason` when it
  queues, and `session_status` lists every waiting prompt with its reason and paste attempts.
  While a prompt waits because someone has unsent text in Claude's input box, the session's tmux
  status line says so, in place of the window title and clock (sessions created on the new
  image).

### Added
- **The orchestrator hears when a queued prompt is stuck.** A prompt that has waited in a
  session's queue for 10 minutes gets one callback to its conversation saying it is still
  waiting, why, and that the agent has not seen it (`error_code: "prompt_waiting"`). It still goes
  in when the session is free.
- **`speaker` on session replies, behind `metallm.send_speaker`.** `"human"` when every prompt a
  reply answers was typed at the session's terminal, `"agent"` otherwise. Off by default: turn it
  on only once the orchestrator records human turns instead of dropping them.
- **Tool failures say what kind of failure they are.** Every `{"ok": false, "error": ...}`
  envelope now carries an `error_code` (e.g. `no_such_session`, `queue_full`, `out_of_scope`,
  `cli_failed`), so an orchestrator can tell "tell the person" from "retry once" without matching
  the sentence. The codes are listed in design 10 D6.
- **A session-scoped MCP mode.** `AIDC_MCP_ALLOWED_SESSIONS=a,b` limits an `aidc-mcp` server to
  those sessions: every tool and resource refuses any other, session creation is refused, and
  listings show only the allowed ones. It is for testing an orchestrator that runs inside a dev
  container, whose MCP token must not reach the rest of the host.
- **Interrupts reach the orchestrator.** When someone presses Esc after Claude has started
  on a task, the watcher delivers what Claude had written so far, opened by a note that the
  person at the terminal stopped it, and the callback carries `interrupted: true`. It used to
  be dropped without a word. `ok` stays true: an interrupt is not a failure. An Esc pressed
  before Claude writes anything, which leaves no trace in the transcript, is recognized from
  the prompt Claude Code puts back in the input box (or else from the status bar) and reported
  within seconds with "Claude had not written anything yet".
- **Replies arrive a few seconds sooner.** When Claude Code writes its end-of-turn record,
  the watcher delivers at once instead of waiting out `metallm.turn_settle_seconds`. Without
  the record the wait applies as before.

## [1.6.0] - 2026-09-12

### Added
- **A session's scratchpad follows it across the container boundary.** Claude Code keeps
  per-session working files at `/tmp/claude-<uid>/<encoded-repo>/<session-id>/` —
  `scratchpad/` and `tasks/` — and inside a session those lived on the container's
  writable layer, where `aidc upgrade` and `aidc kill` destroyed them. A session moved
  between host and container therefore kept its conversation (which `share_memory` has
  always bridged) and lost the files that went with it. `aidc create` now bind-mounts the
  host's scratchpad dir for the repo at the identical path inside, keyed on the same
  encoded repo path as the memory bridge, so resuming a session on either side finds its
  own files. Toggle with `share_scratchpad: false`.

  Only this repo's subdirectory is bridged — never the whole `/tmp/claude-<uid>` root,
  which holds every other project's scratchpad. The bridge is skipped, with a message,
  when the host uid is not the container's `vscode` (1000): those directories are mode
  0700, so the mount would land unwritable and Claude could not write a scratchpad at
  all. Being bound to `/tmp` on both sides, a bridged scratchpad is exactly as durable as
  a host session's and is cleared by a host reboot.

  Existing sessions do not gain the mount — `aidc upgrade` reuses the compose file
  rendered at create time. Use `aidc kill` + `aidc create` to pick it up.

  The bridged directories live on your host and are not reaped by `aidc kill`. Claiming
  them can never fail a session: both levels sit under world-writable sticky `/tmp`, so a
  path already held by someone else — or by a planted symlink — is refused rather than
  followed, and the session is created without the bridge. On macOS the uid check is more
  conservative than it needs to be, since Docker Desktop remaps bind-mount ownership;
  the bridge is currently skipped there.

## [1.5.1] - 2026-09-11

### Changed
- **The docs and the MCP tool text describe "the orchestrator", not a specific product.**
  The README sections on callback delivery now document the contract itself (endpoint,
  bearer, both payload shapes) for any MCP-capable orchestrator, the examples use neutral
  names, and the tool descriptions and error messages an orchestrating model reads say
  "the orchestrator". The `metallm.callback_url` config key is unchanged and documented
  as keeping its historical name, so no configuration breaks.

## [1.5.0] - 2026-09-11

### Changed
- **The dev container owns its Claude login.** Each session keeps Claude's config
  directory on its own volume (`CLAUDE_CONFIG_DIR=/home/vscode/.claude`, the layout
  Anthropic's reference devcontainer uses) and you `/login` inside it once. The login
  refreshes itself, survives `restart` and `upgrade`, supports Remote Control, and can
  be a different account from the host's — `/login` again inside to switch. The host's
  `.credentials.json` and `~/.claude.json` are no longer bind-mounted: Claude Code
  replaces both files by rename, so a single-file bind mount went stale on the host's
  first refresh (anthropics/claude-code#18443) and could not be written from inside.
  That is why in-container logins expired after a few hours and why `/login` with
  another account never took. Onboarding state (theme, output style, this project's
  trust) is seeded once from the host's `~/.claude.json` without the account, so the
  first launch goes straight to the login prompt; API keys, MCP server definitions
  and prompt history are never copied. Memory, settings and plugins are bridged
  exactly as before. The long-lived token path (`aidc claude-token`) is unchanged
  and still skips the login, at the cost of Remote Control. A session created
  before this version can be upgraded: `aidc upgrade` removes its old host login
  mounts and says so, and its first launch afterwards runs Claude's onboarding and
  then asks for `/login`; `aidc kill` + `aidc create` gives it the seeded start.

### Fixed
- **`aidc upgrade` now actually moves a session onto the new version's image.** It
  recreated the dev container from the compose file rendered at create time, which
  pins the dev image at the tag current back then, so across a version bump the
  container came back on the old image while the command reported the new one. The
  dev image line is now pointed at the current tag before the recreate, and the
  command verifies the recreated container's image id before reporting success.

### Removed
- `aidc auth-bridge` (the macOS Keychain sync daemon), `aidc reauth`, the per-session
  Keychain extraction, and the `share_auth` config key. With nothing bridged there is
  nothing to keep fresh; a session that says "Please run /login" just needs a `/login`.
  A watcher left running by an earlier aidc on macOS is stopped, and its pid, log
  and sentinel files removed, by the next `aidc create` or `aidc kill`.

## [1.4.1] - 2026-09-11

### Fixed
- **A prompt typed straight into a watched session no longer reaches the orchestrator as
  an unexplained reply.** A person attached to the session's tmux window can talk to the
  same Claude the orchestrator drives over `session_send`; the reply came back over the
  webhook with no trace of the prompt, so the orchestrator read it as an answer to whatever
  it had last sent and could not tell where the new instructions came from. In the JSONL
  transcript a pasted prompt and a typed one are identical, so the MCP now keeps a durable,
  bounded record of every prompt it injects itself (`<session>.sent-prompts.json` beside
  the watermarks) and, at delivery, prepends any prompt on the turn that is *not* in that
  record — under a note saying the user typed it at the terminal — so the reply reads in
  context. Slash commands are rendered as `/name args`; hook feedback, task notifications,
  auto-continues, interrupt markers, and any wrapped line (local-command output, `!`
  bash-mode input and output) are never attributed to the person. The callback
  payload gains `prompt_origin` (`terminal` / `orchestrator` / `""`); the exactly-once
  ledger still keys on the bare reply, so replay protection is unchanged.

## [1.4.0] - 2026-09-10

### Added
- **The Homebrew tap updates itself on every release, with no token to rotate.**
  The release workflow pushed rendered formulae with a fine-grained PAT stored under
  a date-stamped secret name that had to be re-issued every few weeks. When the secret
  lapsed, the v1.3.1 release silently skipped the tap and left `install.sh` (which
  verifies downloads against the tap) unable to install it. It now pushes over SSH with
  a write deploy key on the tap repo: never expires, reaches nothing else, revocable
  from that repo's settings. `release/tap-deploy-key.sh` creates or rotates the key
  end to end and prints only the fingerprint; `--status` shows what is installed.
- **`aidc update`** updates the CLI itself, the way `brew upgrade` or `apt upgrade`
  would. It detects how this copy was installed — the release installer under
  `~/.local/share/aidc/`, a Homebrew keg, or a git checkout — and runs the matching
  step: re-fetches the latest release's `install.sh`, runs `brew upgrade` on the
  installed formula (`aidc` or `aidc@X.Y`), or fast-forwards the checkout. `--check` reports the installed and latest versions
  without changing anything; `--version vX.Y.Z` pins a release (installer copies
  only). An already-current copy is left alone; an unrecognised layout refuses
  rather than guessing. The CLI and the images are separate, so the command ends
  by pointing at `aidc rebuild` and `aidc upgrade <session>`.

  This exists because the failure mode is quiet: a stale installed copy rebuilds
  images from its own old tree, and nothing tells you the checkout you just pulled
  is not the `aidc` on your PATH.

## [1.3.1] - 2026-09-10

### Fixed
- **`aidc rebuild` now actually refreshes Claude Code.** The dev-base image bakes
  Claude Code with Anthropic's native installer, but that step was an ordinary cached
  Docker layer with nothing above it changing between releases — so every rebuild
  silently reused the version fetched the first time the layer was built (an image
  rebuilt today still carried the release from a month ago). The install step now
  takes a `CLAUDE_CODE_REFRESH` build arg used purely to invalidate that one layer,
  and `aidc rebuild` passes a fresh value each run. Everything above the step stays
  cached; only the installer re-runs.

  Note that a session's home directory is a named volume seeded from the image only
  on first create, so `aidc upgrade` keeps the session's existing copy of Claude Code.
  Existing sessions pick up new releases through Claude Code's in-session auto-update;
  a fresh `aidc create` starts from the newly baked version.

## [1.3.0] - 2026-09-05

### Fixed
- **Egress is now actually enforced, not merely configured.** The proxy was advisory:
  `HTTP_PROXY` pointed at squid, but the session bridge was an ordinary NATed Docker
  network, so `env -u HTTP_PROXY curl https://example.com` returned **200** and produced
  **no entry in `access.log`** — meaning the blocklist did not apply and the policy
  sidecar could not taint on it. NET-10 claimed processes inside the dev container
  "cannot reconfigure or bypass" the proxy. They could, with four `env -u` flags.

  The session bridge is now a Docker **`internal`** network: Docker installs no
  masquerade rule, so there is no route off it at all. Squid is dual-homed onto a
  separate `egress` network and is the only way out. The fix is topological on purpose —
  the dev container is `--privileged` for DinD, so any rule inside it can be flushed by
  whatever is running there. Verified against a privileged process that stripped the
  proxy vars, added an explicit default route via squid, enabled `ip_forward`, and
  installed its own `MASQUERADE`: every attempt returns `Network is unreachable`, while
  proxied traffic still returns 200 and a blocklisted domain still returns 403.

  Only `squid`, `refresher` (threat feeds) and `policy` (taint webhook) join the egress
  network. `dev` and `audit` never do.

- **`make smoke` no longer passes a sandbox that isn't sandboxing.** Step 7 tested only
  the *proxied* path (`curl -x http://aidc-proxy:3128`), which succeeds just as happily
  when nothing is enforced. It now also asserts that stripping the proxy variables fails,
  that raw TCP to a public IP fails, and that squid is still reachable — so the suite
  cannot go green on the bug it missed for three releases. (NET-10a)

### Added
- **`aidc status` reports the session's egress posture**, and `aidc upgrade` warns when
  it is about to preserve an unenforced one. This matters more than it sounds: `upgrade`
  reuses the compose file rendered at *create* time, so upgrading a session created
  before v1.3.0 does **not** switch it to enforced — it stays bypassable while looking
  upgraded. Both commands now say so and point at `aidc kill` + `aidc create`.
- **`--egress proxied|direct` and an `egress:` config key.** `direct` restores the
  pre-v1.3.0 NATed bridge for sessions needing reachability an attached network cannot
  provide (ZeroTier/Tailscale, direct DNS). `aidc create` states plainly that enforcement
  is off for that session. Default is `proxied`. (NET-14)

### Changed
- **Declared `--port` forwards and `aidc proxy` are now dual-homed forwarder sidecars.**
  An internal network cannot publish ports, so `ports:` on the dev service would have
  silently done nothing. Each declared port becomes an `aidc/forwarder` service
  (`aidc-<session>-dfwd-<port>`) that publishes on the egress network and reaches dev
  across the internal one; `aidc proxy` starts its adhoc sidecar the same way. Behaviour
  from the user's side is unchanged.
- **`aidc network` is unaffected** — attaching a network still grants full access to that
  network's services, which is the point of it. Because most compose bridges are NATed and
  an internal bridge has no default route of its own, an attachment does restore general
  internet egress as a side effect; aidc cannot prevent that, since it does not own that
  network. Detaching closes it again, and the smoke suite now asserts exactly that scoping.

## [1.2.0] - 2026-09-05

### Added
- **Sessions can reach another stack's services.** A session's dev container can now attach
  to named Docker bridge networks, so it resolves another compose project's containers by
  name and can talk to that project's database, queue, or cache directly — the case that
  motivated this was troubleshooting a metallm session against metallm's own postgres.

  Two forms, differing only in how long they last:

  - `aidc create <name> --network <net>` (repeatable) and a `networks:` list in
    `.aidc/config.yaml` — **declared**; survives restart, upgrade, and recreate. CLI and
    config *merge* here, unlike `--dns` which overrides. Networks are validated before any
    image build, so a typo costs a message rather than a `dev-base` rebuild.
  - `aidc network <session> add|rm|ls` — **adhoc**; attaches a session that is already
    running, no recreate needed. Survives `aidc restart` (a network endpoint is dev-container
    state, so there is nothing to sweep) but not `aidc upgrade` or `aidc kill`. `ls` marks
    each attachment declared or adhoc so that difference is visible.

  `aidc status <name>` gained an **attached networks** section, listed even when empty.

  Only the `dev` service is ever attached — squid, refresher, policy, and audit stay isolated
  on the session's own network. `host`, `none`, and Docker's default `bridge` are refused.

  **Every attachment pins `gw_priority` so `aidc-<session>-net` keeps the default route.**
  This is not a detail: measured on Docker 29.1.3, a plain `docker network connect` moves the
  default gateway onto the network being attached, and Compose's `priority` key — which only
  orders the connect sequence — does not prevent it. Without the pin, attaching a network
  silently reroutes *all* of the session's egress, squid-proxied traffic included, out through
  someone else's bridge, with nothing in the audit trail to show for it.

  Because `gw_priority` needs Compose 2.34+, `aidc create` probes for it and fails with that
  reason rather than rendering a file whose gateway pin would be dropped. Sessions with no
  attachment render a byte-identical compose file to before and are unaffected.

  This is a deliberate, documented widening of the sandbox: traffic to an attached network
  does not pass through squid, so the blocklist does not apply and taint detection cannot see
  it, and the attachment is bidirectional. `docs/security-model.md` now sizes
  that honestly, and both the CLI and the config template say so at the point of use.
  (NET-13, CLI-24, CLI-25)

## [1.1.1] - 2026-08-22

### Fixed
- **`session_resend` no longer puts a duplicate reply into the conversation.** It
  warned about a duplicate but still delivered one: the warning went to the
  caller's tool result while the callback injected a verbatim second copy of an
  already-answered reply into the conversation (prod conv 01a01cf6: a 4851-char
  duplicate of the previous answer). A reply whose fingerprint is in the delivery
  ledger — meaning metallm acked it — is now **not re-posted at all**; its text
  comes back in the tool result instead, so the caller can read it without a
  second copy landing anywhere. `status` reports `already_delivered` vs `resent`.
  Pass `force` for the one case the ledger cannot see: metallm acked the callback
  but lost the message downstream.

  The gate is the ledger, not the watermark, on purpose — the watermark advances
  past a turn even when delivery was abandoned to the dead-letter dir, so a
  genuinely lost reply stays absent from the ledger and remains resendable. That
  is the case this tool exists for.

- **`session_resend`'s description now steers away from the misuse that caused
  the incident.** It was reached for whenever a reply seemed slow; the reply that
  looked missing had usually never been requested. It now says plainly that a
  session mid-turn has not answered yet, and points at an un-run `session_send`
  as the likeliest cause of a genuinely absent reply.

## [1.1.0] - 2026-08-22

### Added
- **`install.sh` — one-command install.** `curl -fsSL
  https://github.com/pacepace/aidc/releases/latest/download/install.sh | bash`
  resolves the latest release (or `--version vX.Y.Z`), verifies the tarball's
  sha256 against the checksum published in the Homebrew tap, installs to
  `~/.local/share/aidc/aidc-<version>/`, and symlinks `~/.local/bin/aidc`.
  Previous versions stay on disk for rollback; `--prune` clears them. The
  release workflow now requires the Release to carry `install.sh` as an asset
  byte-identical to the tagged tree's copy.

### Changed
- Releases now ship on **Release publish from `main`**, not on a tag push. A bare
  tag triggers nothing; publishing the GitHub Release fires the workflow, which
  validates the tag rather than creating it (so the job is read-only on contents)
  and refuses any tag whose commit is not on `main`.

### Fixed
- **`session_send` no longer discards a prompt sent to a busy session.** A
  dev-agent turn routinely outlives any inline wait — one ran 22 minutes after an
  auto-compaction — and the old path waited 30s for an idle pane and then returned
  an error, dropping the prompt with nothing retrying it. Prompts are now queued
  per session and injected the moment the turn ends, in order; the tool returns
  `status: "queued"` (still `ok`), so an orchestrator that tracks busy sessions on
  a successful send keeps tracking this one. A queue that can never drain (Claude
  gone, or a pane that never goes idle) is dead-lettered under `watcher-state/`
  rather than lost.
- **Every `session_send` refusal is now audited.** The "Claude not running",
  paste-failed, and queue-full paths returned silently, so the only trace of a
  dropped prompt was the *absence* of a `session_send_sent` line. They now log
  `session_send_failed` with the reason that closed the gate.
- **`session_resend` says when its reply is stale.** With no `turn_uuid` it
  re-delivers the newest *completed* turn, which — while the agent is mid-turn —
  answers an earlier prompt, not the one the caller is waiting for. The result now
  carries `session_busy` / `already_delivered` and a plain-language note, instead
  of passing an old answer off as the pending one.

## [1.0.0] - 2026-08-11

First public release, under the MIT license.

### Added
- `aidc help` now prints the version in its header line (also what `brew test`
  asserts).
- `docs/release-process.md` — the operator checklist for cutting a release,
  referenced by the release workflow and formula docs.

### Changed
- Homebrew caveats now state the `docker compose` v2 plugin requirement explicitly.
- `CODEOWNERS` reviews route to `@pacepace` directly (personal account, no org team).
- `.claude/settings.json` is no longer tracked — editor/agent plugin choices are
  local opt-in (`.claude/` settings are gitignored), so cloning the repo does not
  auto-install any third-party plugin.
- Docs refreshed to match the 0.6.x reality: CI gates vs. the local `make smoke`
  pre-tag gate (CONTRIBUTING, release workflow comments), Ubuntu 26.04 base
  (requirements CTR-01), and the completed task shards moved into `docs/done/`.

### Fixed
- The release workflow now hashes the same tag-archive byte stream the formula
  downloads (`archive/refs/tags/…` via codeload), instead of the GitHub API
  tarball whose sha256 never matches — `brew install` from the tap would have
  failed checksum verification for every user.
- The versioned-formula template now renders class names Homebrew can load
  (`aidc@1.0` → `AidcAT10`, not `AidcAT1_0`).

## [0.6.1] - 2026-08-04

Follow-up to 0.6.0. The dev image bakes one fewer Python, and the smoke gate
moves off GitHub Actions.

### Changed
- **The dev image bakes 2 Python minors instead of 3** (currently 3.13 + 3.14).
  Each one is a full CPython source build and this is the single biggest cost in
  a >5GB image. The third bought very little: `/usr/local/pyenv/versions/` is a
  shared named volume, so "instant start" only ever applied to the *first*
  session on a machine — a project asking for an unbaked version via
  `.python-version` compiles it once and then keeps it across every later
  `aidc kill` / `aidc create`. Measured on 24 cores: the pyenv build step drops
  180s → 120s and the image drops 5.48GB → 4.97GB. Tune with
  `--build-arg PYTHON_BAKE_COUNT=N`; `3` restores the previous behavior.

- **Smoke no longer runs in GitHub Actions.** Its real work is building
  `dev-base`, and a 2-core hosted runner is the wrong place to do it. Measured on
  the 0.6.0 candidate: 15m26s building the image to execute **53 seconds** of
  assertions — for an image every user builds locally anyway (REL-08). It failed
  twice consecutively on runner disk exhaustion rather than on any real defect,
  which is a gate costing more than it catches. `.github/workflows/smoke.yml` is
  retained for `workflow_call` only, so a self-hosted runner can drive it later.
  **`make smoke` is now the pre-tag gate** (see CONTRIBUTING.md). CI keeps the
  checks it was always good at: shellcheck, formula-template lint, shell unit
  tests, and the MCP suite on Python 3.12 and 3.14.

### Fixed
- **The smoke harness could not talk to the Squid 7.x sidecar, and four of its
  ten steps silently never ran.** Step 6 injects a domain into the blocklist and
  reloads Squid via `docker exec … bash -c "… && squid -k reconfigure"`. Every
  part of that broke when the sidecar moved to the chiselled Rock in 0.6.0: it
  ships no `bash`, the binary is `squid-gnutls` rather than `squid`, and
  `/etc/squid` is root-owned while Squid runs as UID 584792. `docker exec`
  returned 127 and `set -e` aborted — between step 6's last assertion and step
  7's banner, so the run printed `[cleanup]` and read as a teardown fault rather
  than a regression. Steps 7–10 (taint detection, taint in `aidc status`, kill,
  audit) never executed. The reload now signals PID 1 from the host, exactly as
  the refresher sidecar does in production, so it depends on nothing inside the
  container.

## [0.6.0] - 2026-08-04

Minor rather than patch: every image in the stack rebuilds, and the Squid
sidecar changes its runtime contract (see below). Nothing in the `aidc` CLI
surface changes, but no layer cache survives this.

### Changed
- **The entire toolchain moved to current releases.** The dev image had drifted
  far enough that it was shipping software nobody upstream supports any more:
  Node 20 (whose bundled npm 10.x is below the npm 11.10+ floor tooling now
  expects) and Go 1.22, which is outside upstream's two-major support window and
  therefore receives no security fixes at all. Now:

  | | was | now |
  |---|---|---|
  | dev container base | ubuntu 24.04 | ubuntu 26.04 |
  | Node / npm | 20.x / 10.x | 24 LTS / 12.x |
  | Go | 1.22 (apt `golang-go`) | 1.26.x (go.dev) |
  | proxy sidecars | alpine 3.20 | alpine 3.24 |
  | Squid | 6.6-24.04 | 7.2-26.04 |
  | MCP image | python 3.12-alpine, uv 0.11 | python 3.14-alpine, uv 0.12 |

  Go no longer comes from apt. A distro package is frozen for the life of the
  release, so it drifts back out of support as new majors ship; the toolchain is
  now fetched from go.dev resolving *latest stable at build time*, so a rebuild
  tracks Go forward with no Dockerfile edit — the same self-updating shape the
  pyenv block already used. The image also asserts npm ≥ 11 at build time, so
  this floor can't silently regress again.

- **Squid runs unprivileged.** The 7.x image is a chiselled Rock: it runs as UID
  584792 instead of root and ships no bash, sed, chmod, chown or mkdir. That is
  a real hardening win for the one container that brokers all egress, but it
  meant the sidecar's plumbing had to be rebuilt around it — build-time file
  modes now come from `COPY` flags, and the healthcheck and entrypoint are perl
  (already in the base image, so no new packages on a security-critical
  sidecar). `CMD` no longer carries `-f`; the entrypoint supplies the config
  path, because a DNS-override session must start Squid from a derived config.

- **CI runs the MCP suite on both ends of the supported range** (3.12, the floor
  `requires-python` declares, and 3.14, what the image actually ships).
  Previously it tested only 3.12 — neither the shipped interpreter nor the floor
  claim was verified. All GitHub Actions are updated to current majors and
  re-pinned by commit SHA.

### Fixed
- **`rustc` and `cargo` were missing from every tmux pane.** The image set them
  on `PATH` via `ENV` only, but `entrypoint.sh` drops privileges with
  `exec sudo -E -u vscode`, and sudo replaces `PATH` with its own `secure_path`.
  Only `/etc/profile.d` entries survive that, which pyenv had and Rust never
  did — so Rust worked under `docker exec` (which bypasses the entrypoint) and
  was simply absent in the interactive session where it's actually used.

- **`npm install -g` failed with EACCES for the `vscode` user.** The global
  prefix pointed at root-owned `/usr/lib/node_modules`. It is now a user-owned
  directory, so global installs work without sudo — the same trap that had
  previously broken Claude Code's self-update.

- **`post-create.sh` installed a second, root-owned copy of Claude Code** over
  the native install the image bakes, via `sudo npm install -g
  @anthropic-ai/claude-code`. Its guard was `command -v npm`, which is always
  true now that npm ships in the image, so it fired on every create and
  reintroduced exactly the EACCES self-update failure the native installer was
  adopted to avoid. Removed.

- **A Squid DNS override could fail silently and leave the session resolving
  through the wrong nameservers.** The entrypoint edited `squid.conf` in place,
  which is impossible for the unprivileged 7.x user against a root-owned
  `/etc/squid` — and Squid then started happily from the *unmodified* config and
  reported healthy. The rewrite now targets a writable path and verifies its own
  result, hard-failing the container if the directive is still present, the file
  is empty, or the derive could not be written. `aidc create` already gates on
  Squid becoming healthy, so this now fails the session loudly instead of
  quietly proxying through Quad9.

- **A config value with a trailing comment was read with the comment attached.**
  The shipped config template documents every key inline —
  `callback_url: ""    # base URL of your MetaLLM instance` — so filling it in
  the obvious way (replace the `""`, keep the comment) produced a URL with the
  comment glued on, and every callback POST went to an unresolvable host. The
  MCP config parser now strips inline comments and quotes the way
  `lib/config.sh` always has; the two no longer disagree about the same file.

- **`session_send` gave no reason when it declined to watch a session.** Both
  gates failed silently, and a send with no watcher still injects the prompt and
  reports `ok` — so the reply was produced and dropped with nothing in the audit
  log saying which gate closed. The log now names the specific cause (no
  `conversation_id` supplied, or `metallm.callback_url` unset).

## [0.5.13] - 2026-07-22

### Added
- **The transcript callback now names which session finished the turn.** The body
  carried `content` / `ok` / `source` only, so an orchestrator watching more than
  one session could not tell whose reply had arrived. `_post_turn` now includes
  `session`, passed through by both delivery paths (the watcher drain and the
  out-of-band resend). Purely additive — the existing fields are unchanged, so a
  consumer that ignores it is unaffected.

  This unblocks the orchestrator gating `session_send` on a per-session BUSY
  marker: it arms the marker from its own accepted send and needs this field to
  release the right session when the reply returns. Without it the assistant kept
  re-sending into a session whose turn was still running.

## [0.5.12] - 2026-07-22

### Fixed
- **The same reply could be delivered to the orchestrator more than once,
  poisoning the agent's context** — a recurring meltdown with a different
  upstream cause each time (mtime-flap rotation, torn-read baseline rewind,
  reconnect catch-up, a retry storm). The root problem was structural: the
  delivery path trusted the resume watermark for exactly-once safety, and the
  watermark has many ways to be wrong. Exactly-once is now enforced by a separate
  **durable delivery ledger** — a per-`(session, conversation)` append-only set of
  the content fingerprints already confirmed delivered, consulted right before
  every POST. A turn whose fingerprint is already recorded is never sent again, no
  matter how the watermark misbehaves; a watermark bug degrades from a duplicate
  delivery to a wasted disk read. Fingerprinting on content (not uuid) also
  catches a turn re-emitted under a new uuid after coalescing.
- **A callback that failed with a permanent HTTP status was retried for the full
  30-minute budget.** A `404 conversation-gone` (the orchestrator had discarded
  the conversation) was retried identically ~34 times, hammering a dead endpoint
  with the same payload. HTTP failures are now classified: `5xx`/`408`/`429` retry
  as before; every other `4xx` is permanent and dead-letters immediately.

## [0.5.11] - 2026-07-21

### Changed
- **`session_run` is no longer offered as an MCP tool.** Its synchronous,
  multi-turn round-trip blocks while every turn runs in sequence, and on MetaLLM
  that regularly outlasts the request window and times out the whole session. The
  tool is de-advertised (the `@app.tool()` registration is removed) the same way
  `session_kill` was — the wrapper is retained for easy re-advertisement, but MCP
  clients can no longer discover or call it. Drive a multi-turn sequence as
  repeated `session_send` calls instead.

## [0.5.10] - 2026-07-16

### Fixed
- **A torn read of the mirrored transcript could rewind the reconnect
  re-anchor**, so a watcher reconnecting mid-write could replay already-delivered
  turns. The re-anchor no longer moves backward on a short/torn mirror read.
- **Transcripts were copied forward non-atomically**, leaving a reader able to
  observe a partially written file. The copy-forward now writes to a temp file
  and renames atomically. Covered by a new regression test (with GNU/BSD `stat`
  portability fixed).

## [0.5.9] - 2026-07-11

### Fixed
- **A retried API error was delivered as a completion, and the pre-error reply
  was lost.** An assistant line with `isApiErrorMessage` eagerly flushed and
  emitted in `extract_completed_turns`, so an error that Claude Code auto-retried
  and continued past still surfaced as a premature `ok=False` completion — and
  because the flush dropped the in-flight group's text and advanced the watermark
  past the error, the work produced before the error never reached the watch
  session. The error is now treated as a terminal *candidate*: a later real
  terminal under the same prompt supersedes it (the retry succeeded → deliver the
  successful answer, `ok=true`), and only an error that is the last terminal
  before the next prompt or EOF — the session genuinely waiting for input — is
  delivered as a failure result, carrying the pre-error text plus the error
  message. Verified against the live faidh transcript.

## [0.5.8] - 2026-07-09

### Fixed
- **Fresh-session first reply swallowed ("the reply never comes back").** The
  forward-only baseline anchored a fresh session with an empty `session_id`; the
  first drain mistook the empty→real `session_id` transition for a session
  rotation and baselined *past* the first reply, so it was never delivered. The
  rotation branch is now gated on a non-empty prior pin, and a first pin adopts
  the new session and delivers its turns. Forward-only is preserved (an empty
  `session_id` is only ever the fresh-no-file baseline).
- **`session_send` description** no longer asks the model to supply
  `conversation_id` (metallm injects it), removing the contradictory
  "needs it / it is provided" wording that made the model debate what to pass.

### Added
- **`session_resend`** — re-delivers one completed reply (latest or a specific
  `turn_uuid`) via the same post/retry path without touching the watermark, so a
  resend can never trigger a backlog replay.
- Deterministic (no-AI) round-trip + resend test suite (8 tests).

## [0.5.7] - 2026-07-09

### Fixed
- **Transcript watcher replayed a backlog to "catch up" a reconnecting metallm
  session** (prod 2026-07-09, conv `019f4220` — a runaway that flooded the
  orchestrator with old turns). `_baseline_watermark` only anchored forward on the
  *first-ever* watch; on any reconnect / MCP restart / a mark left stale from a
  prior life it no-op'd and kept the old position, so the next drain delivered
  everything from that stale offset to now. It now **re-anchors forward on every
  watcher (re)start** — `last_delivered_uuid` moves to the current last turn, so a
  (re)connecting session gets only turns that complete *after* the reconnect,
  never a backlog. The response to a `session_send` completes after this anchor so
  it's still delivered; only pre-existing history is skipped. The durable
  loop-guard run (`consecutive_deliveries` / `last_delivery_at`) is preserved
  across the re-anchor so the ongoing-runaway backstop still trips.

## [0.5.6] - 2026-07-09

### Added
- **Share host Claude Code plugins into containers** via a new `share_plugins` config
  (default `true`, mirrors `share_memory`/`share_auth`). `aidc create` bind-mounts the
  host's `~/.claude/plugins` **read-only** so host plugins — prawduct and any others —
  are available inside sessions. This generalizes the v0.5.5 workspace-`settings.json`
  approach, which only worked when the workspace itself was aidc; `share_plugins` covers
  every workspace.
  - **Dual mount:** Claude Code resolves a plugin's cache by convention (a
    `~/.claude/plugins/cache/` scan) but loads its marketplace by the absolute
    `installLocation` in `known_marketplaces.json`, so the dir is bound at both the
    container home path and its own host-absolute path (the latter skipped when they
    coincide). Mirrors the existing workspace path-alignment mount.
  - **Read-only** keeps the host the single writer of the shared plugin registry; a
    container writing back would race/corrupt it and poison it with container paths.
  - **Enablement** is written container-locally by the entrypoint to
    `/etc/claude-code/managed-settings.json` (highest-precedence scope, merges over the
    bridged user settings) so it never leaks onto the host's `settings.json`.

## [0.5.5] - 2026-07-08

### Added
- **Prawduct plugin auto-install for aidc sessions** via a tracked `.claude/settings.json`
  (declares the prawduct GitHub marketplace + enables `prawduct@prawduct`). An aidc session
  bind-mounts the workspace repo, so Claude Code in the container reads this and auto-installs
  the plugin on start — aidc's own sessions are governed without a per-operator manual install.
  Requires github.com egress for the marketplace clone; `.gitignore` still excludes only
  `settings.local.json`.

## [0.5.4] - 2026-07-08

### Fixed
- **Every agent reply delivered to the MCP client TWICE** (`mcp/src/aidc_mcp/tools.py`).
  Delivery is exactly-once via a durable watermark, but advancing it is a read-modify-write
  that straddles the await-heavy callback POST (load the mark → extract undelivered turns →
  POST each → save the advanced mark). Two delivery passes for the same
  `(session, conversation)` could overlap and both load the *same* pre-delivery mark, so both
  POSTed the same turn — every reply surfaced twice. Overlap was reachable two ways in the
  single-process streamable-HTTP server (tool calls run as concurrent asyncio tasks): the
  watcher registration in `_start_watcher` did its check-then-register across an `await`, so
  `session_watch` ("call this first") racing `session_send`'s auto-watch — or two rapid sends —
  could leave **two** watcher tasks polling one watermark; and a `session_watch` replacement
  cancelled the old watcher without awaiting it, so its in-flight drain could still be mid-POST
  when the fresh watcher's first drain began. Fixes: (1) `_start_watcher` now cancels any
  existing watcher and registers the new task synchronously, before any `await`, so exactly one
  watcher polls a session; (2) each delivery pass runs under a per-`(session, conversation)`
  mutex, making the whole load→deliver→advance critical section atomic so a second pass sees the
  advanced mark and dedups. No delivery guarantee changes: no dropped turns, no replay, still
  forward-only. Regression tests pin exactly-once under two overlapping passes and under
  rotation-follow (which must never re-deliver a turn that existed at rotation time).

## [0.5.3] - 2026-07-04

### Fixed
- **Transcript watcher welded to a rotated-away session → no callbacks ever delivered**
  (`mcp/src/aidc_mcp/tools.py`, `transcript.py`). The watcher pins to a session's transcript
  file and keeps selecting it while it EXISTS — but Claude never deletes a rotated-away session
  transcript, so once the user's Claude rotated to a new session (a new `sessionId` file), the
  watcher stayed welded to the old, fully-consumed file and delivered nothing forever (prod
  019f1fde: pinned to `1b968f61` while faidh had moved to a new session; callbacks silent since
  the rotation, even though faidh was replying). Added a third recovery path: when the pinned
  session is fully consumed and a strictly-newer session exists, follow the rotation forward.
  Recency is decided by message **content** timestamps, not mtime — immune to the copy-forward
  mirror's mtime churn the pin was added to survive (a frozen sibling can never out-timestamp
  the session active after it). Gated by a sustained poll count against transient partial reads.

### Security
- **`session_kill` is no longer advertised as an MCP tool** (`mcp/src/aidc_mcp/tools.py`).
  A weak MCP client agent (metallm) discovered and called `session_kill`, tearing down a
  live session (audit 2026-07-04T17:53Z). The kill capability itself is unchanged — the
  `aidc kill` CLI is untouched and the wrapper is retained — but MCP clients can no longer
  discover or invoke it; tearing a session down is an operator action, not a client one.
- **MCP audit log + transcript mirrors are now `0700` and stored under the XDG state dir**,
  not a world-traversable `~/` path. These files contain conversation transcripts and must
  be private to the user.

### Changed
- **MCP state location** moved `~/aidc-mcp-audit` → `${XDG_STATE_HOME:-~/.local/state}/aidc-mcp`
  (`cmd-mcp.sh`, `cmd-create.sh`; the in-container `/var/log/aidc-mcp` mount target is
  unchanged). Applies to newly (re)created MCP + session containers.
- **Release pipeline** (`release.yml`): dropped the full-stack smoke re-run from the
  tag/release path. A `v*` tag always points at a main commit, which `smoke.yml`
  already validated on `push -> main` (the develop->main merge); re-running it on the
  tag rebuilt the whole `dev-base` image and spun the container stack to re-check an
  already-checked commit, adding ~3-20 min to every release. The release keeps its own
  cheap gates (tag<->VERSION<->commit checks + both tarball audits); end-to-end smoke
  still gates every `push -> main`, so no coverage is lost.

## [0.5.2] - 2026-07-03

### Fixed
- **Delivery loop guard timing-independence** (`_drain_transcript_once`): the v0.5.1
  rate-based guard never tripped in prod incident 2026-07-03 (MetaLLM conv 019f1fde).
  It reset its consecutive-run counter on any gap over 45s, but the runaway's turns
  grew slow as context ballooned (observed inter-delivery gaps up to ~250s), so it
  flooded the orchestrator with duplicate `agent_watch` callbacks without ever firing.
  Timing does not distinguish a loop from real work. The guard now counts the run of
  consecutive deliveries and trips past `_LOOP_GUARD_MAX_CONSECUTIVE` (20); only a
  genuinely idle gap (`_LOOP_GUARD_IDLE_RESET_S`, 15 min — far longer than any single
  turn) resets the run, so a slow runaway can't dodge while a truly quiet session is
  not latched. This is the coarse backstop; the orchestrator's own guard (which resets
  on a human turn) is the precise layer, so this cap sits above it. The watermark field
  `fast_consecutive` is renamed `consecutive_deliveries`, reading the old key for
  back-compat so a deploy mid-incident does not reset a latched run.
- **Release tarball audit** (`tarball-audit-extracted.sh`): the extracted-tarball
  release gate false-aborted on the empty `tests/scratch/` directory entry — `tar tzf`
  lists directories with a trailing slash, and the `FORBIDDEN` pattern matched the bare
  dir, which the `.gitkeep` allow-rule didn't exempt. It now drops directory entries
  before the forbidden-file check (a real file *under* a forbidden dir is still caught).
  Surfaced on the first end-to-end run of this gate — v0.5.1's Release was hand-cut.
- **Watcher self-heals from a dead pinned session** (`_drain_transcript_once`): the
  transcript watcher pins to the session it is tracking so mtime flaps don't make it
  replay. But if that session's transcript lingers on disk while its resume anchor is
  gone for good — a torn final line from a session killed mid-write, or a compaction —
  the pin never rotates and `objs_after_uuid` returns `None` every poll, so the watcher
  sat in `torn_read_skip` forever and delivered nothing (prod 2026-07-03: the `faidh`
  watcher was welded to the 34MB runaway transcript for 40+ min while the live session,
  a fresh transcript after the container was rebuilt, went undelivered). A transient
  torn/partial read still recovers within a poll or two (unchanged); only a SUSTAINED
  absence — `_TORN_READ_RECOVER_POLLS` (~30s) consecutive misses — with a strictly-newer
  transcript present is treated as a dead pin, and the watcher rotates onto the newest
  session (forward-baseline), exactly like a genuine rotation.

## [0.5.1] - 2026-07-03

### Fixed
- **Delivery loop guard** (`_drain_transcript_once`): break runaway orchestrator↔session
  loops. An aidc session has no human at the pane, so an orchestrator (MetaLLM) and the
  session answering each other forever had no natural terminator (prod incident 2026-07-03:
  a MetaLLM conversation fired every ~6s for tens of minutes, and restarting the MCP did not
  stop it). The watcher now rate-limits: it drops a delivery once the run of consecutive
  *rapid* deliveries — each within `_LOOP_GUARD_FAST_GAP_S` (45s) of the prior — exceeds
  `_LOOP_GUARD_MAX_FAST` (15). A slower gap (real work) resets the run, so a legitimate long
  task never trips no matter how many turns it runs. The run + last-delivery time are
  persisted in the durable watermark, so an MCP restart cannot silently resume the loop. On
  trip the turn is dead-lettered and the watermark advances (no POST), so the orchestrator
  stops receiving and the session idles out — self-healing.
- **Dev-container git** (`safe.directory`): the workspace is bind-mounted and owned by the
  host uid, not `vscode`, so modern git refused every command with "detected dubious
  ownership". The image now trusts all directories at the system level
  (`git config --system safe.directory '*'`); the container is single-purpose and isolated,
  so the cross-user-ownership guard adds nothing. (Committing to a repo owned by a *different*
  uid still requires it be writable by the container user — a host-side concern; the CI smoke
  test makes its scratch repo world-writable to cover a runner uid ≠ the container's 1000.)
- **Audit `meta.json` write robustness**: both meta.json writers in the audit sidecar —
  `aggregate.sh`'s `meta_update` (the periodic + SIGTERM-final `tainted_at`/`killed_at`
  stamps) and `finalize.sh` — now write atomically *within* the audit volume (mktemp in
  `meta.json`'s own directory → same-filesystem `rename()`) **and world-readable**
  (`chmod 0644`). Previously they used a cross-filesystem `mktemp`+`mv` copy at mode `0600`: a
  SIGKILL that cut short the teardown sweep left a truncated, invalid-JSON file, and the
  root-owned `0600` result was unreadable to a non-root host (a CI runner). `jq -e .` failed.
- **Smoke teardown**: git commit inside the dev container (uid 1000) leaves `.git` objects a
  differently-uid'd host runner can't `rm`; the smoke cleanup now falls back to a root
  container to clear the scratch tree.
- **Release pipeline** (`release.yml`): every `v*` tag push had failed at *startup* — the
  reusable `smoke` release-gate requests `contents: read`, which exceeded the workflow's
  top-level `permissions: {}`, so GitHub rejected the whole workflow and **no GitHub Release
  or Homebrew-tap update was ever produced** (v0.5.0's Release was hand-created). The `smoke`
  job now grants itself `contents: read`, so tag pushes actually cut the Release + tap. A
  second latent break: the "download published source tarball" step curled the *public*
  `github.com/<repo>/archive/...` URL, which 404s for a **private** repo (no auth) — it now
  uses the authenticated API tarball endpoint (`/repos/<repo>/tarball/<tag>` with the token).

## [0.5.0] - 2026-07-03

A broad v1.0.0-readiness spring-clean.

### Added
- **CI** (`.github/workflows/ci.yml`): shellcheck + mcp `pytest`/`ruff`/`mypy` on push/PR.
- **Release automation** (`release.yml`) on `v*` tags, plus a reusable smoke workflow, a
  Homebrew formula (`Formula/aidc.rb` + versioned templates), and tarball-audit gates.
- **Lint/type tooling**: `ruff` + `mypy` for the MCP server (both green).
- **Docs**: `CHANGELOG.md`, `SECURITY.md`, `CONTRIBUTING.md`, and an Uninstall section.
- **Tests**: MCP suite grown 100 → 163 — the full `session_*`/`file_*`/`audit_get`/`taint_mark`
  tool surface, the bearer-auth middleware, and the resource layer are now covered.

### Fixed
- **Security**: the rendered `/tmp/aidc-<session>.yaml` (holds the OAuth token) is now created
  and kept `0600` instead of world-readable.
- Two latent MCP bugs surfaced by mypy: `audit_get` raised `TypeError` on every call
  (kwarg collision), and a `session_invoke` stderr-drain deadlock/orphan.
- `session_run` no longer double-delivers (it delivers inline; no duplicate webhook watcher).
- Reproducible MCP image build (installs from `uv.lock`; `.dockerignore` added).

### Changed
- Dead-code removal, helper de-duplication across the CLI, `--help` on every subcommand,
  complete config-snapshot audit record, and doc/artifact fitness fixes (design-09 moved to
  `docs/done/`, README tool list + facts corrected).

## [0.4.4] - 2026-07-03

### Added
- Selectable Claude Code permission modes via `AIDC_CLAUDE_MODE` / config `claude_mode`:
  `yolo` (default) · `safe` · `default` · `acceptEdits` · `auto` · `bypassPermissions` ·
  `dontAsk` · `plan`. Unknown modes make the `aidc-claude` wrapper exit 2.

### Changed
- The v0.4.3 human-in-the-loop deny is now mode-aware: `AskUserQuestion` is denied in every
  mode; `ExitPlanMode` / `EnterPlanMode` are denied in every mode except `plan`. Default
  behavior is byte-identical to v0.4.3 (yolo + all three tools denied).

## [0.4.3] - 2026-07-02

### Fixed
- Orchestrated-session deadlock when the agent called an interactive tool: `aidc-claude`
  now denies `AskUserQuestion`, `ExitPlanMode`, and `EnterPlanMode` so the agent asks in
  plain text over the normal delivery path.
- Delivery-path hardening against an attacker-influenced transcript: defensive JSONL parse
  (crafted lines skipped, never crash the watcher), delivery anchors require a real `uuid`
  (no empty-anchor whole-file replay), and committed text is snapshotted per terminal so it
  is not re-delivered on resume.
- Safety net: if an interactive tool appears anyway, the watcher delivers the rendered
  question instead of hanging silently.

## [0.4.2] - 2026-06-16

### Fixed
- Tool-routing: `session_send` is now framed as "ask the live, context-loaded agent a
  question, or hand it a task," so an orchestrator delegates to the session's resident Claude
  instead of self-serving via `session_exec` / `file_get`. `session_exec` / `file_get` point
  at `session_send`; `session_invoke` sharpened as the fresh/headless tool. Routing-cue tests
  guard the cross-references.

## [0.4.1] - 2026-06-16

### Fixed
- Transcript-watcher replay: the active transcript is now pinned to the tracked `session_id`
  (mtime only as fallback), so copy-forward mtime churn no longer flaps between files and
  re-delivers whole transcripts; genuine rotation is forward-only and torn reads are skipped.
- Premature "ready": `end_turn` segments between user prompts are coalesced into one turn and
  held until the transcript is quiet for `metallm.turn_settle_seconds` (default 4s).
- Resume stability: resume is anchored on the append-only line uuid, so an early settle
  degrades to a follow-up delivery instead of wedging or replaying.

## [0.4.0] - 2026-06-15

### Changed
- **Breaking:** `session_send` is now non-blocking. It injects the prompt and returns a
  send-confirmation (`{status: "sent", delivery: ...}`) immediately; Claude's reply is
  delivered back into the conversation by the transcript watcher (auto-started on first send)
  over the webhook, not in the tool's return value. If no webhook is open, the return says so
  and points at `session_invoke` for an inline answer.

## [0.3.0] - 2026-06-15

### Added
- Reliable JSONL-sourced callback delivery (MCP-15..19): responses are delivered from Claude
  Code's per-session JSONL transcript instead of scraping the tmux pane. Turn completion is
  detected from transcript structure; delivery is exactly-once via a durable
  per-`(session, conversation_id)` high-water mark, with bounded retry, dead-letter, and
  per-attempt instrumentation. Forward-only: a first watch baselines to the current transcript
  end (no history replay).
- Transcript surfacing via an in-container copy-forward mirror into the MCP audit volume
  (scoped per session).
- Open-webhook sessions surfaced in tool descriptions; trigger-first / per-parameter
  descriptions tuned for smaller orchestrating models.

### Changed
- **Breaking:** MCP tool-namespace rename — no exposed tool is named `claude` anymore. The
  session-interaction tools use a `session_*` namespace (`session_invoke`,
  `session_invoke_async`, `session_send`, `session_run`, `session_watch`, `session_unwatch`).
  MCP clients must update their tool configuration.

## [0.2.4] - 2026-06-07

### Fixed
- Claude Code project-path encoding: `.` is now replaced along with `/` when computing the
  per-project session directory, restoring session continuity for repo paths containing dots
  (e.g. `pace.org`). Requires `aidc rebuild` to bake the fixed wrapper into the dev image.
- Removed the MCP session auto-restart: `session_send` / `session_run` now return a clear
  error if Claude is not running rather than silently injecting keystrokes to restart it.

## [0.2.2] - 2026-06-07

### Added
- `claude_session_send` / `claude_session_run` accept `conversation_id` and auto-start the
  background watcher if one is not already active — no explicit watch call needed first.

## [0.2.1] - 2026-06-06

### Added
- `conversation_id` is accepted as optional on the watch tool and auto-injected by MetaLLM,
  so shared-session webhooks route to the correct conversation. Calls without it return a
  clear error. (Tag `v0.2.1-fix1` carries a follow-up patch.)

### Changed
- Sharper session tool descriptions (correct window name, call-this-first guidance, truncation
  warning).

## [0.2.0] - 2026-06-06

### Added
- Agent-window session tools driving the persistent `claude` tmux window:
  `claude_session_send`, `claude_session_run`, `claude_session_watch` /
  `claude_session_unwatch` (idle-detected webhook to a nominated MetaLLM conversation).
- Idle webhook with anchor-based delta extraction.
- `develop` branch established — gitflow now in effect for this repo.

### Removed
- `aidc-isolated-claude` HOME isolation (it triggered an unresolvable consent dialog on every
  fresh container start); the agent tools now share the interactive session's `claude` window.

<!-- Pre-1.0 versions have no link definitions: their tags exist only in the
     private pre-release history, so compare links would 404. -->
[Unreleased]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.43...HEAD
[2.0.0-beta.43]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.42...v2.0.0-beta.43
[2.0.0-beta.42]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.41...v2.0.0-beta.42
[2.0.0-beta.41]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.40...v2.0.0-beta.41
[2.0.0-beta.40]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.39...v2.0.0-beta.40
[2.0.0-beta.39]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.38...v2.0.0-beta.39
[2.0.0-beta.38]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.37...v2.0.0-beta.38
[2.0.0-beta.37]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.36...v2.0.0-beta.37
[2.0.0-beta.36]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.35...v2.0.0-beta.36
[2.0.0-beta.35]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.34...v2.0.0-beta.35
[2.0.0-beta.34]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.33...v2.0.0-beta.34
[2.0.0-beta.33]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.32...v2.0.0-beta.33
[2.0.0-beta.32]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.31...v2.0.0-beta.32
[2.0.0-beta.31]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.30...v2.0.0-beta.31
[2.0.0-beta.30]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.29...v2.0.0-beta.30
[2.0.0-beta.29]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.28...v2.0.0-beta.29
[2.0.0-beta.28]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.27...v2.0.0-beta.28
[2.0.0-beta.27]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.26...v2.0.0-beta.27
[2.0.0-beta.26]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.25...v2.0.0-beta.26
[2.0.0-beta.25]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.24...v2.0.0-beta.25
[2.0.0-beta.24]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.23...v2.0.0-beta.24
[2.0.0-beta.23]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.22...v2.0.0-beta.23
[2.0.0-beta.22]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.21...v2.0.0-beta.22
[2.0.0-beta.21]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.20...v2.0.0-beta.21
[2.0.0-beta.20]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.19...v2.0.0-beta.20
[2.0.0-beta.19]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.18...v2.0.0-beta.19
[2.0.0-beta.18]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.17...v2.0.0-beta.18
[2.0.0-beta.17]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.16...v2.0.0-beta.17
[2.0.0-beta.16]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.15...v2.0.0-beta.16
[2.0.0-beta.15]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.14...v2.0.0-beta.15
[2.0.0-beta.14]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.13...v2.0.0-beta.14
[2.0.0-beta.13]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.12...v2.0.0-beta.13
[2.0.0-beta.12]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.11...v2.0.0-beta.12
[2.0.0-beta.11]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.10...v2.0.0-beta.11
[2.0.0-beta.10]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.9...v2.0.0-beta.10
[2.0.0-beta.9]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.8...v2.0.0-beta.9
[2.0.0-beta.8]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.7...v2.0.0-beta.8
[2.0.0-beta.7]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.6...v2.0.0-beta.7
[2.0.0-beta.6]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.5...v2.0.0-beta.6
[2.0.0-beta.5]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.4...v2.0.0-beta.5
[2.0.0-beta.4]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.3...v2.0.0-beta.4
[2.0.0-beta.3]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.2...v2.0.0-beta.3
[2.0.0-beta.2]: https://github.com/pacepace/aidc/compare/v2.0.0-beta.1...v2.0.0-beta.2
[2.0.0-beta.1]: https://github.com/pacepace/aidc/compare/v1.9.10...v2.0.0-beta.1
[1.9.11]: https://github.com/pacepace/aidc/compare/v1.9.10...v1.9.11
[1.9.10]: https://github.com/pacepace/aidc/compare/v1.9.9...v1.9.10
[1.9.9]: https://github.com/pacepace/aidc/compare/v1.9.8...v1.9.9
[1.9.8]: https://github.com/pacepace/aidc/compare/v1.9.7...v1.9.8
[1.9.7]: https://github.com/pacepace/aidc/compare/v1.9.6...v1.9.7
[1.9.6]: https://github.com/pacepace/aidc/compare/v1.9.5...v1.9.6
[1.9.5]: https://github.com/pacepace/aidc/compare/v1.9.4...v1.9.5
[1.9.4]: https://github.com/pacepace/aidc/compare/v1.9.3...v1.9.4
[1.9.3]: https://github.com/pacepace/aidc/compare/v1.9.2...v1.9.3
[1.9.2]: https://github.com/pacepace/aidc/compare/v1.9.1...v1.9.2
[1.9.1]: https://github.com/pacepace/aidc/compare/v1.9.0...v1.9.1
[1.9.0]: https://github.com/pacepace/aidc/compare/v1.8.3...v1.9.0
[1.8.3]: https://github.com/pacepace/aidc/compare/v1.8.2...v1.8.3
[1.8.2]: https://github.com/pacepace/aidc/compare/v1.8.1...v1.8.2
[1.8.1]: https://github.com/pacepace/aidc/compare/v1.8.0...v1.8.1
[1.8.0]: https://github.com/pacepace/aidc/compare/v1.7.0...v1.8.0
[1.7.0]: https://github.com/pacepace/aidc/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/pacepace/aidc/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/pacepace/aidc/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/pacepace/aidc/compare/v1.4.1...v1.5.0
[1.4.1]: https://github.com/pacepace/aidc/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/pacepace/aidc/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/pacepace/aidc/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/pacepace/aidc/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/pacepace/aidc/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/pacepace/aidc/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/pacepace/aidc/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/pacepace/aidc/releases/tag/v1.0.0
