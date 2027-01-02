#!/usr/bin/env bash
# logins.sh: the logins Docker on this machine needs, and how each is (scripts/login.py reads it).
set -uo pipefail
# Asked by another of the user's machines: this one's own login to messages too, which is no connection's.
[ -z "${AIDC_HERE:-}" ] || ! command -v python3 >/dev/null 2>&1 \
    || python3 -B "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/messages.py" +login-row
command -v docker >/dev/null 2>&1 || exit 0   # no Docker, nothing to log in to
docker info >/dev/null 2>&1 || { printf 'Docker\tunknown\tdoes not answer: is it running?\n'; exit 0; }
AIDC_GIT_BACKEND=docker exec bash "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/git/logins.sh"
