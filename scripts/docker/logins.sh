#!/usr/bin/env bash
# logins.sh: the logins Docker on this machine needs, and how each is (scripts/login.py reads it).
set -uo pipefail
command -v docker >/dev/null 2>&1 || exit 0   # no Docker, nothing to log in to
docker info >/dev/null 2>&1 || { printf 'Docker\tunknown\tdoes not answer: is it running?\n'; exit 0; }
AIDC_GIT_BACKEND=docker exec bash "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/git/logins.sh"
