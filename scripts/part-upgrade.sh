#!/usr/bin/env bash
# aidc upgrade git|mcp|broker|sync [--yes]: one of aidc's own running parts onto this aidc
# version (scripts/aidc sends these names here unless a session has the name). The part's own
# start code does it (docker/parts.sh, k8s/parts.sh). One that is off is refused, never turned on:
# upgrade is for what runs. It is rolled on the same version too, as a session is, because a
# forced rebuild keeps the version. aidc itself is never updated here (aidc update).

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_VERSION_TAG:?AIDC_VERSION_TAG not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"

usage() {
    cat <<'USAGE'
aidc upgrade git|mcp|broker|sync [--yes]

Moves one of aidc's own running parts onto the aidc version installed here, on your default
connection or the one --on names. It restarts, and what it keeps stays (logins, accounts, repos,
waiting requests, tokens, history).

  git      your git container
  mcp      the server your orchestrator talks to
  broker   your Claude account broker
  sync     the cluster's Syncthing

One that is not running is left off. For a new version build its images first (aidc rebuild).
USAGE
}

PART="" YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --yes) YES=1; shift ;;
        -*) die "unknown flag: $1" ;;
        *) [ -z "$PART" ] || die "unexpected argument: $1"; PART="$1"; shift ;;
    esac
done
aidc_is_part "$PART" || { usage >&2; exit 2; }
BACKEND=$(aidc_default_backend) || exit 2
# What it is, how it is turned on, and what the restart interrupts.
case "$PART" in
    git) WHAT="your git container" ON="aidc git start" CUTS="a push or pull request running now is reported to its session as interrupted; waiting requests are kept" ;;
    mcp) WHAT="your MCP server" ON="aidc mcp start" CUTS="your orchestrator is disconnected for a moment; queued prompts are kept" ;;
    broker) WHAT="your Claude account broker" ON="aidc claude broker start" CUTS="sessions keep the login they have while it restarts" ;;
    sync) WHAT="Syncthing" ON="aidc sync start" CUTS="syncing pauses for a moment" ;;
esac
if [ "$BACKEND" = kubernetes ]; then
    WHERE="in the cluster"
    # shellcheck source=k8s/parts.sh
    . "$AIDC_SCRIPTS/k8s/parts.sh"
else
    WHERE="on this machine"
    # shellcheck source=docker/parts.sh
    . "$AIDC_SCRIPTS/docker/parts.sh"
fi
why=$(part_has "$PART") || die "$why"
parts_require
state=$(part_state "$PART") || die "cannot tell whether ${WHAT} runs ${WHERE}: ${state}"
[ "$state" != "NOT RUNNING" ] \
    || die "${WHAT} is not running ${WHERE}, so there is nothing to upgrade: ${ON} --on ${AIDC_CONNECTION:-$([ "$BACKEND" = docker ] && echo local || echo cluster)} turns it on, on this version"
if [ "$BACKEND" = kubernetes ]; then parts_settings_ready "part:${PART}" || die "nothing was changed"; fi
if [ "$YES" != 1 ]; then
    printf 'Move %s %s onto aidc %s:\n  - it restarts: %s\nProceed? [y/N] ' "$WHAT" "$WHERE" "$AIDC_VERSION_TAG" "$CUTS" >&2
    read -r answer || answer=""
    case "$answer" in y|Y) ;; *) info "aborted"; exit 0 ;; esac
fi
part_roll "$PART" || die "${WHAT} was not upgraded (see above)"
info "${WHAT} ${WHERE} is on aidc ${AIDC_VERSION_TAG}"
