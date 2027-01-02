# Install, update and remove

```bash
curl -fsSL https://github.com/pacepace/aidc/releases/latest/download/install.sh | bash
aidc rebuild                                  # builds the images; the first time takes a while
aidc create my-feature --repo ~/code/some-project
```

It works on Linux and macOS, and on Windows inside WSL. Next: [Work in a session](sessions.md).

## What you need

| | |
|---|---|
| Docker | Docker Desktop on macOS and Windows; on Linux, Docker with its `docker compose` plugin |
| `bash`, `jq`, `envsubst` | `envsubst` is in the package `gettext` |
| [`yq`](https://github.com/mikefarah/yq) | reads your settings. Simple ones work without it; a cluster and the `git:` lists need it |
| `kubectl` | only for a cluster |

On a Mac whose `~/.claude` is a link into `~/Documents`, let Docker read that folder: *System Settings → Privacy & Security →
Files and Folders → Docker → Documents Folder*.

## Ways to install

**The installer** is the command at the top. It checks the download against the checksum published in the
[Homebrew tap](https://github.com/pacepace/homebrew-aidc), and refuses it if they differ. It puts aidc in
`~/.local/share/aidc/aidc-<version>/` and a link at `~/.local/bin/aidc`. That folder must be on your `PATH`.

To read it first, download [`install.sh`](https://github.com/pacepace/aidc/releases/latest/download/install.sh) and run it yourself:

```bash
bash install.sh                      # the latest release
bash install.sh --version v1.0.0     # that one
bash install.sh --list               # what there is
bash install.sh --prune              # remove the older versions it left on disk
```

With `curl`, the switches go at the end: `... | bash -s -- --version v1.0.0`.

**Homebrew:**

```bash
brew tap pacepace/aidc
brew install aidc
```

**From source,** to [work on aidc](developing.md). There is nothing to compile; `make install` makes the link:

```bash
git clone https://github.com/pacepace/aidc.git
cd aidc
make install
```

**By hand, from a release.** Compare the checksum with the one in the tap's
[formula](https://github.com/pacepace/homebrew-aidc/blob/main/Formula/aidc.rb):

```bash
curl -fsSLO https://github.com/pacepace/aidc/archive/refs/tags/v1.0.0.tar.gz
sha256sum v1.0.0.tar.gz
tar xzf v1.0.0.tar.gz && cd aidc-1.0.0
make install
```

aidc cannot update a copy installed by hand.

## Update

Three steps, because there are three things to update:

```bash
aidc update           # the program on this machine
aidc rebuild          # the images, at the new version
aidc upgrade --all    # what is running: it lists what is behind, and asks
```

`aidc update` uses whichever way you installed aidc: the installer again, `brew upgrade`, or `git pull` in your checkout. It leaves no older
version behind, except one a container still runs from.

| | |
|---|---|
| `aidc update --check` | only says whether there is a newer one |
| `aidc update --version vX.Y.Z` | go to that release or beta |
| `aidc update --beta` | go to the newest beta |

- You never get a beta unless you ask. Once on one, `aidc update` takes the next beta, and then the release.
- `--version` and `--beta` are not for a git checkout: check out the tag you want. A checkout with uncommitted changes is not updated.
- On Homebrew, `--version` swaps `aidc` for `aidc@X.Y`, which holds only the newest version of that line, and you stay on that line. Asking
  for the latest release brings you back to `aidc`.

**On a cluster** the images are an admin's to build. `aidc rebuild --on cluster` builds them, or tells you whether they are there
when you are not an admin. See [Run on a cluster](kubernetes.md).

## Move what is running

```bash
aidc status                # what is behind
aidc upgrade my-feature    # one session
aidc upgrade git           # one of aidc's own parts: git, mcp, broker or sync
aidc upgrade --all         # everything
```

Upgrading a session stops what is running in it. Its home folder, conversation, repo and record are kept. Ports and networks you added
while it ran (`aidc proxy`, `aidc network`) have to be added again on Docker. A tainted session is not upgraded.

`aidc restart <name>` is not an upgrade: it restarts the session on the image it already has, in about 10 seconds.

## Remove old images

The last version's images stay until you remove them:

```bash
aidc images prune --dry-run                # what would go
aidc images prune
aidc images prune --on cluster     # a cluster's, by an admin, after aidc k8s build
```

## Uninstall

First the sessions and aidc's own parts, or their containers and storage are left behind:

```bash
aidc list
aidc kill <name>               # each one
aidc mcp disconnect <name>     # each connection aidc mcp status lists, if any
aidc mcp stop
aidc git stop
aidc claude broker stop
```

Then the rest. **This deletes for good** your GitHub and Claude logins in aidc, and the records of your sessions.

```bash
# the containers and networks of the git container and the account broker
docker rm aidc-git-dev aidc-git-squid aidc-claude-broker
docker network rm aidc-git-net aidc-git-egress aidc-claude-broker-net

# their storage, logins included
docker volume rm aidc-git-home aidc-git-cred aidc-git-run aidc-git-requests aidc-claude-accounts aidc-claude-config

# the images
docker images --filter=reference='aidc/*' -q | xargs docker image rm

# the program
rm ~/.local/bin/aidc                       # with Homebrew: brew uninstall aidc
rm -rf ~/.local/share/aidc

# your settings, what aidc keeps for itself, and the records of your sessions
rm -rf ~/.config/aidc ~/.local/state/aidc ~/.local/state/aidc-mcp ~/aidc-audit ~/aidc-mcp-audit
```

Docker says "No such…" for a part you never used. `~/aidc-mcp-audit` is only there from an old version. If you set `audit_dir`, remove
that folder instead of `~/aidc-audit`. If you cloned aidc, delete the clone. If you moved things with `aidc storage move`, some of these
are links into your encrypted folder: delete them there too.

**On a cluster,** an admin removes each user, then what `aidc k8s setup` made:

```bash
aidc user remove <user>            # everything made for them: disk, records and logins
aidc k8s teardown --dry-run        # what would go
aidc k8s teardown --yes            # the <prefix>-system namespace, and the image registry with its images
```

`teardown` refuses while any user is left.
