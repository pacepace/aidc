#!/usr/bin/env bash
# Unit tests for `aidc update` (scripts/cmd-update.sh + scripts/lib/update.sh).
#
# Pins, with no network and no Docker:
#
#   1. Install-kind detection from the tree's path/contents: git checkout,
#      Homebrew keg (plain and versioned formula), install.sh layout, unknown.
#   2. Tag comparison without GNU `sort -V` (macOS sort lacks it).
#   3. Dispatch: each kind invokes its own updater and nothing else, --check
#      changes nothing, an up-to-date copy is left alone, and an unknown
#      layout refuses rather than guessing.
#
# The command is run for real with stub curl/brew/git on PATH. The curl stub
# answers the releases API with a canned tag and serves a fake install.sh
# that logs its argv, so the installer path is exercised end to end.
#
# Hygiene: everything under one mktemp dir, removed on exit.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT_REAL="$(cd "$SCRIPT_DIR/../.." && pwd)"
AIDC_SCRIPTS="$AIDC_ROOT_REAL/scripts"

# shellcheck source=../../scripts/lib/update.sh
. "$AIDC_SCRIPTS/lib/update.sh"

PASS=0
FAIL=0

eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc"; echo "    want: $want"; echo "    got:  $got"; FAIL=$((FAIL + 1))
    fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# docker and kubectl are stubs first on PATH, or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$TMP/stub-bin"

# --- 1. install-kind detection ----------------------------------------------
echo "-- install kind --"
mkdir -p "$TMP/clone/.git" "$TMP/wt" \
         "$TMP/Cellar/aidc/1.3.1/libexec" "$TMP/Cellar/aidc@1.3/1.3.1/libexec" \
         "$TMP/share/aidc/aidc-1.3.1" "$TMP/share/aidc/aidc-2.0.0-rc1" \
         "$TMP/opt/aidc-tools" "$TMP/random/aidc-1.3.1"
printf 'gitdir: /elsewhere\n' > "$TMP/wt/.git"
eq "git clone"                 git       "$(aidc_install_kind "$TMP/clone")"
eq "git worktree (.git file)"  git       "$(aidc_install_kind "$TMP/wt")"
eq "brew keg"                  brew      "$(aidc_install_kind "$TMP/Cellar/aidc/1.3.1/libexec")"
eq "brew versioned keg"        brew      "$(aidc_install_kind "$TMP/Cellar/aidc@1.3/1.3.1/libexec")"
eq "install.sh layout"         installer "$(aidc_install_kind "$TMP/share/aidc/aidc-1.3.1")"
eq "install.sh pre-release"    installer "$(aidc_install_kind "$TMP/share/aidc/aidc-2.0.0-rc1")"
eq "aidc-<ver> outside share/aidc is unknown" unknown "$(aidc_install_kind "$TMP/random/aidc-1.3.1")"
eq "arbitrary dir is unknown"  unknown   "$(aidc_install_kind "$TMP/opt/aidc-tools")"

echo
echo "-- brew formula from keg path --"
eq "plain keg"     aidc     "$(aidc_brew_formula "$TMP/Cellar/aidc/1.3.1/libexec")"
eq "versioned keg" aidc@1.3 "$(aidc_brew_formula "$TMP/Cellar/aidc@1.3/1.3.1/libexec")"

# --- 2. tag comparison --------------------------------------------------------
echo
echo "-- semver compare --"
eq "equal"                 0  "$(aidc_semver_cmp v1.3.1 v1.3.1)"
eq "patch older"           -1 "$(aidc_semver_cmp v1.3.0 v1.3.1)"
eq "minor newer"           1  "$(aidc_semver_cmp v1.4.0 v1.3.9)"
eq "major beats minor"     1  "$(aidc_semver_cmp v2.0.0 v1.99.99)"
eq "numeric, not lexical"  1  "$(aidc_semver_cmp v1.10.0 v1.9.0)"
eq "build metadata ignored" 0 "$(aidc_semver_cmp v1.3.1+build5 v1.3.1)"
eq "a beta is below its release, so a beta user is offered it" -1 "$(aidc_semver_cmp v2.0.0-beta.1 v2.0.0)"
eq "...and the release above it"  1  "$(aidc_semver_cmp v2.0.0 v2.0.0-beta.1+b7)"
eq "a beta of 2.0 is above 1.9"  1  "$(aidc_semver_cmp v2.0.0-beta.1 v1.9.10)"
eq "beta numbers as numbers"   -1 "$(aidc_semver_cmp v2.0.0-beta.2 v2.0.0-beta.11)"
eq "the same beta"             0  "$(aidc_semver_cmp v2.0.0-beta.1 v2.0.0-beta.1)"
eq "beta below rc (words compared as text)" -1 "$(aidc_semver_cmp v2.0.0-beta.3 v2.0.0-rc.1)"
eq "a number below a word"     -1 "$(aidc_semver_cmp v2.0.0-1 v2.0.0-alpha)"
eq "a shorter list first"      -1 "$(aidc_semver_cmp v2.0.0-beta v2.0.0-beta.1)"
eq "rc1 and rc2 without a dot" -1 "$(aidc_semver_cmp v1.3.1-rc1 v1.3.1-rc2)"
eq "a dot-joined rc is below its release, as aidc_is_prerelease says it is one" -1 "$(aidc_semver_cmp v2.0.0.rc1 v2.0.0)"
eq "...and two dot-joined ones compare"  -1 "$(aidc_semver_cmp v2.0.0.rc1 v2.0.0.rc2)"
yn() { if AIDC_VERSION_TAG="$1" aidc_newer_version_tag "$2"; then echo yes; else echo no; fi; }
eq "newer: a later release"            yes "$(yn v2.0.0-beta.1 v2.0.0)"
eq "newer: a later beta"               yes "$(yn v2.0.0-beta.1 v2.0.0-beta.2)"
eq "newer: not the same version"       no  "$(yn v2.0.0-beta.1 v2.0.0-beta.1)"
eq "newer: not an older one"           no  "$(yn v2.0.0-beta.1 v1.9.10)"
eq "newer: a tag that is no version is never newer" no "$(yn v2.0.0-beta.1 dev-local-command)"
eq "newer: build metadata in a docker tag (_ for +)" no "$(yn v2.0.0_b.2 v2.0.0_b.1)"
eq "missing v prefix ok"   -1 "$(aidc_semver_cmp 1.2.3 v1.2.4)"

# --- 3. dispatch ----------------------------------------------------------------
# Stubs. curl answers the releases API with $LATEST_TAG and serves a fake
# install.sh; brew and git log their argv. Each records to $TMP/calls.log.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<STUB
#!/usr/bin/env bash
out=""; url=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        http*) url="\$1"; shift ;;
        *) shift ;;
    esac
done
echo "curl \$url" >> "$TMP/calls.log"
case "\$url" in
    *releases/latest/download/install.sh)
        printf '%s\n' '#!/usr/bin/env bash' 'echo "install.sh \$*" >> "$TMP/calls.log"' > "\$out" ;;
    *releases/latest)
        [ -z "\${CURL_FAIL:-}" ] || exit 22
        printf '{"tag_name": "%s"}\n' "\${LATEST_TAG}" ;;
    *releases?per_page=50)
        [ -z "\${CURL_FAIL:-}" ] || exit 22
        if [ -n "\${COMPACT:-}" ]; then
            for t in \${ALL_TAGS:-\$LATEST_TAG}; do printf '{"tag_name":"%s","x":1},' "\$t"; done; echo
        else
            for t in \${ALL_TAGS:-\$LATEST_TAG}; do printf '{"tag_name": "%s"},\n' "\$t"; done
        fi ;;
    *) exit 22 ;;
esac
STUB
printf '#!/usr/bin/env bash\necho "git $*" >> "%s"\n' "$TMP/calls.log" > "$TMP/bin/git"
# brew: logs its argv; `install pacepace/aidc/$BREW_FAIL_INSTALL` fails.
cat > "$TMP/bin/brew" <<STUB_BREW_UPDATE_x89
#!/usr/bin/env bash
echo "brew \$*" >> "$TMP/calls.log"
# --prefix: a prefix whose bin/aidc exists, unless BREW_NO_LINK (an older keg-only formula
# links no command); list --versions prints \$BREW_GOT as the installed version.
if [ "\$1" = update ] && [ -n "\${BREW_UPDATE_FAIL:-}" ]; then
    echo "Error: Fetching /opt/homebrew/Library/Taps/pacepace/homebrew-aidc failed!" >&2
    exit 1
fi
# upgrade/install: removes \$BREW_REMOVES (the old keg, as Homebrew does) before succeeding.
if { [ "\$1" = upgrade ] || [ "\$1" = install ]; } && [ -n "\${BREW_REMOVES:-}" ]; then
    rm -rf "\$BREW_REMOVES"
fi
if [ "\$1" = --prefix ]; then
    if [ -n "\${BREW_NO_LINK:-}" ]; then echo "$TMP/brew-nolink"; else echo "$TMP/brew-prefix"; fi
    exit 0
fi
if [ "\$1 \$2" = "list --versions" ]; then
    [ -z "\${BREW_GOT:-}" ] || echo "\$3 \${BREW_GOT}"
    exit 0
fi
if [ "\$1" = install ] && [ -n "\${BREW_FAIL_INSTALL:-}" ] && [ "\$2" = "pacepace/aidc/\${BREW_FAIL_INSTALL}" ]; then
    exit 1
fi
exit 0
STUB_BREW_UPDATE_x89
chmod +x "$TMP/bin/"*
mkdir -p "$TMP/brew-prefix/bin" "$TMP/brew-nolink"
printf '#!/bin/sh\n' > "$TMP/brew-prefix/bin/aidc"; chmod +x "$TMP/brew-prefix/bin/aidc"

# Run cmd-update.sh against a fake root of the given kind. Args after the
# latest tag go to the command. Combined output lands in $TMP/out.log, the
# exit code in $RC (set in this shell, so never call this in a subshell).
run_update() { # root current_version latest_tag args...
    local root="$1" cur="$2" latest="$3"; shift 3
    : > "$TMP/calls.log"
    mkdir -p "$root"
    printf '%s\n' "$cur" > "$root/VERSION"
    local cmd="$AIDC_SCRIPTS/cmd-update.sh"
    PATH="$TMP/bin:$PATH" LATEST_TAG="$latest" HOME="$TMP/home" \
        AIDC_ROOT="$root" AIDC_SCRIPTS="$AIDC_SCRIPTS" AIDC_VERSION="$cur" \
        bash "$cmd" "$@" > "$TMP/out.log" 2>&1
    RC=$?
}
# What was run, without the lookups (curl, brew --prefix, brew list --versions).
calls() { grep -v -e '^curl ' -e '^brew --prefix' -e '^brew list --versions' -e '^brew update$' "$TMP/calls.log" | tr '\n' ';'; }
said() { grep -c -- "$1" "$TMP/out.log"; }

echo
echo "-- dispatch: installer --"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1
eq "exit 0" 0 "$RC"
eq "runs the downloaded install.sh with no args, then prunes the older versions" "install.sh ;install.sh --prune;" "$(calls)"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1 --version v1.3.1
eq "--version is passed through" "install.sh --version v1.3.1;install.sh --prune;" "$(calls)"

echo
echo "-- install.sh --prune keeps what a container runs from --"
PR="$TMP/prune" PS="$TMP/prune/.local/share/aidc"; mkdir -p "$PR/.local/bin" "$PR/dk"
cat > "$PR/dk/docker" <<'STUB_PRUNE_DOCKER'
#!/bin/sh
[ -z "$DK_DOWN" ] || exit 1
case "$*" in ps*) echo c1; echo c2 ;; *aidc-mcp) echo "$DK_MOUNT" ;; inspect*) printf '/other\n%s\n\n' "$DK_MOUNT" ;; esac
STUB_PRUNE_DOCKER
chmod +x "$PR/dk/docker"
prune() { # leaves the versions kept in $KEPT
    rm -rf "$PS"; mkdir -p "$PS/aidc-1/scripts" "$PS/aidc-2/scripts" "$PS/aidc-3/scripts"
    ln -sfn "$PS/aidc-3/scripts/aidc" "$PR/.local/bin/aidc"
    PATH="$PR/dk:$PATH" HOME="$PR" bash "$AIDC_SCRIPTS/../install.sh" --prune > "$TMP/out.log" 2>&1
    KEPT=$(cd "$PS" && echo *)
}
DK_MOUNT="" DK_DOWN="" prune; eq "no container uses one: only the current is kept" "aidc-3" "$KEPT"
DK_MOUNT="$PS/aidc-2" DK_DOWN="" prune; eq "one a container runs from is kept" "aidc-2 aidc-3" "$KEPT"
DK_MOUNT="" DK_DOWN=1 prune; eq "Docker does not answer: none is removed" "aidc-1 aidc-2 aidc-3" "$KEPT"
DK_MOUNT="$PS/aidc-3" DK_DOWN="" prune; eq "the current one in use is kept as the current" 1 "$(said 'aidc-3 (current)')"
# The whole path: a beta's update, whose downloaded install.sh is an older release's that removes
# every other version. This copy's own must be the one that prunes, and it removes this copy.
rm -rf "$PS"; mkdir -p "$PS/aidc-1.3.0" "$PS/aidc-1.2.0" "$PS/aidc-1.3.1/scripts"
cp "$AIDC_SCRIPTS/../install.sh" "$PS/aidc-1.3.0/"; ln -sfn "$PS/aidc-1.3.1/scripts/aidc" "$PR/.local/bin/aidc"
upd() { : > "$TMP/calls.log"; printf 'v1.3.0\n' > "$PS/aidc-1.3.0/VERSION"
    PATH="$PR/dk:$TMP/bin:$PATH" LATEST_TAG=v1.3.1 HOME="$PR" AIDC_ROOT="$PS/aidc-1.3.0" AIDC_SCRIPTS="$AIDC_SCRIPTS" AIDC_VERSION=v1.3.0 \
        bash "$AIDC_SCRIPTS/cmd-update.sh" > "$TMP/out.log" 2>&1; RC=$?; KEPT=$(cd "$PS" && echo *); }
DK_MOUNT="$PS/aidc-1.3.0" DK_DOWN="" upd
eq "aidc update keeps the version the MCP server runs from" "aidc-1.3.0 aidc-1.3.1" "$KEPT"
DK_MOUNT="" DK_DOWN="" upd
eq "...and with none in use removes its own old folder too, ending cleanly" "0 aidc-1.3.1" "$RC $KEPT"
eq "...the downloaded install.sh only installs" "install.sh ;" "$(calls)"

echo
echo "-- dispatch: brew --"
run_update "$TMP/Cellar/aidc/1.3.0/libexec" v1.3.0 v1.3.1
eq "exit 0" 0 "$RC"
eq "runs brew upgrade aidc" "brew upgrade aidc;" "$(calls)"
eq "...after refreshing Homebrew's copy of the tap first" "brew update" "$(grep -m1 '^brew ' "$TMP/calls.log")"
BREW_UPDATE_FAIL=1 run_update "$TMP/Cellar/aidc/1.3.0/libexec" v1.3.0 v1.3.1
eq "a brew update that fails does not stop the update" "brew upgrade aidc;" "$(calls)"
eq "...exit 0" 0 "$RC"
eq "...and says it did not finish, with brew's own last line" 1 "$(said 'brew update did not finish (Error: Fetching')"
# The old keg is removed while Homebrew installs the new one (as brew does): this copy of aidc
# must have loaded everything it needs first, so it ends cleanly, not "No such file".
KEG="$TMP/Cellar/aidc/1.3.0/libexec"
rm -rf "$KEG"; mkdir -p "$KEG"; cp -R "$AIDC_SCRIPTS" "$KEG/scripts"; printf 'v1.3.0\n' > "$KEG/VERSION"
: > "$TMP/calls.log"
PATH="$TMP/bin:$PATH" LATEST_TAG=v1.3.1 HOME="$TMP/home" BREW_REMOVES="$KEG" \
    AIDC_ROOT="$KEG" AIDC_SCRIPTS="$KEG/scripts" AIDC_VERSION=v1.3.0 \
    bash "$KEG/scripts/cmd-update.sh" > "$TMP/out.log" 2>&1; RC=$?
eq "the old keg removed during the upgrade: the update still ends cleanly" 0 "$RC"
eq "...with no missing-file error" 0 "$(said 'No such file')"
eq "...and gives its advice" 1 "$(said 'CLI updated')"
mkdir -p "$KEG"
PATH="$PR/dk:$PATH" DK_MOUNT="$TMP/Cellar/gone" DK_DOWN="" run_update "$KEG" v1.3.0 v1.3.1
eq "the MCP server ran from the removed keg: says what mends it" 1 "$(said 'until aidc upgrade mcp')"
PATH="$PR/dk:$PATH" DK_MOUNT="$KEG" DK_DOWN="" run_update "$KEG" v1.3.0 v1.3.1
eq "...and not when its folder is there" 0 "$(said 'until aidc upgrade mcp')"
run_update "$TMP/Cellar/aidc@1.3/1.3.0/libexec" v1.3.0 v1.3.1
eq "versioned keg upgrades its own formula" "brew upgrade aidc@1.3;" "$(calls)"
run_update "$TMP/Cellar/aidc/1.9.10/libexec" v1.9.10 v1.9.10 --version v2.0.0-beta.2
eq "--version from the unversioned formula exits 0" 0 "$RC"
eq "...installs the tap's line and makes it your aidc" \
    "brew uninstall aidc;brew install pacepace/aidc/aidc@2.0;brew link --overwrite --force aidc@2.0;" "$(calls)"
BREW_FAIL_INSTALL="aidc@2.0" run_update "$TMP/Cellar/aidc/1.9.10/libexec" v1.9.10 v1.9.10 --version v2.0.0-beta.2
eq "...and when the new one will not install, the old one is put back" \
    "brew uninstall aidc;brew install pacepace/aidc/aidc@2.0;brew uninstall aidc@2.0;brew install pacepace/aidc/aidc;" "$(calls)"
eq "...failing the update" 1 "$RC"
BREW_NO_LINK=1 run_update "$TMP/Cellar/aidc/1.9.10/libexec" v1.9.10 v1.9.10 --version v2.0.0-beta.2
eq "...and when the new one gives no aidc command (an older keg-only formula), the old one is put back" \
    "brew uninstall aidc;brew install pacepace/aidc/aidc@2.0;brew link --overwrite --force aidc@2.0;brew uninstall aidc@2.0;brew install pacepace/aidc/aidc;" "$(calls)"
eq "...failing the update" 1 "$RC"
eq "...saying why" 1 "$(said 'gives no aidc command')"
BREW_GOT="2.0.0-beta.1" run_update "$TMP/Cellar/aidc/1.9.10/libexec" v1.9.10 v1.9.10 --version v2.0.0-beta.2
eq "...and says when the tap's line holds another version than asked" 1 "$(said 'holds 2.0.0-beta.1, not 2.0.0-beta.2')"
run_update "$TMP/Cellar/aidc@1.9/1.9.10/libexec" v1.9.10 v2.0.0
eq "a line pinned with --version stays pinned: plain update upgrades that formula" "brew upgrade aidc@1.9;" "$(calls)"
run_update "$TMP/Cellar/aidc@2.0/2.0.0-beta.1/libexec" v2.0.0-beta.1 v1.9.10 --version v2.0.0-beta.2
eq "--version on the same line upgrades that formula" "brew upgrade aidc@2.0;" "$(calls)"
ALL_TAGS="v1.9.10 v2.0.0-beta.2 v2.0.0-beta.1" run_update "$TMP/Cellar/aidc@2.0/2.0.0-beta.1/libexec" v2.0.0-beta.1 v1.9.10
eq "a beta's plain update follows the next beta, not the latest release" "brew upgrade aidc@2.0;" "$(calls)"
eq "...and says it looked at betas" 1 "$(said 'betas included')"
ALL_TAGS="v1.9.10 v2.0.0-beta.2 v2.1.0-beta.1" run_update "$TMP/Cellar/aidc@2.0/2.0.0-beta.2/libexec" v2.0.0-beta.2 v1.9.10
eq "...onto the next line's formula when the newest beta is there" \
    "brew uninstall aidc@2.0;brew install pacepace/aidc/aidc@2.1;brew link --overwrite --force aidc@2.1;" "$(calls)"

ALL_TAGS="v2.0.0 v2.0.0-beta.2" run_update "$TMP/Cellar/aidc@2.0/2.0.0-beta.2/libexec" v2.0.0-beta.2 v2.0.0
eq "a beta on aidc@2.0 is not stranded there: the release moves it to the unversioned aidc" \
    "brew uninstall aidc@2.0;brew install pacepace/aidc/aidc;brew link --overwrite --force aidc;" "$(calls)"
run_update "$TMP/Cellar/aidc/2.0.0/libexec" v2.0.0 v2.0.0 --version v1.9.10
eq "--version of an older line pins its versioned formula" \
    "brew uninstall aidc;brew install pacepace/aidc/aidc@1.9;brew link --overwrite --force aidc@1.9;" "$(calls)"

echo
echo "-- a pre-release install follows the newest release, pre-releases included --"
ALL_TAGS="v1.9.10 v2.0.0-beta.2 v2.0.0-beta.1" run_update "$TMP/share/aidc/aidc-2.0.0-beta.1" v2.0.0-beta.1 v1.9.10
eq "installer: the next beta by its tag (install.sh's default is the latest release)" "install.sh --version v2.0.0-beta.2;install.sh --prune;" "$(calls)"
ALL_TAGS="v1.9.10 v2.0.0-beta.1" run_update "$TMP/share/aidc/aidc-2.0.0-beta.1" v2.0.0-beta.1 v1.9.10
eq "the newest beta is up to date (never back to the latest release)" "" "$(calls)"
eq "...and says so" 1 "$(said 'already up to date')"
ALL_TAGS="v2.0.0 v2.0.0-beta.2" run_update "$TMP/share/aidc/aidc-2.0.0-beta.2" v2.0.0-beta.2 v2.0.0 --check
eq "--check on a beta reports the release" 1 "$(said 'update available')"
run_update "$TMP/clone" v1.3.0 v1.3.1 --version v1.3.1
eq "--version is refused for a git checkout" 1 "$RC"
run_update "$TMP/clone" v1.3.0 v1.3.1 --beta
eq "...and so is --beta" 1 "$RC"
eq "...running nothing" "" "$(calls)"
CURL_FAIL=1 run_update "$TMP/share/aidc/aidc-2.0.0-beta.1" v2.0.0-beta.1 v1.9.10
eq "a beta that cannot learn the newest release changes nothing (never the latest release over it)" "" "$(calls)"
eq "...and fails, saying why" 1 "$RC"
eq "..." 1 "$(said 'could not learn the newest release')"
COMPACT=1 ALL_TAGS="v1.9.10 v2.0.0-beta.2 v2.0.0-beta.1" run_update "$TMP/share/aidc/aidc-2.0.0-beta.1" v2.0.0-beta.1 v1.9.10
eq "the releases list is read on one line as well as pretty-printed" "install.sh --version v2.0.0-beta.2;install.sh --prune;" "$(calls)"

echo
echo "-- a release install gets a beta only with --beta --"
ALL_TAGS="v1.9.10 v2.0.0-beta.2" run_update "$TMP/share/aidc/aidc-1.9.10" v1.9.10 v1.9.10
eq "plain update: up to date on the latest release, though a beta is out" "" "$(calls)"
ALL_TAGS="v1.9.10 v2.0.0-beta.2" run_update "$TMP/share/aidc/aidc-1.9.10" v1.9.10 v1.9.10 --beta
eq "--beta: the newest beta, by its tag" "install.sh --version v2.0.0-beta.2;install.sh --prune;" "$(calls)"
ALL_TAGS="v1.9.10 v2.0.0-beta.2" run_update "$TMP/Cellar/aidc/1.9.10/libexec" v1.9.10 v1.9.10 --beta
eq "--beta on Homebrew: the beta's line, made your aidc" \
    "brew uninstall aidc;brew install pacepace/aidc/aidc@2.0;brew link --overwrite --force aidc@2.0;" "$(calls)"
ALL_TAGS="v1.9.10 v2.0.0-beta.2" run_update "$TMP/Cellar/aidc/1.9.10/libexec" v1.9.10 v1.9.10
eq "plain update on Homebrew stays on the release (up to date, nothing run)" "" "$(calls)"

echo
echo "-- dispatch: git --"
run_update "$TMP/clone" v1.3.0 v1.3.1
eq "exit 0" 0 "$RC"
eq "status check then ff-only pull" "git -C $TMP/clone status --porcelain --untracked-files=no;git -C $TMP/clone pull --ff-only;" "$(calls)"

echo
echo "-- --check and up-to-date --"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1 --check
eq "--check exits 0" 0 "$RC"
eq "--check reports an update" 1 "$(said 'update available')"
eq "--check runs no updater" "" "$(calls)"
run_update "$TMP/share/aidc/aidc-1.3.1" v1.3.1 v1.3.1
eq "current copy exits 0" 0 "$RC"
eq "current copy is left alone" "" "$(calls)"
eq "and says so" 1 "$(said 'already up to date')"

echo
echo "-- releases API unreachable --"
# curl exits 22 on the API call when CURL_FAIL is set (stub honours it below).
CURL_FAIL=1 run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1 --check
eq "--check exits 1 with no latest" 1 "$RC"
eq "and says the API was unreachable" 1 "$(said 'could not reach')"
CURL_FAIL=1 run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1
eq "plain run still updates (cannot prove current, so try)" "install.sh ;install.sh --prune;" "$(calls)"

echo
echo "-- the advice after an update names the builder for your backend --"
mkdir -p "$TMP/home/.config/aidc"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1
eq "no config (Docker): aidc rebuild" 1 "$(said 'aidc rebuild                 # bake the Docker images')"
eq "...and not the cluster's builder" 0 "$(said 'aidc k8s build')"
eq "...then aidc upgrade --all" 1 "$(said 'aidc upgrade --all')"
printf 'kubernetes:\n  storage_class: s\n' > "$TMP/home/.config/aidc/config.yaml"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1
eq "Docker the default with a kubernetes: block: aidc rebuild" 1 "$(said 'aidc rebuild                 # bake the Docker images')"
eq "...and aidc rebuild --on cluster for the cluster (it works for a cluster user too)" 1 "$(said "aidc rebuild --on cluster   # and the cluster's")"
printf 'connection: cluster\nkubernetes:\n  storage_class: s\n' > "$TMP/home/.config/aidc/config.yaml"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1
eq "kubernetes the default: aidc rebuild, for the cluster's images" 1 "$(said "aidc rebuild                 # the cluster's images at the new version")"
eq "...and not the Docker rebuild" 0 "$(said 'bake the Docker images')"
eq "...and never an admin-only step a cluster user cannot run" 0 "$(said 'aidc k8s build')"
eq "...then aidc upgrade --all" 1 "$(said 'aidc upgrade --all')"
printf 'connection: mac\nkubernetes:\n  storage_class: s\n' > "$TMP/home/.config/aidc/config.yaml"
mkdir -p "$TMP/home/.config/aidc/synced"; printf 'name: mac\ntype: remote\nmachine: %s\nssh: me@mac\n' "$(printf '0%.0s' $(seq 32))" > "$TMP/home/.config/aidc/synced/connection-mac.yaml"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1
eq "another machine the default: it was not updated, so this one's Docker is named" 1 "$(said 'aidc rebuild --on local      # bake the Docker images')"
eq "...and the cluster by its name" 1 "$(said "aidc rebuild --on cluster   # and the cluster's")"
rm -r "$TMP/home/.config/aidc/synced"
printf 'backend: podman\n' > "$TMP/home/.config/aidc/config.yaml"
run_update "$TMP/share/aidc/aidc-1.3.0" v1.3.0 v1.3.1
eq "a config with the backend: of before: says what replaces it" 1 "$(said 'Run: aidc connection use')"
eq "...and still gives both builders" 1 "$(said 'aidc rebuild, or aidc k8s build --force in a cluster')"
rm -f "$TMP/home/.config/aidc/config.yaml"

echo
echo "-- unknown layout --"
run_update "$TMP/opt/aidc-tools" v1.3.0 v1.3.1
eq "refuses" 1 "$RC"
eq "says why" 1 "$(said 'cannot tell how aidc was installed')"
eq "runs nothing" "" "$(calls)"

echo
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
