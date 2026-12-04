#!/usr/bin/env bash
# desc: Move a session onto this aidc version's images: its proxy sidecars and dev container.
#
# Usage: aidc upgrade <session> [--yes]
#
# Replaces the session's containers on this version's images (owner ruling 2026-12-03: one
# command makes a session current): the proxy sidecars (squid, refresher, policy, audit) when
# any is on another image, then the dev container. The policy sidecar's state volume keeps the
# taint flag; the audit dir is a host folder. A tainted session is refused: it is looked at,
# then killed, never refreshed (a recreated dev container would come back out of its freeze).
# The dev-home volume, workspace bind mount, Claude memory mount, audit dir, and pyenv-versions
# volume all survive.
#
# Adhoc port forwards (aidc proxy) are removed; re-add explicitly post-upgrade.
# Declared ports (--port at create time) survive.
#
# Adhoc network attachments (aidc network <s> add) are ALSO dropped, because
# the recreate below builds a new container and endpoints are container state.
# Note the asymmetry with `aidc restart`, which they survive. Declared networks
# (--network at create time) ride the compose file and come back.
#
# In-flight claude conversation IS interrupted -- the dev container is
# stopped mid-call. claude --continue re-attaches to the same conversation
# when the container comes back up.

set -euo pipefail

trap '' PIPE

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_ROOT:?AIDC_ROOT not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/network.sh
. "$AIDC_SCRIPTS/lib/network.sh"
# shellcheck source=lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=lib/testament.sh
. "$AIDC_SCRIPTS/lib/testament.sh"
# shellcheck source=lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"

# testament's newest release into the session (lib/testament.sh: only when configured; never
# fails the upgrade), through these two: a file into the dev container, a command as its user.
testament_copy() { docker cp "$1" "${DEV_CT}:$2" >/dev/null && docker exec -u root "$DEV_CT" chown 1000:1000 "$2"; }
testament_exec() { docker exec -i -u vscode -e HOME=/home/vscode "$DEV_CT" "$@"; }

NAME=""
YES=0

usage() {
    cat <<'EOF'
aidc upgrade <session> [--yes]

Moves <session> onto this aidc version's images: its proxy sidecars (squid,
refresher, policy, audit; their state, taint flag included, is kept) and its dev
container. dev-home, repo mount, memory, audit dir all survive. A tainted
session is refused.
Adhoc port forwards are removed (re-add via 'aidc proxy <session> add ...').
Adhoc network attachments are removed too (re-add via 'aidc network <session>
add ...'); declared --network attachments survive.
In-flight claude conversation is interrupted; claude --continue re-attaches.
testament's newest release goes into the session too, when your config names its
repo (testament.repo); without access it says so and the upgrade goes on.

Run 'aidc rebuild --backend docker' first if you want the latest image content.

Use 'aidc restart <session>' instead for an in-place restart against the
SAME image (no version swap).
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --yes) YES=1; shift ;;
        --*) die "unknown flag: $1" ;;
        *)
            if [ -z "$NAME" ]; then
                NAME="$1"; shift
            else
                die "unexpected positional argument: $1"
            fi ;;
    esac
done

[ -z "$NAME" ] && { usage >&2; exit 2; }

validate_session_name "$NAME"
require_docker
session_exists "$NAME" || die "no such session: $NAME"

DEV_CT="$(container_name "$NAME" dev)"
PROJECT="$(compose_project_name "$NAME")"
COMPOSE_FILE=$(aidc_session_compose_file "$NAME")

# Sessions created before v1.9.9 kept it in /tmp, and a reboot or a disk cleanup may
# have taken it: nothing else records how the session was made, so recreate it.
[ -f "$COMPOSE_FILE" ] || die "session ${NAME} has no compose file (looked for $(aidc_session_compose_path "$NAME") and $(aidc_legacy_compose_path "$NAME")); it was probably in /tmp and cleared. Recreate the session: aidc kill ${NAME} && aidc create ${NAME} ..."

# A tainted session gets nothing new (SEC-06): it is looked at, then killed. Not knowing is never
# clean (aidc_session_taint).
taint=$(aidc_session_taint "$NAME")
case "$taint" in
    no) ;;
    yes) die "${NAME} is tainted: it gets nothing new (aidc status ${NAME} says why; aidc kill ${NAME}, then aidc create)" ;;
    *) die "cannot tell whether ${NAME} is tainted (${taint#unknown: }); nothing changed" ;;
esac

# Idempotency check: compare current dev container's image digest to the
# tag's digest. If equal, no work to do.
NEW_TAG="aidc/dev-base:${AIDC_VERSION_TAG}"
NEW_DIGEST=$(docker image inspect "$NEW_TAG" --format '{{.Id}}' 2>/dev/null || true)
if [ -z "$NEW_DIGEST" ]; then
    die "no local image found for ${NEW_TAG}; run 'aidc rebuild --backend docker' first"
fi
OLD_DIGEST=$(docker inspect "$DEV_CT" --format '{{.Image}}' 2>/dev/null || true)
# The proxy sidecars the session has, and those on another image than this version's: each one's
# image must be here before anything changes.
# A session made before squid had its own resolver (aidc 2.0.0-beta.13) gets it: the names
# service is added to its compose file (aidc_compose_add_names, just before the recreate), and
# squid, told to use it, is recreated with it.
ADD_NAMES=0
grep -q "^    container_name: aidc-${NAME}-names\$" "$COMPOSE_FILE" || ADD_NAMES=1
PROXY_STALE=""
for role in $AIDC_PROXY_ROLES; do
    ct="$(container_name "$NAME" "$role")"
    img="$(aidc_proxy_image "$role"):${AIDC_VERSION_TAG}"
    want=$(docker image inspect "$img" --format '{{.Id}}' 2>/dev/null || true)
    if ! have=$(docker inspect "$ct" --format '{{.Image}}' 2>/dev/null); then
        if [ "$ADD_NAMES" = 1 ] && { [ "$role" = names ] || [ "$role" = squid ]; }; then
            [ -n "$want" ] || die "no local image found for ${img}; run 'aidc rebuild --backend docker' first"
            PROXY_STALE="${PROXY_STALE:+${PROXY_STALE} }${role}"
        fi
        continue
    fi
    [ -n "$want" ] || die "no local image found for ${img}; run 'aidc rebuild --backend docker' first"
    if [ "$have" != "$want" ] || { [ "$ADD_NAMES" = 1 ] && [ "$role" = squid ]; }; then
        PROXY_STALE="${PROXY_STALE:+${PROXY_STALE} }${role}"
    fi
done
# names lives in squid's network namespace (network_mode: service:squid): a squid made again takes
# a new one, so names is made again with it, or squid would be left with no resolver.
case " ${PROXY_STALE} " in
    *" squid "*) case " ${PROXY_STALE} " in *" names "*) ;; *) PROXY_STALE="${PROXY_STALE} names" ;; esac ;;
esac
# The compose file names every image by this version's tag, whether or not a container moves: a
# release can leave an image byte-for-byte the same under a new tag (nothing in it changed), and a
# file still naming the old tag would fail a later recreate once that tag is pruned.
# pin_compose [strict]: strict (a container is about to be recreated) requires the dev image line;
# otherwise only the lines the file has are moved.
pin_compose() {
    if [ "${1:-}" = strict ] || grep -qE '^[[:space:]]*image:[[:space:]]*aidc/dev-base:' "$COMPOSE_FILE"; then
        aidc_set_compose_dev_image "$COMPOSE_FILE" "$NEW_TAG" \
            || die "could not point ${COMPOSE_FILE} at ${NEW_TAG}; recreate the session instead (aidc kill ${NAME} && aidc create ${NAME} ...)"
    fi
    if grep -qE "^[[:space:]]*image:[[:space:]]*aidc/($(aidc_proxy_image_roles)):" "$COMPOSE_FILE"; then
        aidc_set_compose_proxy_images "$COMPOSE_FILE" "$AIDC_VERSION_TAG" \
            || die "could not point ${COMPOSE_FILE}'s proxy at ${AIDC_VERSION_TAG}; recreate the session instead (aidc kill ${NAME} && aidc create ${NAME} ...)"
    fi
}
if [ -n "$OLD_DIGEST" ] && [ "$OLD_DIGEST" = "$NEW_DIGEST" ] && [ -z "$PROXY_STALE" ]; then
    pin_compose
    info "${NAME} is already on this version's images (dev-base ${NEW_DIGEST}); nothing to do"
    info "(use 'aidc restart ${NAME}' for an in-place restart)"
    aidc_testament_install testament_copy testament_exec
    exit 0
fi

# Pre-flight: warn about the in-flight conversation. Always print the summary;
# only prompt for confirmation if --yes was not passed.
printf '\n' >&2
printf 'This will interrupt %s:\n' "$DEV_CT" >&2
printf '  - any in-flight claude conversation tool call is aborted\n' >&2
printf '    (claude --continue re-attaches to the same conversation when the container comes back)\n' >&2
printf '  - adhoc port forwards (aidc proxy) are removed; re-add after upgrade\n' >&2
printf '  - declared ports (--port at create time) survive\n' >&2
# Adhoc network attachments live in the dev container's own config, so the
# recreate below drops them silently -- unlike `aidc restart`, which they
# survive. Name them here so the user knows what to re-add, rather than
# discovering it when the session can no longer reach a database.
ADHOC_NETS=$(aidc_adhoc_networks "$NAME" "$COMPOSE_FILE" 2>/dev/null || true)
if [ -n "$ADHOC_NETS" ]; then
    printf '  - adhoc network attachments (aidc network) are dropped; re-add after upgrade:\n' >&2
    printf '%s\n' "$ADHOC_NETS" | while IFS= read -r n; do
        [ -z "$n" ] && continue
        printf '        aidc network %s add %s\n' "$NAME" "$n" >&2
    done
fi
printf '  - declared networks (--network at create time) survive\n' >&2
if [ -n "$PROXY_STALE" ]; then
    printf '  - the proxy sidecars (%s) are replaced first: the session has no network for the\n' "$PROXY_STALE" >&2
    printf '    seconds it takes; their state (taint flag) and settings are kept\n' >&2
fi
printf '  - dev-home volume, repo mount, memory, and audit dir all survive\n' >&2
# NET-14: upgrade re-uses the compose file rendered at create time, so a session
# created before v1.3.0 (or with --egress direct) keeps its NATed bridge. Say so
# here rather than let someone upgrade and assume they gained enforcement.
if [ "$(aidc_session_egress_mode "$NAME")" = "direct" ]; then
    printf '\n' >&2
    printf '  NOTE: this session'"'"'s egress is NOT enforced -- its bridge is NATed, so a\n' >&2
    printf '        process inside can bypass squid entirely (no blocklist, no taint).\n' >&2
    printf '        Upgrading does NOT change that: it reuses the compose file rendered\n' >&2
    printf '        at create time. To enforce, recreate the session instead:\n' >&2
    printf '            aidc kill %s && aidc create %s ...\n' "$NAME" "$NAME" >&2
fi
# A session created before the container owned its Claude login (v1.5.0) still
# carries the host's ~/.claude.json and .credentials.json bind mounts in its
# create-time compose file. The credentials mount lands exactly where the new
# image reads its login, so leaving it would keep the stale-inode bridge this
# release removes; the mounts are stripped from the compose file just before
# the recreate (below). Only `create` seeds the onboarding state, so this
# session's first launch after the upgrade runs Claude's onboarding and then
# asks for /login. Say so; the seeded path is one kill + create away.
LEGACY_AUTH_MOUNTS=0
if grep -qE ':/home/vscode/\.claude\.json:ro|:/home/vscode/\.claude/\.credentials\.json:' "$COMPOSE_FILE" 2>/dev/null; then
    LEGACY_AUTH_MOUNTS=1
    printf '\n' >&2
    printf '  NOTE: this session was created before aidc v1.5.0, when Claude'"'"'s login was\n' >&2
    printf '        bridged from the host. Claude'"'"'s login now lives inside the session:\n' >&2
    printf '        the old host mounts are removed by this upgrade, so afterwards Claude\n' >&2
    printf '        runs its first-launch onboarding and then asks for /login.\n' >&2
    printf '        To skip onboarding (seeded from your host) recreate the session:\n' >&2
    printf '            aidc kill %s && aidc create %s ...\n' "$NAME" "$NAME" >&2
fi
printf '\n' >&2
printf '  current image: %s\n' "${OLD_DIGEST:-(unknown)}" >&2
printf '  new image:     %s (%s)\n' "$NEW_DIGEST" "$NEW_TAG" >&2
printf '\n' >&2

if [ "$YES" -ne 1 ]; then
    printf 'Proceed? [y/N] ' >&2
    REPLY=""
    read -r REPLY || true
    case "$REPLY" in
        y|Y) : ;;
        *) info "aborted"; exit 0 ;;
    esac
fi

# Remove adhoc forwards FIRST so stale forwards don't race with the recreate.
# (They'd be gone either way -- CLI-14 -- but removing up front keeps it clean.)
remove_adhoc_forwards "$NAME" "removing adhoc port-forwards (re-add via 'aidc proxy ${NAME} add ...' after upgrade)"

if [ "$LEGACY_AUTH_MOUNTS" -eq 1 ]; then
    if aidc_strip_legacy_auth_mounts "$COMPOSE_FILE"; then
        info "removed the pre-v1.5.0 host login mounts from ${COMPOSE_FILE}"
    else
        die "could not remove the host login mounts from ${COMPOSE_FILE}; recreate the session instead (aidc kill ${NAME} && aidc create ${NAME} ...)"
    fi
fi

if [ "$ADD_NAMES" = 1 ]; then
    aidc_compose_add_names "$COMPOSE_FILE" "$NAME" "$AIDC_VERSION_TAG" "$AIDC_ROOT/proxy/compose.yaml.template" \
        || die "could not give ${COMPOSE_FILE} squid's resolver; recreate the session instead (aidc kill ${NAME} && aidc create ${NAME} ...)"
    info "${NAME}'s proxy gets its own resolver, so its relays are reached through it too"
fi
# The create-time compose file pins every image at the tag current back then; left alone,
# --force-recreate would bring a container back on that OLD tag.
pin_compose strict
if [ -n "$PROXY_STALE" ]; then
    info "replacing ${NAME}'s proxy sidecars (${PROXY_STALE}) on aidc ${AIDC_VERSION_TAG}"
    # shellcheck disable=SC2086  # one service per word
    if ! out=$(docker compose -p "$PROJECT" -f "$COMPOSE_FILE" up -d --force-recreate --no-deps $PROXY_STALE 2>&1); then
        die "docker compose could not recreate ${NAME}'s proxy sidecars ($(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n1)); its dev container is left as it is"
    fi
    for role in $PROXY_STALE; do
        ct="$(container_name "$NAME" "$role")"
        have=$(docker inspect "$ct" --format '{{.Image}}' 2>/dev/null || true)
        img="$(aidc_proxy_image "$role"):${AIDC_VERSION_TAG}"
        want=$(docker image inspect "$img" --format '{{.Id}}' 2>/dev/null || true)
        [ -n "$have" ] && [ "$have" = "$want" ] \
            || die "${ct} came back on ${have:-(unknown)}, not ${img}; its dev container is left as it is"
    done
    # The dev container goes only once squid serves (as create waits): an unhealthy squid would
    # leave the session with no network and nothing saying so.
    SQUID_CT="$(container_name "$NAME" squid)"
    if docker inspect "$SQUID_CT" >/dev/null 2>&1; then
        info "waiting for ${SQUID_CT} to report healthy..."
        i=0 status=""
        while [ "$i" -lt "${AIDC_SQUID_WAIT_SECONDS:-60}" ]; do
            status=$(docker inspect --format '{{.State.Health.Status}}' "$SQUID_CT" 2>/dev/null || printf 'none')
            case "$status" in healthy|unhealthy) break ;; esac
            i=$((i + 1)); sleep 1
        done
        [ "$status" = healthy ] \
            || die "${SQUID_CT} is ${status:-not answering} on aidc ${AIDC_VERSION_TAG}, so the session has no network; its dev container is left as it is (docker logs ${SQUID_CT})"
    fi
    info "proxy of ${NAME} is on aidc ${AIDC_VERSION_TAG}"
    # Its relays, told to the resolver (a new one starts with none).
    aidc_egress_names_sync "$NAME" || info "WARNING: ${NAME}'s relays are reached directly, but not through its proxy yet (above): aidc egress ${NAME} ls, then rm and add one"
fi

info "swapping ${DEV_CT} onto ${NEW_TAG}"
# `up -d --force-recreate --no-deps dev` is the atomic swap primitive:
#   --force-recreate    rebuild the dev container even if config looks fine
#   --no-deps           do NOT also recreate squid/refresher/etc. here: they
#                       were moved above, each checked on this version's image,
#                       and recreating them again would cut the network twice.
if ! docker compose -p "$PROJECT" -f "$COMPOSE_FILE" up -d --force-recreate --no-deps dev >/dev/null 2>&1; then
    die "docker compose up --force-recreate dev failed${PROXY_STALE:+ (the proxy is already on aidc ${AIDC_VERSION_TAG}; aidc upgrade ${NAME} again finishes)}; check 'docker logs ${DEV_CT}'"
fi

# Wait for the new dev container's user-main ready marker.
info "waiting for ${DEV_CT} setup to finish..."
if ! wait_for_dev_ready "$NAME"; then
    die "dev container did not become ready in time; check 'docker logs ${DEV_CT}'"
fi

# Prove the swap happened rather than report the intent: the recreated
# container's image id must be the one we resolved for NEW_TAG.
GOT_DIGEST=$(docker inspect "$DEV_CT" --format '{{.Image}}' 2>/dev/null || true)
if [ "$GOT_DIGEST" != "$NEW_DIGEST" ]; then
    die "${DEV_CT} came back on ${GOT_DIGEST:-(unknown)}, not ${NEW_TAG} (${NEW_DIGEST}); check ${COMPOSE_FILE}"
fi

info "upgraded ${DEV_CT} to ${NEW_TAG}"
aidc_testament_install testament_copy testament_exec
info "  attach with: aidc attach ${NAME}"
