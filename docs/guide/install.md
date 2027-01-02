# Install, update and remove

## Install

One command (Linux and macOS). Installs the latest release after verifying its
sha256 against the checksum published in the [Homebrew tap](https://github.com/pacepace/homebrew-aidc):

```bash
curl -fsSL https://github.com/pacepace/aidc/releases/latest/download/install.sh | bash
```

Pin a version with `... | bash -s -- --version v1.0.0`; `--list` shows what's
installable. Prefer not to pipe to bash? Download [`install.sh`](https://github.com/pacepace/aidc/releases/latest/download/install.sh),
read it (it's short), and run it — same thing. It installs to
`~/.local/share/aidc/aidc-<version>/` and symlinks `~/.local/bin/aidc`;
upgrading keeps the previous version on disk for rollback (`install.sh --prune`
cleans up). Yes, the sandbox blocks `curl | bash` — for the *agent inside*. On
your host, you're the trusted party; the script verifies what it installs.

From source — what you want for hacking on aidc itself. `make install` just
symlinks `scripts/aidc` into `~/.local/bin`; there is nothing to compile:

```bash
git clone https://github.com/pacepace/aidc.git
cd aidc
make install      # symlinks scripts/aidc into ~/.local/bin
```

Upgrade with `git pull` + `aidc rebuild` (then `aidc upgrade --all`
for what runs).

Or via Homebrew (macOS, or Linux if you already run Linuxbrew):

```bash
brew tap pacepace/aidc
brew install aidc
```

Or fully manually from a release tarball (what `install.sh` automates — the
sha256 to check against is in the tap's [formula](https://github.com/pacepace/homebrew-aidc/blob/main/Formula/aidc.rb)):

```bash
curl -fsSLO https://github.com/pacepace/aidc/archive/refs/tags/v1.0.0.tar.gz
sha256sum v1.0.0.tar.gz   # compare against the formula's sha256
tar xzf v1.0.0.tar.gz && cd aidc-1.0.0
make install
```

However you installed it, `aidc update` moves the CLI to the latest release the
same way: it re-runs the installer, runs `brew upgrade` on the installed
formula, or fast-forwards the checkout, whichever applies, and leaves no older version behind (the
installer's older folders are removed; Homebrew swaps one formula for another, never keeping both).
`aidc update --check` only reports. A release install never gets a beta unless you ask:
`aidc update --beta` moves to the newest beta, `aidc update --version vX.Y.Z` to a release or
beta (on Homebrew it swaps `aidc` for the tap's `aidc@X.Y`, which holds that line's newest
version, and back to `aidc` when the version you move to is the latest release; an older line
pinned this way stays pinned). A beta install's `aidc update` follows the next beta, then the
release. The CLI
and the images are separate: after an update, `aidc rebuild` bakes images at
the new version, then `aidc upgrade --all` moves everything that runs onto them: the sessions, and
aidc's own parts (the git container, the MCP server, the account broker, the cluster's Syncthing).
It lists them and asks; `aidc upgrade <name>` moves one, and `aidc status` shows what is behind.
`update` changes only aidc on this machine, `upgrade` only what runs. The last version's images stay until `aidc images prune` removes them (on a cluster,
`aidc images prune --backend kubernetes`, after `aidc k8s build`).

## Requirements

- Docker (Docker Desktop on macOS/Windows, native Docker on Linux)
- `bash`, `jq`, `docker compose`
- `yq` for full config support (`brew install yq` / `apt install yq`)
- macOS only: grant Docker Desktop access to your `~/Documents` folder if your `~/.claude/` symlinks through there. *System Settings → Privacy & Security → Files and Folders → Docker → Documents Folder*.

## Picking up a new dev image

`aidc restart <name>` restarts the dev container **in place from the existing image** (fast — ~10s — preserves the dev-home volume and Claude's conversation state). It does NOT pull a fresh image, even if the underlying `aidc/dev-base` was rebuilt at a newer version.

After `aidc rebuild`, `aidc upgrade <name>` moves the session onto the new image, and `aidc upgrade --all` everything that runs. The session's home, its conversation, your repo and the audit dir survive; what is running in it stops.

## Uninstall

Kill any running sessions first (`aidc list` then `aidc kill <name>` for each) so no containers or volumes are left behind, then:

```bash
# 1. Remove the CLI symlink (`make install` created it).
#    Homebrew installs: `brew uninstall aidc` instead.
rm ~/.local/bin/aidc

# 2. Remove the built images
docker images --filter=reference='aidc/*' -q | xargs docker image rm

# 3. Remove preserved audit dirs (forensics kept after `aidc kill`)
rm -rf ~/aidc-audit ~/aidc-mcp-audit
```

On a cluster, an admin first removes each user (`aidc user remove <user>`, which also removes the
shared ClusterRoles and admission policies with the last one), then what `aidc k8s setup` made:
`aidc k8s teardown --yes` deletes the `<prefix>-system` namespace, the image registry and the
images on its volume (`--dry-run` lists them first). It refuses while any user remains.

If you moved `audit_dir` elsewhere in your config, remove that path instead of `~/aidc-audit`. Deleting the cloned repo removes everything else.
