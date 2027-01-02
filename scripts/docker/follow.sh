#!/usr/bin/env bash
# follow.sh <name>: everything aidc's server on another machine wants to know of a session on this
# machine's Docker, in one answer (talk.py); on stdin, what it has already.
exec python3 -B "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/docker/talk.py" follow "$@"
