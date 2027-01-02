#!/usr/bin/env bash
# desc: Update the aidc CLI itself (installer, Homebrew, or git checkout).
#
# Usage: aidc update [--check] [--beta] [--version vX.Y.Z]
#
# Detects how this copy of aidc was installed and runs the matching update:
#
#   installer   re-runs the latest release's install.sh (the README's curl one-liner), which
#               installs beside the old version and flips the ~/.local/bin/aidc symlink, then
#               removes the older versions (install.sh --prune), but one a container still runs
#               from: going back is a reinstall
#               with --version, so nothing old is kept (owner ruling 2026-12-01).
#   brew        `brew upgrade` of the installed formula; to reach another formula (--version,
#               --beta, a beta's next line, a beta reaching the release) it uninstalls the
#               installed one and installs the other, checks the `aidc` command is there and
#               puts the old one back when it is not, so Homebrew users never do it by hand
#               and no old version is left behind. A formula pinned with --version stays.
#   git         `git pull --ff-only` in the checkout
#
# This updates the CLI only. Container images are built from the CLI's tree,
# so follow with `aidc rebuild`, then `aidc upgrade --all`.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_ROOT:?AIDC_ROOT not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/update.sh
. "$AIDC_SCRIPTS/lib/update.sh"
# Loaded now, not after the update: Homebrew removes this copy's keg as it installs the new one,
# so a file read after that is gone.
# shellcheck source=lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"

REPO="pacepace/aidc"
INSTALLER_URL="https://github.com/${REPO}/releases/latest/download/install.sh"

CHECK=0
BETA=0
WANT=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            cat <<'HELP'
aidc update [--check] [--beta] [--version vX.Y.Z]

Update the aidc CLI to the latest release, using whichever method installed
this copy (install.sh, Homebrew, or a git checkout).

  --check            report the installed and latest versions; change nothing
  --version vX.Y.Z   install that release or beta instead of the latest. On
                     Homebrew it swaps your formula for the tap's aidc@X.Y
                     (which holds that line's newest release: it says when
                     that is not the one asked for) and the old one is
                     uninstalled; the latest release is the plain aidc
  --beta             move to the newest beta (or newer release); without it a
                     release install never gets a beta
A beta install (one made with --version or --beta) follows the newest release,
betas included, so it is offered the next beta and then the release (on
Homebrew, back on the plain aidc); a release install follows the latest release
only, and an aidc@X.Y pinned with --version stays on its line. --version and
--beta are for installer and Homebrew copies, not a git checkout.

Images are built from the CLI's tree, so after updating run `aidc rebuild`,
then `aidc upgrade --all` for what runs.
HELP
            exit 0 ;;
        --check) CHECK=1; shift ;;
        --beta) BETA=1; shift ;;
        --version)
            [ $# -ge 2 ] || die "--version needs an argument"
            WANT="$2"; shift 2 ;;
        *) die "unknown option '$1' (see aidc update --help)" ;;
    esac
done

KIND="$(aidc_install_kind "$AIDC_ROOT")"
CURRENT="${AIDC_VERSION:-$(head -n1 "${AIDC_ROOT}/VERSION")}"
if [ "$KIND" = git ] && { [ -n "$WANT" ] || [ "$BETA" = 1 ]; }; then
    die "--version and --beta apply to installer and Homebrew copies (this one is a git checkout: check out the tag you want)"
fi
# A beta install, or --beta, follows the newest release betas included (GitHub's latest never
# names one); a release install the latest release.
FOLLOW_BETAS=0
if [ "$BETA" = 1 ] || aidc_is_prerelease "$CURRENT"; then FOLLOW_BETAS=1; fi
STABLE="$(aidc_latest_release_tag "$REPO" || true)"
if [ "$FOLLOW_BETAS" = 1 ]; then
    LATEST="$(aidc_newest_release_tag "$REPO" || true)"
    LATEST_IS="newest, betas included ($([ "$BETA" = 1 ] && echo '--beta' || echo 'this is a beta'))"
    # Without the newest tag, the installer's and Homebrew's default is the latest release,
    # which would replace a beta with an older version (and the installer then prunes the beta).
    if [ -z "$LATEST" ] && [ "$CHECK" = 0 ] && [ -z "$WANT" ] && [ "$KIND" != git ]; then
        die "could not learn the newest release from GitHub (betas included); nothing was changed"
    fi
else
    LATEST="$STABLE"
    LATEST_IS="latest"
fi
info "installed: aidc ${CURRENT} (${KIND}: ${AIDC_ROOT})"
if [ -n "$LATEST" ]; then
    info "latest:    aidc ${LATEST} (${LATEST_IS})"
else
    info "latest:    (could not reach the GitHub releases API)"
fi

if [ "$CHECK" = 1 ]; then
    [ -n "$LATEST" ] || exit 1
    case "$(aidc_semver_cmp "$CURRENT" "$LATEST")" in
        -1) info "update available: run \`aidc update\`"; exit 0 ;;
        *)  info "up to date"; exit 0 ;;
    esac
fi

# Following betas, the newest is asked for by its tag: the installer's and Homebrew's defaults
# are the latest release.
if [ "$FOLLOW_BETAS" = 1 ] && [ -z "$WANT" ] && [ -n "$LATEST" ] && [ "$KIND" != git ] \
        && [ "$(aidc_semver_cmp "$CURRENT" "$LATEST")" = "-1" ]; then
    WANT="$LATEST"
fi

if [ -z "$WANT" ] && [ -n "$LATEST" ] && [ "$KIND" != git ]; then
    if [ "$(aidc_semver_cmp "$CURRENT" "$LATEST")" != "-1" ]; then
        info "already up to date"
        exit 0
    fi
fi

case "$KIND" in
    installer)
        require_cmd curl
        tmp="$(mktemp -d "${TMPDIR:-/tmp}/aidc-update.XXXXXX")"
        trap 'rm -rf "$tmp"' EXIT
        info "fetching ${INSTALLER_URL}"
        curl -fsSL -o "${tmp}/install.sh" "$INSTALLER_URL" \
            || die "could not download install.sh"
        if [ -n "$WANT" ]; then
            bash "${tmp}/install.sh" --version "$WANT"
        else
            bash "${tmp}/install.sh"
        fi
        # The versions installed before stay on disk otherwise; going back is a reinstall
        # (aidc update --version), so none is kept but one a container runs from. By this copy's own
        # install.sh, not the one downloaded: that is the latest release's, which on a beta is
        # older than this and removed the folder under a running MCP server (2.0.0-beta.28). From
        # a copy of it, as this copy's folder is one of those that go.
        cp "${AIDC_ROOT}/install.sh" "${tmp}/prune.sh" 2>/dev/null || cp "${tmp}/install.sh" "${tmp}/prune.sh"
        bash "${tmp}/prune.sh" --prune || info "could not remove the older versions (install.sh --prune)"
        ;;
    brew)
        require_cmd brew
        # Homebrew reads its own copy of the tap, which may be days old: refreshed first, or a
        # new release is not there to install.
        info "running: brew update"
        if ! bu_out=$(brew update 2>&1); then
            info "brew update did not finish (${bu_out##*$'\n'}); going on with the tap as Homebrew has it"
        fi
        formula="$(aidc_brew_formula "$AIDC_ROOT")"
        target="$formula"
        if [ -n "$WANT" ] && ! aidc_is_prerelease "$WANT" && [ "$WANT" = "$STABLE" ]; then
            # The latest release is the unversioned formula's: that is the package to be on
            # (a beta install reaching the release leaves aidc@X.Y for it).
            target=aidc
        elif [ -n "$WANT" ]; then
            target="$(aidc_brew_line_formula "$WANT")"
        fi
        if [ "$target" = "$formula" ]; then
            info "running: brew upgrade ${formula}"
            brew upgrade "$formula"
        else
            # Another formula: both install the `aidc` command (the versioned ones declare the
            # conflict), so the one installed now is uninstalled first, never left behind
            # unlinked, and put back if the new one does not install.
            info "running: brew uninstall ${formula}; brew install pacepace/aidc/${target}"
            brew uninstall "$formula" || die "brew could not uninstall ${formula}; nothing was changed"
            put_back() {
                err "$1; putting ${formula} back"
                brew uninstall "$target" >/dev/null 2>&1 || true
                brew install "pacepace/aidc/${formula}" \
                    || err "and could not put ${formula} back: brew install pacepace/aidc/${formula}"
                exit 1
            }
            brew install "pacepace/aidc/${target}" || put_back "brew could not install ${target}"
            # An aidc@X.Y the tap published before 2.0.0-beta.2 is keg-only. Linking is tried,
            # but it cannot give a formula a command it does not ship (the old template
            # installed no bin/aidc); the bin/aidc check below is what protects the user: with
            # no aidc command, the formula they had is put back.
            brew link --overwrite --force "$target" >/dev/null 2>&1 || true
            prefix="$(brew --prefix 2>/dev/null || true)"
            if [ -z "$prefix" ] || [ ! -x "${prefix}/bin/aidc" ]; then
                put_back "${target} installed but gives no aidc command (an older formula in the tap)"
            fi
        fi
        if [ -n "$WANT" ]; then
            got="$(brew list --versions "$target" 2>/dev/null | awk '{print $NF}')"
            [ -z "$got" ] || [ "v${got}" = "$WANT" ] \
                || info "Homebrew's ${target} holds ${got}, not ${WANT#v}: the tap keeps one version a line"
        fi
        ;;
    git)
        require_cmd git
        if [ -n "$(git -C "$AIDC_ROOT" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
            die "checkout at ${AIDC_ROOT} has uncommitted changes; commit or stash them, then re-run"
        fi
        info "running: git pull --ff-only in ${AIDC_ROOT}"
        git -C "$AIDC_ROOT" pull --ff-only \
            || die "fast-forward pull failed; resolve it in ${AIDC_ROOT} by hand"
        ;;
    *)
        die "cannot tell how aidc was installed at ${AIDC_ROOT}; update it the way you installed it (see docs/guide/install.md)"
        ;;
esac

info "CLI updated. Images are built from the CLI's tree, so next:"
if advice=$(aidc_rebuild_advice); then
    printf '%s\n' "$advice" | while IFS= read -r line; do info "  ${line}"; done
else
    info "  aidc rebuild, or aidc k8s build --force in a cluster   # bake images at the new version"
    info "  aidc upgrade --all           # then everything that runs onto it (it lists them and asks)"
fi
# Homebrew removes the old version's folder itself, and the MCP server on Docker runs from it.
if [ "$KIND" = brew ] && command -v docker >/dev/null 2>&1; then
    ran_from=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/aidc"}}{{.Source}}{{end}}{{end}}' aidc-mcp 2>/dev/null) || ran_from=""
    if [ -n "$ran_from" ] && [ ! -d "$ran_from" ]; then
        info "your MCP server ran from the version Homebrew just removed: it creates no sessions until aidc upgrade mcp"
    fi
fi
