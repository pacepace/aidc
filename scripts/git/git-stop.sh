#!/usr/bin/env bash
# aidc git stop: the git container off. Its login, repos, waiting requests and history are kept;
# aidc git start brings it back.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=backend.sh
. "$AIDC_SCRIPTS/git/backend.sh"
[ $# -eq 0 ] || die "aidc git stop takes no arguments (got: $*)"
gb_require
gb_stop || die "the git container was not stopped (see above)"
info "the git container is stopped: sessions' pushes and pull requests wait until aidc git start"
