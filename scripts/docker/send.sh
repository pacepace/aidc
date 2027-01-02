#!/usr/bin/env bash
# send.sh <name>: types the prompt on stdin into the session's Claude when it is free to take one (talk.py).
exec python3 -B "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/docker/talk.py" send "$@"
