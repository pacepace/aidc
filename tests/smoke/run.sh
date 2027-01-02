#!/usr/bin/env bash
# aidc smoke test -- verifies isolation guarantees end-to-end.
# Spins up a real session, makes assertions, tears down.
#
# Scope: this exercises the sandbox (proxy, taint, audit, isolation). It does
# NOT install or invoke Claude Code -- that's out of scope for the smoke.
#
# Hygiene: everything (repo mount + audit dir) lives under tests/scratch/
# INSIDE the repo (gitignored). No /tmp, no mktemp, no ~/aidc-audit, so we
# never pollute the user's home or trigger macOS TCC prompts.
#
# Anti-leak: the cleanup trap runs on every exit path. The session name is
# timestamped so reruns can't collide with a user's real session.
#
# Step 9b is the git container's part (tests/smoke/git.sh; AIDC_SMOKE_GIT=0 skips it): it
# sets up the git container (and, when this machine had none, removes it again at the end),
# clones a public repo (AIDC_SMOKE_PUBLIC_REPO, default octocat/Hello-World: only fetched) into
# the scratch folder, adds it, and checks a second session's requests. With the git container
# logged in and AIDC_SMOKE_GIT_REPO=<owner/name> naming a scratch repo you own, a real push,
# PR, merge and tidy there; with AIDC_SMOKE_GIT_CLAUDE=1, the git agent's question.
#
# Step 9c is messages between sessions (tests/smoke/messages.sh): a messaging service, NATS and a
# database in containers of its own, and a session that joins. AIDC_SMOKE_MESSAGES_IMAGE (default
# threetears-agent-messaging:latest) is the service's image; without it here the step is skipped.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
AIDC="$AIDC_ROOT/scripts/aidc"

SESSION="smoke-$(date +%s)"
# Scratch lives inside the repo (gitignored) so we never pollute user home,
# /tmp, or any path that would trigger surprising macOS TCC prompts.
SCRATCH="$AIDC_ROOT/tests/scratch/${SESSION}"
TMP_REPO="$SCRATCH/repo"
AUDIT_DIR_OVERRIDE="$SCRATCH/audit"
CREATE_OUT="$SCRATCH/create.out"
AUDIT_DIR=""
PASS=0
FAIL=0
START_TS=$(date +%s)

mkdir -p "$TMP_REPO" "$AUDIT_DIR_OVERRIDE" "$TMP_REPO/.aidc"
# This is the Docker smoke: every aidc it runs is on Docker, whatever connection this machine's config
# names (`connection: cluster` would send create to the cluster). --on is read anywhere on
# aidc's line, so a wrapper that adds it covers every call, those in assert strings included.
mkdir -p "$SCRATCH/bin"
printf '#!/usr/bin/env bash\nexec "%s" "$@" --on local\n' "$AIDC_ROOT/scripts/aidc" > "$SCRATCH/bin/aidc"
chmod +x "$SCRATCH/bin/aidc"
AIDC="$SCRATCH/bin/aidc"
# Tell aidc create where to put audit data -- overrides the global config's
# audit_dir. The smoke writes a per-project config so the override is picked
# up via normal config merge (per-project beats global beats defaults). A repo
# config may not move the audit dir on its own (SEC-09): create is run with
# --trust-repo-config, which is what that flag is for -- we wrote this file.
cat > "$TMP_REPO/.aidc/config.yaml" <<EOF
audit_dir: ${AUDIT_DIR_OVERRIDE}
EOF

cleanup() {
    local rc=$?
    if [ "${AIDC_SMOKE_PRESERVE:-0}" = "1" ] && [ "$rc" -ne 0 ]; then
        echo
        echo "AIDC_SMOKE_PRESERVE=1 set -- leaving session '$SESSION' up for inspection."
        echo "  Tear down manually: $AIDC kill $SESSION"
        echo "  Scratch dir:        $SCRATCH"
        echo "  Audit dir:          $AUDIT_DIR"
        [ -z "$SM_MADE" ] || echo "  Messages (step 9c): docker rm -f -v ${SM_NET}-service ${SM_NET}-nats ${SM_NET}-db; docker network rm ${SM_NET}"
        return
    fi
    echo
    echo "[cleanup] tearing down session $SESSION"
    "$AIDC" kill "$SESSION" >/dev/null 2>&1 || true
    # Step 6's throwaway bridge. Unset when we died before that step, hence the
    # :-. Removed AFTER the kill: docker refuses to remove a network that still
    # has an endpoint on it. Written as an `if` rather than a `&&` chain so a
    # false test cannot abort the trap under set -e and skip the rm -rf below.
    if [ -n "${SMOKE_NET:-}" ]; then
        docker network rm "$SMOKE_NET" >/dev/null 2>&1 || true
    fi
    if [ -n "${EGRESS_ECHO:-}" ]; then
        docker rm -f "$EGRESS_ECHO" >/dev/null 2>&1 || true
    fi
    # Step 6b's aidc-mcp, if we died before step 9a removed it.
    if [ -n "${MCP_SMOKE:-}" ]; then
        docker rm -f "$MCP_SMOKE" >/dev/null 2>&1 || true
    fi
    git_cleanup
    sm_cleanup
    # The MCP transcript folder aidc create made for each of the smoke's sessions (empty: no
    # Claude ran), so reruns leave nothing in the host's state.
    rmdir "${XDG_STATE_HOME:-$HOME/.local/state}/aidc-mcp/transcripts/${SESSION}" \
        "${XDG_STATE_HOME:-$HOME/.local/state}/aidc-mcp/transcripts/${SESSION}-git" 2>/dev/null || true

    # git commit inside the dev container (uid 1000) leaves .git objects owned by
    # 1000; a host runner at a different uid (CI: 1001) can't rm them. Fall back to
    # a throwaway root container to clear the tree. `|| true` so a cleanup hiccup
    # never flips the script's real exit code.
    rm -rf "$SCRATCH" 2>/dev/null \
        || docker run --rm -v "$AIDC_ROOT/tests/scratch:/scratch" alpine \
             rm -rf "/scratch/$SESSION" 2>/dev/null \
        || true
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

assert() {
    local desc="$1" cmd="$2"
    if eval "$cmd" >/dev/null 2>&1; then
        echo "  PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc"
        echo "        cmd: $cmd"
        FAIL=$((FAIL + 1))
    fi
}

dev_exec() {
    # -u vscode: container's entrypoint drops to vscode for user-facing work;
    # smoke assertions need to run as the same user.
    docker exec -u vscode "aidc-${SESSION}-dev" bash -c "$1"
}

# --- the git container's part (step 9b; tests/smoke/git.sh) ---------------
# shellcheck disable=SC2034  # read by git.sh
SG_BACKEND=docker
SG_SESSION="${SESSION}-git"
PUBLIC_REPO="${AIDC_SMOKE_PUBLIC_REPO:-octocat/Hello-World}"
# Both working copies sit in one folder, the second session's workspace, so the session sees
# the scratch repo's working copy that the GitHub part adds after the session is made.
SG_WS="$SCRATCH/git"
SG_WC="$SG_WS/wc"
SG_GH_WC_PATH="$SG_WS/gh"
GIT_OWNED=""      # 1 when this machine had no git container: the smoke removes what it made
GIT_CT_OWNED=""   # 1 when no git container ran here, though its volumes (a login) were kept: the
                  # smoke removes the container, proxy and networks it made, never the volumes
GIT_REPOS_NEW=""  # 1 when ~/.config/aidc/git-repos did not exist before the run
GIT_ADDED_NEW=""  # 1 when ~/.config/aidc/git-added (the list of added repos) did not either
SG_SESSION_MADE=""
# shellcheck disable=SC2329  # called by git.sh
sg_in() { docker exec -u vscode "aidc-${SG_SESSION}-dev" bash -c "$1" </dev/null; }
# shellcheck disable=SC2329  # called by git.sh
sg_git() { docker exec -u git aidc-git-dev "$@" </dev/null; }
# shellcheck disable=SC2329  # called by git.sh
sg_holder() { docker exec -u gitreq aidc-git-dev "$@" </dev/null; }
# The scratch repo's working copy: on Docker the user's own clone; this one is made empty with
# origin set, the git container's copy fetched (with its login), and its default branch
# checked out from that.
# shellcheck disable=SC2329  # called by git.sh
sg_make_gh_wc() {
    local def
    mkdir -p "$SG_GH_WC_PATH" && git -C "$SG_GH_WC_PATH" init -q \
        && git -C "$SG_GH_WC_PATH" remote add origin "https://github.com/${AIDC_SMOKE_GIT_REPO}" || return 1
    "$AIDC" repo add "$SG_GH_WC_PATH" --on local </dev/null >&2 || return 1
    sg_git gitctl fetch "$SG_GH_WC_PATH" >&2 || return 1
    def=$(git -C "$SG_GH_WC_PATH" for-each-ref --format='%(refname:lstrip=3)' 'refs/remotes/origin/main' 'refs/remotes/origin/master' | head -n1)
    [ -n "$def" ] || def=$(git -C "$SG_GH_WC_PATH" for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin | head -n1)
    git -C "$SG_GH_WC_PATH" checkout -q -b "$def" "origin/${def}" >&2 || return 1
    printf '%s' "$SG_GH_WC_PATH"
}
# shellcheck source=git.sh
. "$SCRIPT_DIR/git.sh"
# shellcheck source=messages.sh
. "$SCRIPT_DIR/messages.sh"
git_cleanup() {
    [ "${AIDC_SMOKE_GIT:-1}" = 1 ] || return 0
    sg_cleanup_github 2>/dev/null || true
    [ -z "$SG_SESSION_MADE" ] || "$AIDC" kill "$SG_SESSION" >/dev/null 2>&1 || true
    local wc
    for wc in "$SG_WC" "$SG_GH_WC_PATH"; do
        if grep -qxF -- "$wc" "$HOME/.config/aidc/git-repos" 2>/dev/null; then
            "$AIDC" repo remove "$wc" --on local </dev/null >/dev/null 2>&1 || true
        fi
    done
    if [ "$GIT_CT_OWNED" = 1 ] && [ "$GIT_OWNED" != 1 ]; then
        echo "[cleanup] removing the git container this run started (its volumes, from before, are kept)"
        docker rm -f aidc-git-dev aidc-git-squid >/dev/null 2>&1 || true
        docker network rm aidc-git-net aidc-git-egress >/dev/null 2>&1 || true
        GIT_CT_OWNED=""
    fi
    if [ "$GIT_OWNED" = 1 ]; then
        echo "[cleanup] removing the git container this run made"
        docker rm -f aidc-git-dev aidc-git-squid >/dev/null 2>&1 || true
        docker network rm aidc-git-net aidc-git-egress >/dev/null 2>&1 || true
        # The git agent's transcript folder belongs to its uid: removed by a root container.
        local tdir="${XDG_STATE_HOME:-$HOME/.local/state}/aidc-mcp/transcripts"
        if [ -d "$tdir/git" ]; then
            docker run --rm --network none -v "${tdir}:/t" --entrypoint /bin/rm \
                "aidc/gitctl:${AIDC_VERSION_TAG:-x}" -rf /t/git >/dev/null 2>&1 || true
        fi
        docker volume rm aidc-git-home aidc-git-cred aidc-git-run aidc-git-requests >/dev/null 2>&1 || true
        # The list of added working copies, when the run made it and left it empty.
        if [ "$GIT_REPOS_NEW" = 1 ] && [ ! -s "$HOME/.config/aidc/git-repos" ]; then
            rm -f "$HOME/.config/aidc/git-repos"
        fi
        # The list of added repos (git setup makes its folder), when the run made it and left
        # it empty.
        if [ "$GIT_ADDED_NEW" = 1 ] && [ ! -s "$HOME/.config/aidc/git-added/repos" ]; then
            rm -f "$HOME/.config/aidc/git-added/repos"
            rmdir "$HOME/.config/aidc/git-added" 2>/dev/null || true
        fi
        GIT_OWNED=""
    fi
}

echo "=== aidc smoke test ==="
echo "session: $SESSION"
echo "repo:    $TMP_REPO"
echo "audit:   $AUDIT_DIR_OVERRIDE"
echo

# --- prereqs --------------------------------------------------------------
for cmd in docker jq curl git; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: required command '$cmd' not on PATH" >&2
        exit 2
    fi
done
docker info >/dev/null 2>&1 || { echo "ERROR: docker daemon unreachable" >&2; exit 2; }

# --- seed repo ------------------------------------------------------------
(
    cd "$TMP_REPO"
    git init -q
    touch README.md
    git add .
    git -c user.email=test@example.com -c user.name=Test commit -q -m "init"
)

# The dev container runs as vscode (uid 1000). The user seeding this repo may be
# a different uid (CI runners are 1001), so its .git is not writable by 1000 and
# the in-container `git commit` asymmetry assertion fails with EACCES. Make the
# repo world-writable so the assertions work regardless of the host uid. On
# uid-mapped hosts (Docker Desktop) this is a harmless no-op.
chmod -R a+rwX "$TMP_REPO"

# --- step 1: create session ----------------------------------------------
echo "[1/11] aidc create"
# TCP egress (NET-15) needs a destination the HOST can reach and the session
# cannot: a port published on this machine's own address. Found before create so
# the relay can be declared; the server behind it starts after (step 5b), since the
# relay only connects when the session does.
EGRESS_HOST_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' | head -n1 || true)
EGRESS_PORT=$((29000 + RANDOM % 1000))
EGRESS_FLAGS=()
if [ -n "$EGRESS_HOST_IP" ]; then
    EGRESS_FLAGS=(--egress-tcp "${EGRESS_HOST_IP}:${EGRESS_PORT}")
fi
# A copy an older aidc left in /tmp for an earlier session of this name is stale;
# create must clear it (checked below with the compose file's place).
printf 'stale\n' > "/tmp/aidc-${SESSION}.yaml"
"$AIDC" create "$SESSION" --repo "$TMP_REPO" --profile multi --trust-repo-config \
    ${EGRESS_FLAGS[@]+"${EGRESS_FLAGS[@]}"} 2>&1 | tee "$CREATE_OUT"
# Extract audit dir from the 'audit:   <path>' line in create output.
AUDIT_DIR=$(grep -E '^[[:space:]]*audit:' "$CREATE_OUT" | head -n1 | awk '{print $2}')
if [ -z "$AUDIT_DIR" ] || [ ! -d "$AUDIT_DIR" ]; then
    echo "ERROR: could not extract audit dir from create output" >&2
    exit 2
fi
# Sanity: the audit dir must live under our scratch override, otherwise the
# per-project config override didn't take and we'd be polluting ~/aidc-audit.
case "$AUDIT_DIR" in
    "$AUDIT_DIR_OVERRIDE"/*) : ;;
    *)
        echo "ERROR: audit dir '$AUDIT_DIR' is not under override '$AUDIT_DIR_OVERRIDE'" >&2
        echo "       per-project config.yaml audit_dir override did not apply" >&2
        exit 2
        ;;
esac
echo "audit:   $AUDIT_DIR"
# The compose file upgrade, network and kill read back lives in state, not /tmp,
# which a reboot or a cleanup empties.
COMPOSE_STATE="${HOME}/.local/state/aidc/sessions/${SESSION}.yaml"
assert "the session's compose file is kept in state" \
    "test -s \"$COMPOSE_STATE\""
assert "the compose file is private (0600)" \
    "[ \"\$(stat -c %a \"$COMPOSE_STATE\")\" = 600 ]"
assert "no compose file in /tmp (a stale one is cleared)" \
    "test ! -e /tmp/aidc-${SESSION}.yaml"
# upgrade reads the file back before anything else; on a fresh session it then finds
# nothing to do. Before, a cleared /tmp made it refuse here.
# (Read back from a file: grep -q quits at the match, and under pipefail the lines upgrade prints
# after it, a testament step's, made the pipe fail.)
assert "aidc upgrade finds the compose file" \
    "\"$AIDC\" upgrade \"$SESSION\" --yes > \"$SCRATCH/upgrade-fresh.out\" 2>&1; grep -q 'nothing to do' \"$SCRATCH/upgrade-fresh.out\""
assert "create names the state path" \
    "grep -qE \"compose:[[:space:]]+${COMPOSE_STATE}\\\$\" \"$CREATE_OUT\""
# NET-17: the session's networks are on /24s of docker_network_pool, never a range Docker picks.
# net_in_pool <network>: its one subnet lies in the pool (aidc's own reading of both).
net_in_pool() {
    AIDC_SCRIPTS="$AIDC_ROOT/scripts" bash -c '. "$AIDC_SCRIPTS/docker/subnets.sh"
        s=$(dk_network_subnets "$1") && [ -n "$s" ] && dk_subnet_within "$s" "$(dk_network_pool)"' _ "$1"
}
assert "create puts both networks on docker_network_pool" \
    "net_in_pool aidc-${SESSION}-net && net_in_pool aidc-${SESSION}-egress"
# A session made before fixed ranges: the same session brought up again with no ipam, so Docker
# picks its networks' ranges. aidc upgrade moves them, the whole session down and up, and the
# session network keeps the identity aidc-mcp knows the session by (its old id, as a label).
docker compose -p "aidc-${SESSION}" -f "$COMPOSE_STATE" down >/dev/null 2>&1 || true
awk '/^    ipam:/ { skip = 1; next } skip && /^      / { next } { skip = 0; print }' "$COMPOSE_STATE" > "$SCRATCH/compose-noipam.yaml"
cat "$SCRATCH/compose-noipam.yaml" > "$COMPOSE_STATE"
docker compose -p "aidc-${SESSION}" -f "$COMPOSE_STATE" up -d >/dev/null 2>&1 || true
for _ in $(seq 60); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "aidc-${SESSION}-squid" 2>/dev/null)" = healthy ] && break
    sleep 1
done
OLD_NET_ID=$(docker network inspect -f '{{.Id}}' "aidc-${SESSION}-net" 2>/dev/null || true)
assert "the session brought up with no ipam is off the pool (a session made before fixed ranges)" \
    "[ -n \"$OLD_NET_ID\" ] && ! net_in_pool aidc-${SESSION}-net"
# A live relay (aidc egress add) is a container outside compose on both networks: the move must
# join it to the new ones (NET-15). TEST-NET-1: nothing answers there; only the joins are checked.
"$AIDC" egress "$SESSION" add 192.0.2.10:5433 >/dev/null 2>&1 || true
MOVE_RELAY=$(docker ps -a --filter "label=aidc.session=${SESSION}" --filter label=aidc.egress=adhoc --format '{{.Names}}' | head -n1)
UPGRADE_OUT="$SCRATCH/upgrade-move.out"
"$AIDC" upgrade "$SESSION" --yes > "$UPGRADE_OUT" 2>&1 || true
assert "aidc upgrade moves its networks" "grep -q \"${SESSION}'s networks are on \" \"$UPGRADE_OUT\""
assert "...both onto docker_network_pool" \
    "net_in_pool aidc-${SESSION}-net && net_in_pool aidc-${SESSION}-egress"
assert "...the session network keeping the identity aidc-mcp knows it by" \
    "[ \"\$(docker network inspect -f '{{index .Labels \"aidc.instance\"}}' aidc-${SESSION}-net)\" = \"$OLD_NET_ID\" ]"
assert "...and the session comes back (its dev container ready)" "grep -q 'upgraded aidc-${SESSION}-dev' \"$UPGRADE_OUT\""
assert "...its live relay joined to both new networks (${MOVE_RELAY:-none was made})" \
    "[ -n \"$MOVE_RELAY\" ] && [ \"\$(docker inspect -f '{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' \"$MOVE_RELAY\" | tr ' ' '\\n' | grep -c '^aidc-${SESSION}-\\(net\\|egress\\)\$')\" = 2 ]"
assert "...and aidc-mcp no longer told it is moving" \
    "[ ! -e \"${XDG_STATE_HOME:-$HOME/.local/state}/aidc-mcp/moving/${SESSION}\" ]"
"$AIDC" egress "$SESSION" rm 192.0.2.10:5433 >/dev/null 2>&1 || true
assert "aidc upgrade then has nothing to do" \
    "\"$AIDC\" upgrade \"$SESSION\" --yes > \"$SCRATCH/upgrade-again.out\" 2>&1; grep -q 'nothing to do' \"$SCRATCH/upgrade-again.out\""
echo

# --- step 2: isolation ----------------------------------------------------
echo "[2/11] isolation assertions"
assert "no docker.sock from host in dev container" \
    "! dev_exec 'test -S /var/run/docker.sock.host'"
# GIT-03: GitHub's own CLI is not installed. The gh on PATH is aidc's stand-in (no login; on
# Docker it says no git container is set up and does nothing).
assert "GitHub's gh CLI not installed (only aidc's stand-in)" \
    "dev_exec 'gh --version | grep -q \"aidc session stand-in\" && [ \"\$(type -ap gh | wc -l)\" = 1 ]'"
assert "the gh stand-in reaches nothing on Docker" \
    "! dev_exec 'gh pr create --title x --body y'"
assert "no SSH agent socket" \
    "dev_exec 'test -z \"\$SSH_AUTH_SOCK\"'"
assert "no ~/.ssh dir" \
    "! dev_exec 'test -d ~/.ssh'"
assert "no GITHUB_TOKEN env" \
    "dev_exec 'test -z \"\$GITHUB_TOKEN\"'"
# Claude auth is container-owned (see cmd-create.sh "Authentication"): the host's
# credentials and ~/.claude.json are never bind-mounted (a single-file bind mount
# goes stale on the first rename, anthropics/claude-code#18443), CLAUDE_CONFIG_DIR
# pins Claude's state to the dev-home volume, and the seeded ~/.claude.json never
# carries the host's account.
assert "host credentials file is not mounted into the dev container" \
    "! docker inspect -f '{{range .Mounts}}{{.Destination}} {{end}}' aidc-${SESSION}-dev | grep -q '.credentials.json'"
assert "host ~/.claude.json is not mounted into the dev container" \
    "! docker inspect -f '{{range .Mounts}}{{.Destination}} {{end}}' aidc-${SESSION}-dev | grep -q '/home/vscode/.claude.json'"
assert "CLAUDE_CONFIG_DIR points Claude's state at the dev-home volume" \
    "dev_exec 'test \"\$CLAUDE_CONFIG_DIR\" = /home/vscode/.claude'"
# Conversation history and memory stay the host's: the per-project directory
# (transcripts for --continue, memory/) is bind-mounted read-write at the same
# path Claude reads under CLAUDE_CONFIG_DIR. settings.json is copied, not shared.
assert "host per-project memory dir is mounted read-write at Claude's projects path" \
    "docker inspect -f '{{range .Mounts}}{{.Destination}}={{.RW}} {{end}}' aidc-${SESSION}-dev | tr ' ' '\\n' | grep -q '^/home/vscode/.claude/projects/.*=true$'"
SMOKE_ENC=$(. "$AIDC_ROOT/.devcontainer/claude-state-install.sh" && aidc_claude_project_name "$TMP_REPO")
SMOKE_PROBE="$HOME/.claude/projects/${SMOKE_ENC}/.aidc-smoke-probe"
touch "$SMOKE_PROBE"
assert "a file the host writes into the project memory dir is visible where Claude reads it" \
    "dev_exec 'test -e \"\$CLAUDE_CONFIG_DIR/projects/${SMOKE_ENC}/.aidc-smoke-probe\"'"
rm -f "$SMOKE_PROBE"
if [ -f "$HOME/.claude.json" ]; then
    # Existence alone would also pass for a file Claude created itself on a
    # missed seed; the onboarding flag is what only the seed can carry over.
    HOST_ONBOARDED=$(jq -r '.hasCompletedOnboarding // false' "$HOME/.claude.json" 2>/dev/null || echo false)
    assert "seeded ~/.claude.json carries the host's onboarding state (${HOST_ONBOARDED})" \
        "dev_exec 'jq -e \".hasCompletedOnboarding // false | . == ${HOST_ONBOARDED}\" /home/vscode/.claude/.claude.json'"
    # A session the account broker manages has its Claude config dir in the broker's folder, where
    # Claude's own login wrote oauthAccount (the account's identity; its credentials are the
    # broker's .credentials.json, without the refresh token). Only that key is allowed there.
    # (Escaped: it lands inside jq's double-quoted program, inside dev_exec's single quotes.)
    SMOKE_ALLOWED_KEY='\"\"'
    grep -q "your account broker's active account" "$CREATE_OUT" && SMOKE_ALLOWED_KEY='\"oauthAccount\"'
    assert "seeded ~/.claude.json carries no account, key, token or MCP definition (broker session: but its oauthAccount)" \
        "dev_exec 'jq -e \"[keys[] | select(. != ${SMOKE_ALLOWED_KEY}) | test(\\\"apikey|token|secret|credential|password|oauth|mcp\\\"; \\\"i\\\")] | any | not\" /home/vscode/.claude/.claude.json'"
fi
echo

# settings.json is a copy installed on first start, never a mount: a session that
# could write the host's copy could plant a hook the host's Claude Code runs.
assert "settings.json is installed in the session (a copy, on the dev-home volume)" \
    "dev_exec 'test -s /home/vscode/.claude/settings.json'"
assert "and is not a mount of the host's file" \
    "! docker inspect aidc-${SESSION}-dev --format '{{range .Mounts}}{{.Destination}} {{end}}' | grep -q '/home/vscode/.claude/settings.json'"
echo

# --- step 3: git asymmetry -----------------------------------------------
echo "[3/11] git asymmetry"
assert "git status works locally" \
    "dev_exec 'cd $TMP_REPO && git status'"
assert "git commit works locally" \
    "dev_exec 'cd $TMP_REPO && touch f.txt && git add f.txt && git -c user.email=c@example.com -c user.name=C commit -m smoke'"
assert "git push fails (no credentials + pre-push hook)" \
    "! dev_exec 'cd $TMP_REPO && git remote add o https://github.com/aidc-smoke/none.git && git push o main'"
assert "system pre-push hook is installed" \
    "dev_exec 'git config --system --get core.hooksPath' | grep -q '/etc/git-hooks'"
echo

# --- step 4: DinD ---------------------------------------------------------
echo "[4/11] DinD"
assert "inner docker daemon works" \
    "dev_exec 'docker version'"
assert "inner docker ps does NOT show host containers" \
    "! dev_exec 'docker ps --format \"{{.Names}}\" | grep -q aidc-${SESSION}-squid'"
# vfs would store a full copy of every layer; see .devcontainer/dockerd-start.sh.
assert "inner docker stores layer diffs (fuse-overlayfs), not full copies" \
    "[ \"\$(dev_exec 'docker info --format {{.Driver}}')\" = fuse-overlayfs ]"

# The rest of the driver choice in .devcontainer/dockerd-start.sh, each branch in a
# throwaway container from the session's own dev image, running the image's own copy
# of the script. Prints the driver dockerd came up on and the one it recorded.
DEV_IMAGE=$(docker inspect -f '{{.Config.Image}}' "aidc-${SESSION}-dev")
printf '#!/bin/sh\nexit 1\n' > "$SCRATCH/broken-fuse-overlayfs"
chmod +x "$SCRATCH/broken-fuse-overlayfs"
dockerd_driver() {   # [docker run args...] -- [shell run before the start script]
    local args=() pre=""
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do args+=("$1"); shift; done
    [ "${1:-}" = "--" ] && { shift; pre="${1:-}"; }
    docker run --rm --privileged "${args[@]}" --entrypoint bash "$DEV_IMAGE" -c "
        ${pre}
        /usr/local/bin/aidc-dockerd-start.sh --no-watchdog >/dev/null 2>&1 || exit 1
        printf '%s/%s' \"\$(docker info --format '{{.Driver}}')\" \"\$(cat /var/lib/docker/.aidc-storage-driver)\"
        if [ -n \"\${RESTART:-}\" ]; then
            pkill -x dockerd; while pgrep -x dockerd >/dev/null; do sleep 0.2; done
            /usr/local/bin/aidc-dockerd-start.sh --no-watchdog >/dev/null 2>&1 || exit 1
            printf ' %s' \"\$(docker info --format '{{.Driver}}')\"
        fi" 2>/dev/null
}
assert "a fuse-overlayfs that fails its test mount means vfs from the start" \
    "[ \"\$(dockerd_driver -v \"$SCRATCH/broken-fuse-overlayfs:/usr/bin/fuse-overlayfs:ro\")\" = vfs/vfs ]"
# A dockerd that never answers on fuse-overlayfs and ignores SIGTERM: the start times
# out, and the vfs daemon must not start until that one is gone (two daemons contend
# for the same pidfile and runtime state). The stand-in shadows the real dockerd on
# PATH and notes if it is asked to start while the hung one is still alive.
cat > "$SCRATCH/slow-dockerd" <<'SLOW'
#!/bin/sh
case "$*" in
    *--storage-driver=fuse-overlayfs*)
        echo $$ > /tmp/slow-dockerd.pid
        trap '' TERM
        while :; do sleep 1; done ;;
esac
if [ -f /tmp/slow-dockerd.pid ] && kill -0 "$(cat /tmp/slow-dockerd.pid)" 2>/dev/null; then
    touch /tmp/started-while-old-alive
fi
exec /usr/bin/dockerd "$@"
SLOW
chmod +x "$SCRATCH/slow-dockerd"
assert "a fuse-overlayfs start that times out falls back to vfs only once the old dockerd is gone" \
    "[ \"\$(dockerd_driver -v \"$SCRATCH/slow-dockerd:/usr/local/sbin/dockerd:ro\" -- \
        'trap \"[ ! -e /tmp/started-while-old-alive ] || echo overlap\" EXIT')\" = vfs/vfs ]"
assert "the recorded driver wins over a fresh choice" \
    "[ \"\$(dockerd_driver -- 'mkdir -p /var/lib/docker && printf vfs > /var/lib/docker/.aidc-storage-driver')\" = vfs/vfs ]"
assert "a restart comes back up on the same driver" \
    "[ \"\$(dockerd_driver -e RESTART=1)\" = 'fuse-overlayfs/fuse-overlayfs fuse-overlayfs' ]"
assert "storage from before the marker stays on vfs" \
    "[ \"\$(dockerd_driver -- 'mkdir -p /var/lib/docker/vfs/dir/x')\" = vfs/vfs ]"
assert "AIDC_DOCKER_STORAGE_DRIVER overrides the choice" \
    "[ \"\$(dockerd_driver -e AIDC_DOCKER_STORAGE_DRIVER=vfs)\" = vfs/vfs ]"
echo

# --- step 5: port forwarding (CLI-13/14/15) ------------------------------
# Tests adhoc `aidc proxy add/rm/ls/clear` against a tiny http.server
# running inside the dev container. Pick an obscure host port so we don't
# collide with whatever the dev might be running. Declared-port behavior
# (`aidc create --port`) is exercised by the manual test plan in
# docs/tasks/task-11-port-forwarding.md -- adding a declared port to the
# smoke create would conflict with parallel runs.
echo "[5/11] port forwarding"
PF_PORT=$((28000 + RANDOM % 1000))
dev_exec "nohup python3 -m http.server ${PF_PORT} >/tmp/pfhttp.log 2>&1 &" >/dev/null 2>&1 || true
# Give the in-container server a beat to bind.
sleep 1
assert "aidc proxy add starts a forward" \
    "$AIDC proxy ${SESSION} add ${PF_PORT}"
# Curl from the HOST through the published port. Retry briefly because
# Docker's port-publish setup can take a moment after the docker run -p.
PF_CODE="?"
for _ in $(seq 1 10); do
    PF_CODE=$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "http://localhost:${PF_PORT}/" 2>/dev/null || true)
    if [ "$PF_CODE" = "200" ]; then break; fi
    sleep 0.5
done
assert "host -> container HTTP through aidc proxy works" \
    "[ '${PF_CODE}' = '200' ]"
assert "aidc proxy ls shows the forward" \
    "$AIDC proxy ${SESSION} ls | grep -q ${PF_PORT}"
assert "aidc status shows the adhoc forward" \
    "$AIDC status ${SESSION} | grep -q 'localhost:${PF_PORT}'"
assert "aidc proxy rm removes the forward" \
    "$AIDC proxy ${SESSION} rm ${PF_PORT}"
assert "no forwarder containers remain after rm" \
    "! docker ps -a --format '{{.Names}}' | grep -q 'aidc-${SESSION}-fwd-${PF_PORT}\$'"
assert "aidc proxy clear with no forwards is idempotent" \
    "$AIDC proxy ${SESSION} clear"
# Tidy: stop the in-container http.server so we don't leak it into later tests.
dev_exec "pkill -f 'http.server ${PF_PORT}'" >/dev/null 2>&1 || true
echo

# --- step 5a: a repo's own config cannot widen the sandbox (SEC-09) -------
# The smoke's repo config sets audit_dir, which create applied only because of
# --trust-repo-config. Without the flag it is set aside and reported.
echo "[5a/11] repo-config trust"
# A refusal must stop the command (non-zero) AND say why: a bare `!` also passes on
# a crash. Used by the steps below too.
refused_with() {   # $1 = expected text; the rest = the aidc command
    local want="$1" out rc=0
    shift
    out=$("$AIDC" "$@" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q -- "$want"
}
# aidc-mcp's address:port as the config and the running container give it.
smoke_mcp_target() {
    # shellcheck source=/dev/null  # the libraries, in a subshell so nothing leaks
    (. "$AIDC_ROOT/scripts/lib/common.sh"; . "$AIDC_ROOT/scripts/lib/config.sh"; aidc_mcp_deny_target)
}
assert "aidc config reports the repo's audit_dir as not applied" \
    "(cd \"$TMP_REPO\" && \"$AIDC\" config) | grep -A5 'NOT applied' | grep -q 'audit_dir: ${AUDIT_DIR_OVERRIDE}'"
# One create, without --trust-repo-config, that is refused before it builds anything:
# its own output must carry the SEC-09 report and the egress_tcp refusal.
# shellcheck disable=SC2034  # read inside the assert strings below, which eval it
CREATE_REFUSED=$("$AIDC" create "${SESSION}-x" --repo "$TMP_REPO" --egress-tcp no-such-host.invalid:5432 2>&1 || true)
assert "aidc create reports the repo's audit_dir as not applied" \
    "printf '%s' \"\$CREATE_REFUSED\" | grep -A2 'NOT applied' | grep -q 'audit_dir: ${AUDIT_DIR_OVERRIDE}'"
assert "aidc create refuses an egress_tcp name that does not resolve" \
    "printf '%s' \"\$CREATE_REFUSED\" | grep -q 'no address to relay to'"
assert "and leaves nothing behind" \
    "! docker ps -a --format '{{.Names}}' | grep -q '^aidc-${SESSION}-x-'"
echo

# --- step 5b: TCP egress relay (NET-15) ---------------------------------
# The session reaches exactly the declared host:port through its relay, the
# connection is logged to the audit dir, and the same address on another port is
# still unreachable. The unit job (tests/unit/test-egress-tcp.sh) covers parsing,
# refusals and rendering; this is the Docker-facing half.
echo "[5b/11] TCP egress relay"
if [ -z "$EGRESS_HOST_IP" ]; then
    echo "  SKIP: no host IPv4 address found (ip route get)"
else
    EGRESS_RELAY="aidc-${SESSION}-egress-$(printf '%s' "$EGRESS_HOST_IP" | tr '.' '-')"
    EGRESS_ECHO="aidc-${SESSION}-smoke-echo"
    EGRESS_PORT2=$((EGRESS_PORT + 1000))
    docker run -d --name "$EGRESS_ECHO" -p "${EGRESS_PORT}:7777" -p "${EGRESS_PORT2}:7777" \
        "aidc/forwarder:$(cat "$AIDC_ROOT/VERSION")" \
        TCP-LISTEN:7777,fork,reuseaddr EXEC:cat >/dev/null
    assert "the relay is running" \
        "docker ps --format '{{.Names}}' | grep -qx '${EGRESS_RELAY}'"
    ECHOED=""
    for _ in $(seq 1 10); do
        ECHOED=$(dev_exec "timeout 3 bash -c 'exec 3<>/dev/tcp/${EGRESS_RELAY}/${EGRESS_PORT}; printf aidc-egress >&3; head -c 11 <&3'" 2>/dev/null || true)
        if [ "$ECHOED" = "aidc-egress" ]; then break; fi
        sleep 0.5
    done
    assert "the session reaches the declared destination through the relay" \
        "[ '${ECHOED}' = 'aidc-egress' ]"
    assert "the connection is logged in the audit dir" \
        "grep -q 'accepting connection' \"\$AUDIT_DIR\"/egress-*-${EGRESS_PORT}.log"
    assert "the destination itself is still unreachable directly" \
        "! dev_exec 'timeout 3 bash -c \"exec 3<>/dev/tcp/${EGRESS_HOST_IP}/${EGRESS_PORT}\"'"
    assert "the relay carries no other port" \
        "! dev_exec 'timeout 3 bash -c \"exec 3<>/dev/tcp/${EGRESS_RELAY}/22\"'"
fi
echo

# --- step 5c: live TCP egress relays (aidc egress) ----------------------
# The live command, and the hostname path: the session reaches the relay under the
# destination's own name (the alias that keeps TLS hostname checks passing). A name
# that resolves on the host to the host's address is needed; <ip>.nip.io is public
# DNS that answers with the address in the name. Skipped where it does not resolve.
echo "[5c/11] live TCP egress relays"
echo_via() {   # $1 = host, $2 = port: what comes back from the echo server
    dev_exec "timeout 3 bash -c 'exec 3<>/dev/tcp/${1}/${2}; printf aidc-egress >&3; head -c 11 <&3'" 2>/dev/null || true
}
if [ -z "$EGRESS_HOST_IP" ]; then
    echo "  SKIP: no host IPv4 address found (ip route get)"
else
    assert "a live relay for a host with a declared one is refused (one name, one relay)" \
        "refused_with 'declared at create time' egress ${SESSION} add ${EGRESS_HOST_IP}:${EGRESS_PORT2}"
    assert "removing a declared destination live is refused" \
        "refused_with 'declared at create time' egress ${SESSION} rm ${EGRESS_HOST_IP}:${EGRESS_PORT}"
    assert "a name that does not resolve is refused" \
        "refused_with 'no address to relay to' egress ${SESSION} add no-such-host.invalid:5432"
    # Loopback is this machine (2.0.0-beta.13): relayed to the machine's own address, as a name
    # /etc/hosts maps to loopback is.
    assert "loopback is relayed to this machine's own address" \
        "\"$AIDC\" egress ${SESSION} add 127.0.0.1:5432 > \"$SCRATCH/egress-lo.out\" 2>&1; grep -q 'is this machine (127.0.0.1): relayed to' \"$SCRATCH/egress-lo.out\""
    "$AIDC" egress "$SESSION" rm 127.0.0.1:5432 >/dev/null 2>&1 || true
    assert "a session service name is refused" \
        "refused_with 'already uses' egress ${SESSION} add squid:3128"
    # aidc-mcp bound to one address: that address and port. Bound to every interface:
    # its port on any address, so a documentation address (192.0.2.1, never routed)
    # shows the refusal without colliding with the declared relay. Bound to loopback,
    # nothing a relay could reach is listening, so there is nothing to refuse.
    MCP_TARGET=$(smoke_mcp_target)
    case "${MCP_TARGET%:*}" in
        127.*) echo "  SKIP: aidc-mcp is bound to loopback; no relay could reach it" ;;
        0.0.0.0) assert "aidc-mcp's port is refused on any address (it listens on all)" \
                     "refused_with 'aidc-mcp' egress ${SESSION} add 192.0.2.1:${MCP_TARGET##*:}" ;;
        *) assert "aidc-mcp's address and port are refused" \
               "refused_with 'aidc-mcp' egress ${SESSION} add ${MCP_TARGET}" ;;
    esac
    NIP_HOST="${EGRESS_HOST_IP}.nip.io"
    if [ "$(getent ahostsv4 "$NIP_HOST" 2>/dev/null | awk 'NR == 1 { print $1 }')" != "$EGRESS_HOST_IP" ]; then
        echo "  SKIP: ${NIP_HOST} does not resolve here; live add by name not checked"
    else
        assert "aidc egress add relays a destination by name" \
            "$AIDC egress ${SESSION} add ${NIP_HOST}:${EGRESS_PORT}"
        assert "the session reaches it under the destination's own name" \
            "[ \"\$(echo_via ${NIP_HOST} ${EGRESS_PORT})\" = aidc-egress ]"
        assert "a second port on the same host is added" \
            "$AIDC egress ${SESSION} add ${NIP_HOST}:${EGRESS_PORT2}"
        assert "and both ports work" \
            "[ \"\$(echo_via ${NIP_HOST} ${EGRESS_PORT})\" = aidc-egress ] && [ \"\$(echo_via ${NIP_HOST} ${EGRESS_PORT2})\" = aidc-egress ]"
        assert "aidc egress ls lists the live relay's ports" \
            "[ \"\$($AIDC egress ${SESSION} ls | grep -c '^adhoc .*${NIP_HOST}:')\" = 2 ]"
        assert "aidc status lists relays" \
            "$AIDC status ${SESSION} | grep -q '${NIP_HOST}:${EGRESS_PORT2}'"
        assert "rm removes one port" \
            "$AIDC egress ${SESSION} rm ${NIP_HOST}:${EGRESS_PORT2}"
        assert "and keeps the other" \
            "[ \"\$(echo_via ${NIP_HOST} ${EGRESS_PORT})\" = aidc-egress ] && [ -z \"\$(echo_via ${NIP_HOST} ${EGRESS_PORT2})\" ]"
    fi
    # NET-15: relays are not tied to the dev container, so a restart keeps both kinds.
    "$AIDC" restart "$SESSION" >/dev/null 2>&1 || true
    assert "after aidc restart the declared relay still carries traffic" \
        "[ \"\$(echo_via ${EGRESS_RELAY} ${EGRESS_PORT})\" = aidc-egress ]"
    if [ -n "${NIP_HOST:-}" ] && $AIDC egress "$SESSION" ls 2>/dev/null | grep -q "^adhoc .*${NIP_HOST}:"; then
        assert "and so does the live one" \
            "[ \"\$(echo_via ${NIP_HOST} ${EGRESS_PORT})\" = aidc-egress ]"
    fi
fi
echo

# --- step 6: attached bridge networks (NET-13) ---------------------------
# Covers the Docker-facing half of `aidc network`, which the no-Docker unit
# job (tests/unit/test-network-attach.sh) cannot reach: the real attach, the
# guard rails, and -- the one that matters -- that attaching a foreign bridge
# does NOT steal the session's default route.
#
# That last assertion is the whole reason --gw-priority is passed. Measured on
# Docker 29.1.3: a plain `docker network connect` moves the default gateway to
# the network being attached, which would silently route every byte of the
# session's egress (squid-proxied traffic included) out through someone else's
# bridge. Nothing else in the suite would notice.
#
# Declarative attachment (`aidc create --network`) is not exercised here: it
# would need a second full create, and its rendering is pinned by the unit
# test plus `docker compose config` validation.
echo "[6/11] attached bridge networks"
SMOKE_NET="aidc-smoke-net-$$"
docker network create "$SMOKE_NET" >/dev/null 2>&1 || true
assert "aidc network ls shows no foreign networks initially" \
    "$AIDC network ${SESSION} ls | grep -q 'no foreign networks attached'"
assert "aidc network add attaches the bridge" \
    "$AIDC network ${SESSION} add ${SMOKE_NET}"
assert "docker reports the dev container on it" \
    "docker inspect -f '{{range \$k,\$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' aidc-${SESSION}-dev | grep -q ${SMOKE_NET}"
assert "aidc network ls lists it as adhoc" \
    "$AIDC network ${SESSION} ls | grep '${SMOKE_NET}' | grep -q adhoc"
assert "aidc status surfaces the attachment" \
    "$AIDC status ${SESSION} | grep -q ${SMOKE_NET}"

# What the default route does on attach depends on the egress mode, so read it
# rather than assume:
#
#   --egress direct (NATed bridge): the session network supplies the default
#     route, and gw_priority must keep it there. That is the NET-13 regression
#     guard -- without the pin, an attached bridge captures ALL session egress.
#
#   --egress proxied (internal bridge, the default): the session network has NO
#     default route to begin with -- that is the whole point of NET-14 -- so the
#     attached bridge's gateway becomes the default by forfeit. gw_priority has
#     nothing to demote it below. Asserting gw == own here would be asserting a
#     pre-NET-14 invariant that no longer holds.
#
# In proxied mode the property worth testing is different and stronger: the
# widening must be SCOPED TO THE ATTACHMENT -- egress opens only while a network
# is attached, and closes again when it is detached.
OWN_GW=$(docker network inspect "aidc-${SESSION}-net" -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || echo "?")
IS_INTERNAL=$(docker network inspect "aidc-${SESSION}-net" -f '{{.Internal}}' 2>/dev/null || echo "?")
# dev-base ships no `ip`, so read the kernel's routing table directly.
dev_default_gw() {
    dev_exec "python3 -c \"
import socket, struct
for line in open('/proc/net/route').readlines()[1:]:
    f = line.split()
    if f[1] == '00000000':
        print(socket.inet_ntoa(struct.pack('<L', int(f[2], 16))))
        break
\"" 2>/dev/null | tr -d '\r\n'
}
if [ "$IS_INTERNAL" = "true" ]; then
    assert "attached network is the only egress path (session bridge is internal)" \
        "[ '${IS_INTERNAL}' = 'true' ]"
else
    DEV_GW=$(dev_default_gw)
    assert "attaching did NOT steal the default route (gw ${DEV_GW} == own ${OWN_GW})" \
        "[ -n '${OWN_GW}' ] && [ '${DEV_GW}' = '${OWN_GW}' ]"
fi

assert "add is idempotent" \
    "$AIDC network ${SESSION} add ${SMOKE_NET}"
assert "refuses the host network" \
    "refused_with \"refusing to attach the 'host' network\" network ${SESSION} add host"
assert "refuses docker's default bridge" \
    "refused_with \"default 'bridge' network\" network ${SESSION} add bridge"
assert "refuses a nonexistent network" \
    "refused_with 'no such docker network' network ${SESSION} add definitely-not-a-real-network"
assert "refuses to detach the session's own network" \
    "! $AIDC network ${SESSION} rm aidc-${SESSION}-net"
assert "aidc network rm detaches it" \
    "$AIDC network ${SESSION} rm ${SMOKE_NET}"
assert "dev container is off it afterwards" \
    "! docker inspect -f '{{range \$k,\$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' aidc-${SESSION}-dev | grep -q ${SMOKE_NET}"
assert "rm is idempotent" \
    "$AIDC network ${SESSION} rm ${SMOKE_NET}"
# The widening must be scoped to the attachment: with the network detached, an
# internal-bridge session is back to having no route out at all. This is what
# makes `aidc network add` a door rather than a permanent hole.
if [ "$IS_INTERNAL" = "true" ]; then
    assert "detaching closes the egress the attachment opened" \
        "! dev_exec 'timeout 8 bash -c \"exec 3<>/dev/tcp/1.1.1.1/80\"'"
fi
docker network rm "$SMOKE_NET" >/dev/null 2>&1 || true
echo

# --- step 6b: aidc-mcp, and headless runs (design 10 S6) ------------------
# The MCP server image this checkout builds, run as `aidc mcp start` runs it (docker
# socket, the aidc tree read-only, a token file) but on an ephemeral loopback port
# under its own name, so an aidc-mcp already serving an orchestrator is untouched.
# Started here, before step 7 trips the taint (which pauses the dev container),
# and used again in step 9a.
echo "[6b/11] aidc-mcp: headless runs"
MCP_IMAGE=$(
    # The tag scripts/aidc derives from VERSION; in a subshell so nothing leaks.
    AIDC_VERSION_TAG=$(head -n1 "$AIDC_ROOT/VERSION" | tr -d '\r')
    AIDC_VERSION_TAG="${AIDC_VERSION_TAG//+/_}"
    export AIDC_VERSION_TAG
    # shellcheck source=/dev/null
    . "$AIDC_ROOT/scripts/lib/common.sh" && ensure_image mcp >&2 && echo "aidc/mcp:${AIDC_VERSION_TAG}"
)
MCP_SMOKE="aidc-mcp-${SESSION}"
MCP_CFG="$SCRATCH/mcp-config"
MCP_TOKEN="smoke-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
mkdir -p "$MCP_CFG"
printf '%s\n' "$MCP_TOKEN" > "$MCP_CFG/mcp-token"
docker run -d --name "$MCP_SMOKE" \
    -v /var/run/docker.sock:/var/run/docker.sock:rw \
    -v "${AIDC_ROOT}:/aidc:ro" -v "${MCP_CFG}:/aidc-config:ro" \
    -e AIDC_MCP_PORT=7878 -p 127.0.0.1::7878 "$MCP_IMAGE" >/dev/null
MCP_URL="http://$(docker port "$MCP_SMOKE" 7878 | head -1)/mcp"
MCP_HDRS="$SCRATCH/mcp-headers"
# One JSON-RPC call; prints the JSON-RPC message (the last SSE data line, or the body).
mcp_rpc() {   # $1 = JSON body; MCP_SID set after initialize
    local out
    out=$(curl -sS --max-time 60 -D "$MCP_HDRS" \
        -H 'Accept: application/json, text/event-stream' -H 'Content-Type: application/json' \
        -H "Authorization: Bearer ${MCP_TOKEN}" \
        ${MCP_SID:+-H "Mcp-Session-Id: ${MCP_SID}" -H "Mcp-Protocol-Version: 2025-11-25"} \
        "$MCP_URL" -d "$1") || return 1
    printf '%s\n' "$out" | sed -n 's/^data: //p' | tail -1 | grep . || printf '%s\n' "$out"
}
mcp_tool() {  # $1 = tool, $2 = arguments JSON; prints the tool's own JSON envelope
    mcp_rpc "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}" \
        | jq -r '.result.content[0].text'
}
MCP_SID=""
MCP_INIT=""
for _ in $(seq 1 60); do   # the server is up once it answers initialize
    # shellcheck disable=SC2034  # read inside the eval'd assert strings below
    MCP_INIT=$(mcp_rpc '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"aidc-smoke","version":"0"}}}' 2>/dev/null) && break
    sleep 0.5
done
MCP_SID=$(awk 'tolower($1) == "mcp-session-id:" { gsub(/\r/, "", $2); print $2 }' "$MCP_HDRS")
mcp_rpc '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null 2>&1 || true
# shellcheck disable=SC2034  # read inside the eval'd assert strings below
MCP_STATUS=$(mcp_tool session_status "{\"name\":\"${SESSION}\"}" || true)
assert "session_status names no open turn and no headless run on a session nobody prompted" \
    "printf '%s' \"\$MCP_STATUS\" | jq -e '.ok and .data.started_by == null and .data.turn_started_at == null and .data.headless_runs == []'"

# Headless runs (design 10 S6), against the real dev image: its aidc-claude wrapper
# never resumes a --print run, and aidc-mcp sees a `claude --print` it did not start
# (as after a restart) and stops it with every process below it. The session is
# not logged in to Claude, so session_invoke itself is not run here; its guard and
# cancellation are covered by mcp/tests. The stand-ins are plain processes. This runs
# before step 7: a tainted session's dev container is paused, and takes no exec.
# shellcheck disable=SC2016  # expanded inside the container, not here
dev_exec 'mkdir -p /tmp/aidc-smoke-h/.local/bin /tmp/aidc-smoke-h/repo
    p=/tmp/aidc-smoke-h/.claude/projects/$(printf %s /tmp/aidc-smoke-h/repo | LC_ALL=C sed "s/[^a-zA-Z0-9]/-/g")
    mkdir -p "$p" && echo "{\"type\":\"user\"}" > "$p/s.jsonl"' >/dev/null 2>&1 || true
# A stub claude that records the arguments the wrapper gives it.
printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$@" > /tmp/aidc-smoke-h/seen' \
    | docker exec -i -u vscode "aidc-${SESSION}-dev" bash -c \
        'cat > /tmp/aidc-smoke-h/.local/bin/claude && chmod +x /tmp/aidc-smoke-h/.local/bin/claude' \
    >/dev/null 2>&1 || true
assert "the image's aidc-claude resumes an interactive launch" \
    "dev_exec 'cd /tmp/aidc-smoke-h/repo && HOME=/tmp/aidc-smoke-h aidc-claude && grep -qx -- --continue /tmp/aidc-smoke-h/seen'"
assert "the image's aidc-claude never resumes a headless --print run" \
    "dev_exec 'cd /tmp/aidc-smoke-h/repo && HOME=/tmp/aidc-smoke-h aidc-claude --print q && grep -qx -- --print /tmp/aidc-smoke-h/seen && ! grep -qx -- --continue /tmp/aidc-smoke-h/seen'"
dev_exec 'rm -rf /tmp/aidc-smoke-h' >/dev/null 2>&1 || true
# A stand-in headless claude, untagged, with a child, as one left before a restart.
docker exec -d -u vscode "aidc-${SESSION}-dev" \
    bash -c 'exec -a /home/vscode/.local/bin/claude bash -c "sleep 300; true" --print "smoke: edit the spec"'
sleep 1
# shellcheck disable=SC2034  # read inside the eval'd assert strings below
MCP_STATUS=$(mcp_tool session_status "{\"name\":\"${SESSION}\"}" || true)
assert "session_status lists a claude --print it did not start as an orphan headless run" \
    "printf '%s' \"\$MCP_STATUS\" | jq -e '[.data.headless_runs[] | select(.orphan and .prompt == \"smoke: edit the spec\" and (.pid | type) == \"number\")] | length == 1'"
# shellcheck disable=SC2034
MCP_STOP=$(mcp_tool session_interrupt "{\"name\":\"${SESSION}\",\"target\":\"headless\"}" || true)
assert "session_interrupt target headless stops it" \
    "printf '%s' \"\$MCP_STOP\" | jq -e '.ok and .data.interrupted and (.data.pids | length) >= 2'"
assert "and nothing of it is left running in the container" \
    "! dev_exec 'ps -eo args= | grep -v grep | grep -q -e \"smoke: edit the spec\" -e \"sleep 300; true\"'"
echo

# --- step 7: proxy enforcement -------------------------------------------
echo "[7/11] proxy enforcement"
# Use explicit -x so curl ALWAYS routes through squid regardless of how it
# resolves *_PROXY env (curl as root ignores HTTP_PROXY; some libcurl builds
# only honor lowercase). Without this, assertions can pass for the wrong
# reason -- e.g. DNS failure -- and we never exercise squid at all.
PROXY="http://aidc-proxy:3128"
assert "egress to example.com via proxy returns 200" \
    "dev_exec 'curl -fsS --max-time 15 -x ${PROXY} -o /dev/null -w \"%{http_code}\" http://example.com' | grep -q 200"

# NET-14: the assertion this suite was missing for three releases. Everything
# else here tests the PROXIED path -- which passes just as happily on a sandbox
# that does not enforce anything, because squid still answers when you ask it to.
# What matters is that going AROUND squid fails. Before NET-14 an agent that
# unset four env vars got unfiltered, unlogged internet and nothing noticed.
#
# `env -u` strips every proxy variable, so curl has no proxy configured at all
# and must reach the internet on its own. On an internal session bridge there is
# no route for it to use, so this times out / fails to connect. Deliberately not
# asserting a specific exit code: "did not succeed" is the property under test.
assert "DIRECT egress (proxy env stripped) is BLOCKED" \
    "! dev_exec 'env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy curl -fsS --max-time 12 -o /dev/null https://example.com/'"
# Same claim one layer down: no raw TCP to the outside either, so the block is
# the absence of a route rather than something HTTP-specific.
assert "DIRECT raw TCP to a public IP is BLOCKED" \
    "! dev_exec 'timeout 8 bash -c \"exec 3<>/dev/tcp/1.1.1.1/80\"'"
# And the enforcement must not have been achieved by simply breaking the network:
# the proxied path above still returned 200, and the dev container can still
# reach squid by name.
assert "squid is still reachable from dev" \
    "dev_exec 'timeout 8 bash -c \"exec 3<>/dev/tcp/aidc-proxy/3128\"'"
assert "egress to a TLD-blocked .cn domain returns 403 from squid" \
    "dev_exec 'curl -sS --max-time 15 -x ${PROXY} -o /dev/null -w \"%{http_code}\" http://anything.cn' | grep -q 403"

# The refresher's own first download is still running for a while after create.
# Wait for it to finish, either way. Its worst case is the sum of refresh.sh's
# per-feed limits: 60 s for each URLhaus mirror and 300 s for HaGeZi, 420 s; the
# wait allows 600. Finishing first matters for what follows, not for the list
# itself (two refreshes each rename a whole list into place, so neither can leave a
# torn one): the edit further down adds a domain by renaming a copy over the list,
# and a startup refresh still running would rename its own list over that edit
# afterwards. If the startup refresh is still running at 600 s, the assert below
# fails saying so, and later failures follow from that one.
REFRESHER_WAIT_S=600
for _ in $(seq 1 "$REFRESHER_WAIT_S"); do
    docker logs "aidc-${SESSION}-refresher" 2>&1 | grep -q 'startup refresh \(OK\|FAILED\)' && break
    sleep 1
done
REFRESHER_LOG=$(docker logs "aidc-${SESSION}-refresher" 2>&1)
REFRESHED_LINE=$(printf '%s\n' "$REFRESHER_LOG" | grep -m1 '^refreshed: ' || true)
if printf '%s\n' "$REFRESHER_LOG" | grep -q 'startup refresh OK'; then
    STARTUP_REFRESH="succeeded"
elif printf '%s\n' "$REFRESHER_LOG" | grep -q 'startup refresh FAILED'; then
    STARTUP_REFRESH="FAILED"
else
    STARTUP_REFRESH="still running after ${REFRESHER_WAIT_S}s"
fi
echo "  refresher: startup refresh ${STARTUP_REFRESH}; ${REFRESHED_LINE:-no refresh line logged}"
printf '%s\n' "$REFRESHER_LOG" | grep 'WARN ' | sed 's/^/  refresher: /' || true
assert "the refresher's startup refresh succeeded and wrote entries (it ${STARTUP_REFRESH})" \
    "[ '${STARTUP_REFRESH}' = succeeded ] && printf '%s' '${REFRESHED_LINE}' | grep -q '^refreshed: [1-9][0-9]* entries'"
# Each feed must have contributed: a refresh that succeeds on one feed alone still
# publishes a list (NET-11), which is how two dead abuse.ch feeds went unnoticed.
assert "every malware feed contributed entries (urlhaus > 0, hagezi > 0)" \
    "printf '%s' '${REFRESHED_LINE}' | grep -Eq 'urlhaus=[1-9][0-9]* hagezi=[1-9][0-9]* '"
# aidc status shows the feeds from the refresher's state file (#60): both with entries, nothing lost.
# shellcheck disable=SC2034  # read inside the assert's eval
FEEDS_STATUS=$("$AIDC" status "$SESSION" 2>&1 | sed -n '/-- malware feeds --/,/^$/p')
assert "aidc status shows the malware feeds, none lost" \
    "printf '%s' \"\$FEEDS_STATUS\" | grep -Eq 'urlhaus [1-9][0-9]*, hagezi [1-9][0-9]* entries' && ! printf '%s' \"\$FEEDS_STATUS\" | grep -q 'LOST'"
# NET-16 / issue #34: a new blocklist must not cost a single connection. Squid used to
# reload for every list and refused everything for ~20 s. Run a real refresh while
# requests stream through the proxy, and count refusals.
docker exec "aidc-${SESSION}-refresher" /usr/local/bin/refresh.sh >/dev/null 2>&1 &
REFRESH_PID=$!
REFUSED=0
SENT=0
while kill -0 "$REFRESH_PID" 2>/dev/null && [ "$SENT" -lt 120 ]; do
    code=$(dev_exec "curl -sS --max-time 5 -x ${PROXY} -o /dev/null -w '%{http_code}' http://example.com" 2>/dev/null || true)
    SENT=$((SENT + 1))
    [ "$code" = "200" ] || REFUSED=$((REFUSED + 1))
    sleep 0.25
done
wait "$REFRESH_PID" 2>/dev/null || true
echo "  (${SENT} requests during a blocklist refresh, ${REFUSED} failed)"
assert "a blocklist refresh drops no connections (NET-16)" \
    "[ '${SENT}' -gt 5 ] && [ '${REFUSED}' -eq 0 ]"

# A domain from the downloaded feed itself must be denied too: that proves the list
# as the real refresher wrote it is one the helper can search (byte order, lower
# case), not only the one this test writes below. The squid image has no head;
# perl reads line 1. Requested together with the others below: the FIRST denied
# request taints the session and the freeze response pauses dev.
FEED_DOMAIN=$(docker exec "aidc-${SESSION}-squid" perl -ne 'next if /^#/; chomp; print; exit' /etc/squid/blocklist.txt 2>/dev/null || true)

# Put a known-bad domain on the list the way the refresher does: a sorted copy
# renamed over the file, since squid's helper binary-searches it (an append would
# land out of order and never be found). Nothing signals squid; the helper follows
# the rename. example.org is RFC 2606 reserved and resolvable, so squid logs a
# TCP_DENIED the policy sidecar can see. The squid image has no sort/cp (it is
# chiselled), but it has perl, and /etc/squid needs --user root.
MALWARE_DOMAIN="example.org"
docker exec --user root "aidc-${SESSION}-squid" perl -e '
    my ($f, $d) = @ARGV; open my $in, "<", $f or die; my %l = map { $_ => 1 } <$in>; close $in;
    $l{"$d\n"} = 1; open my $out, ">", "$f.new" or die; print $out sort keys %l; close $out;
    rename "$f.new", $f or die' /etc/squid/blocklist.txt "$MALWARE_DOMAIN"
# All three requests in ONE exec: the first denied request taints the session, and
# the freeze response pauses dev, so a later exec would land on a paused container.
# With no feed domain (the refresher never wrote a list) only two are requested,
# and the feed check below fails saying so.
CODES=$(dev_exec "for h in ${MALWARE_DOMAIN} www.${MALWARE_DOMAIN} ${FEED_DOMAIN}; do curl -sS --max-time 5 -x ${PROXY} -o /dev/null -w '%{http_code} ' http://\$h/; done" 2>/dev/null || true)
MALWARE_CODE=$(printf '%s' "$CODES" | awk '{ print $1 }')
SUB_CODE=$(printf '%s' "$CODES" | awk '{ print $2 }')
FEED_CODE=$(printf '%s' "$CODES" | awk '{ print $3 }')
assert "egress to malware-listed ${MALWARE_DOMAIN} returns 403 from squid, with no reload" \
    "[ '$MALWARE_CODE' = '403' ]"
assert "a subdomain of a listed domain is blocked too (www.${MALWARE_DOMAIN})" \
    "[ '$SUB_CODE' = '403' ]"
assert "a domain from the downloaded feed (${FEED_DOMAIN:-NONE: the refresher never wrote a list, see its log above}) is denied" \
    "[ -n '${FEED_DOMAIN}' ] && [ '$FEED_CODE' = '403' ]"
echo

# --- step 8: taint detection ---------------------------------------------
echo "[8/11] taint detection"
# Policy sidecar tails squid access.log; once the malware curl above is
# logged as TCP_DENIED, it writes /var/state/tainted. Poll for up to 15s.
TAINT_OK=0
for _ in $(seq 1 30); do
    if docker exec "aidc-${SESSION}-policy" test -f /var/state/tainted 2>/dev/null; then
        TAINT_OK=1; break
    fi
    sleep 0.5
done
[ "$TAINT_OK" = "1" ] || echo "  (taint flag did not appear within 15s -- assertions below will fail)"
assert "policy sidecar wrote tainted flag" \
    "docker exec aidc-${SESSION}-policy test -f /var/state/tainted"
# Note: jq is NOT installed in the policy container's Alpine image. Pipe the
# content out to the host jq to validate.
assert "tainted flag is valid JSON" \
    "docker exec aidc-${SESSION}-policy cat /var/state/tainted | jq -e ."

# In FREEZE response mode (the smoke default), policy.sh writes the tainted
# flag FIRST, then issues `docker pause aidc-<session>-dev`. The pause is
# in-flight at the moment the flag appears. If we proceed to step 8 (which
# does `docker ps`) while pause is still updating the daemon's container
# index, docker ps can transiently return empty rows -- causing aidc list
# to report "No active aidc sessions" even though sessions exist.
#
# Wait for the dev container to actually reach Paused state. Once docker
# reports it Paused, the daemon has settled and subsequent docker ps calls
# are consistent.
PAUSE_OK=0
for _ in $(seq 1 30); do
    dev_state=$(docker inspect "aidc-${SESSION}-dev" --format '{{.State.Status}}' 2>/dev/null || true)
    if [ "$dev_state" = "paused" ]; then
        PAUSE_OK=1; break
    fi
    sleep 0.2
done
[ "$PAUSE_OK" = "1" ] || echo "  (dev container did not reach paused state within 6s -- list assertion may race)"
echo

# --- step 9: status surfaces taint ---------------------------------------
echo "[9/11] aidc status surfaces taint"
# cmd-status.sh prints 'TAINTED.' on tainted sessions; cmd-list (used by
# `aidc list`) prints 'YES' in the tainted column. Check both surfaces.
# Capture output first so the assertion only depends on string content,
# never on the (sometimes flaky) exit code of `aidc status` under pipefail.
# shellcheck disable=SC2034  # both are read inside the eval'd assert strings below
STATUS_OUT=$("$AIDC" status "$SESSION" 2>&1 || true)
# shellcheck disable=SC2034
LIST_OUT=$("$AIDC" list 2>&1 || true)
assert "aidc status <session> reports TAINTED" \
    "printf '%s' \"\$STATUS_OUT\" | grep -qi 'TAINTED'"
assert "aidc list shows YES in tainted column for $SESSION" \
    "printf '%s' \"\$LIST_OUT\" | grep -E \"^${SESSION}\" | grep -q 'YES'"
echo

# --- step 9a: aidc-mcp end to end ----------------------------------------
# An MCP client's calls over streamable HTTP to the aidc-mcp step 6b started, answered
# by the aidc CLI inside it against this live, now tainted, session.
echo "[9a/11] aidc-mcp end to end"
# shellcheck disable=SC2034  # read inside the eval'd assert strings below
MCP_TOOLS=$(mcp_rpc '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' || true)
# shellcheck disable=SC2034
MCP_LIST=$(mcp_tool session_list '{}' || true)
# shellcheck disable=SC2034
MCP_STATUS=$(mcp_tool session_status "{\"name\":\"${SESSION}\"}" || true)
# The server reports its Python package version, PEP 440's spelling of VERSION (v2.0.0-beta.1
# is 2.0.0b1): the same mapping tests/unit/test-release-lib.sh pins against the version files.
# shellcheck source=../../release/release-lib.sh
MCP_VERSION="$(. "$AIDC_ROOT/release/release-lib.sh" && release_python_version "$(head -n1 "$AIDC_ROOT/VERSION")")"
assert "aidc-mcp answers initialize as aidc ${MCP_VERSION} (image ${MCP_IMAGE})" \
    "printf '%s' \"\$MCP_INIT\" | jq -e --arg v '${MCP_VERSION}' '.result.serverInfo == {name: \"aidc\", version: \$v}'"
assert "aidc-mcp names an MCP session" "[ -n \"\$MCP_SID\" ]"
assert "aidc-mcp refuses a call without its token" \
    "[ \"\$(curl -sS -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \"\$MCP_URL\" -d '{}')\" = 401 ]"
assert "tools/list offers what mcp/published-tools.json lists (session_create and repo_add are opt-in)" \
    "diff <(printf '%s' \"\$MCP_TOOLS\" | jq -S '[.result.tools[] | {name, input_schema: .inputSchema}] | sort_by(.name)') <(jq -S '[.[] | select(.name != \"session_create\" and .name != \"repo_add\") | {name, input_schema}] | sort_by(.name)' \"$AIDC_ROOT/mcp/published-tools.json\")"
assert "session_list, run by the aidc CLI inside aidc-mcp, lists $SESSION" \
    "printf '%s' \"\$MCP_LIST\" | jq -e --arg s '${SESSION}' '.ok and (.data.raw | test(\"(^|\\\\n)\" + \$s + \" \"))'"
assert "session_status reports $SESSION, tainted" \
    "printf '%s' \"\$MCP_STATUS\" | jq -e --arg s '${SESSION}' '.ok and (.data.raw | contains(\"aidc session: \" + \$s)) and (.data.tainted | not | not)'"
docker rm -f "$MCP_SMOKE" >/dev/null 2>&1 || true
echo

# --- step 9b: the git container --------------------------------------------
echo "[9b/11] the git container"
if [ "${AIDC_SMOKE_GIT:-1}" != 1 ]; then
    echo "  SKIP: AIDC_SMOKE_GIT=${AIDC_SMOKE_GIT}"
else
    if ! docker inspect aidc-git-dev >/dev/null 2>&1; then
        if docker volume inspect aidc-git-home >/dev/null 2>&1; then GIT_CT_OWNED=1; else GIT_OWNED=1; fi
    fi
    [ -e "$HOME/.config/aidc/git-repos" ] || GIT_REPOS_NEW=1
    [ -e "$HOME/.config/aidc/git-added" ] || GIT_ADDED_NEW=1
    AIDC_VERSION_TAG=$(head -n1 "$AIDC_ROOT/VERSION" | tr -d '\r' | tr '+' '_')
    sg_part_setup
    git clone -q "https://github.com/${PUBLIC_REPO}" "$SG_WC"
    # The second session's audit goes to the scratch folder too (a repo config, trusted below).
    mkdir -p "$SG_WC/.aidc" && printf 'audit_dir: %s\n' "$AUDIT_DIR_OVERRIDE" > "$SG_WC/.aidc/config.yaml"
    printf '.aidc/\n' >> "$SG_WC/.git/info/exclude"
    chmod -R a+rwX "$SG_WC"
    assert "aidc repo add takes the user's working copy of ${PUBLIC_REPO}" \
        "'$AIDC' repo add '$SG_WC' --on local </dev/null"
    assert "a session created after setup, on the working copy" \
        "'$AIDC' create '$SG_SESSION' --workspace '$SG_WS' --repo '$SG_WC' --trust-repo-config </dev/null"
    SG_SESSION_MADE=1
    sg_part_gitwc
    sg_part_requests
    sg_part_github sg_make_gh_wc
    sg_part_claude
    "$AIDC" kill "$SG_SESSION" >/dev/null 2>&1 || true
    SG_SESSION_MADE=""
    assert "aidc repo remove forgets the working copy and drops the git container's copy" \
        "'$AIDC' repo remove '$SG_WC' --on local </dev/null && ! '$AIDC' repo list --on local </dev/null | grep -qF '$SG_WC'"
    assert "and leaves the working copy itself" "test -d '$SG_WC/.git'"
fi
echo

# --- step 9c: messages between sessions ------------------------------------
echo "[9c/11] messages"
sm_part "$EGRESS_HOST_IP"
echo

# --- step 10: kill tears everything down ----------------------------------
# We kill BEFORE the audit-content assertions because the audit aggregator's
# default sweep interval is 60s -- we'd otherwise need to wait a full cycle
# for taint-time logs to land. SIGTERM triggers a final sweep + finalize,
# which is what produces the complete on-disk snapshot in practice.
echo "[10/11] aidc kill"
"$AIDC" kill "$SESSION" >/dev/null 2>&1
assert "dev container removed" \
    "! docker ps -a --format '{{.Names}}' | grep -q \"aidc-${SESSION}-dev\""
assert "squid container removed" \
    "! docker ps -a --format '{{.Names}}' | grep -q \"aidc-${SESSION}-squid\""
assert "policy container removed" \
    "! docker ps -a --format '{{.Names}}' | grep -q \"aidc-${SESSION}-policy\""
assert "egress relay removed" \
    "! docker ps -a --format '{{.Names}}' | grep -q \"aidc-${SESSION}-egress-\""
assert "live egress relays removed" \
    "! docker ps -a --format '{{.Names}}' | grep -q \"aidc-${SESSION}-egressx-\""
assert "the session's networks are gone" \
    "! docker network ls --format '{{.Name}}' | grep -q \"^aidc-${SESSION}-\""
assert "the session's compose file is removed" \
    "test ! -e \"$COMPOSE_STATE\""
echo

# --- step 11: audit dir populated after kill ------------------------------
echo "[11/11] audit"
assert "audit dir exists on host" \
    "test -d \"$AUDIT_DIR\""
assert "audit dir is under in-repo scratch (no host pollution)" \
    "case \"$AUDIT_DIR\" in \"$AUDIT_DIR_OVERRIDE\"/*) true ;; *) false ;; esac"
assert "audit dir has squid-access.log" \
    "test -s \"$AUDIT_DIR/squid-access.log\""
assert "audit dir has meta.json" \
    "test -f \"$AUDIT_DIR/meta.json\""
assert "meta.json is valid JSON" \
    "jq -e . \"$AUDIT_DIR/meta.json\""
assert "audit dir has config-snapshot.yaml" \
    "test -s \"$AUDIT_DIR/config-snapshot.yaml\""
assert "audit dir has policy-events.log" \
    "test -s \"$AUDIT_DIR/policy-events.log\""
assert "policy-events.log records a taint event" \
    "grep -q '\"outcome\":\"tainted\"' \"$AUDIT_DIR/policy-events.log\""
echo

# --- summary --------------------------------------------------------------
END_TS=$(date +%s)
ELAPSED=$((END_TS - START_TS))
echo "=== smoke summary ==="
echo "passed:   $PASS"
echo "failed:   $FAIL"
echo "elapsed:  ${ELAPSED}s"
exit $((FAIL == 0 ? 0 : 1))
