#!/usr/bin/env bash
# probe.sh: whether this machine's Docker answers, a line (aidc connection list).
set -uo pipefail
if ! command -v docker >/dev/null 2>&1; then echo "Docker is not installed"
elif docker info >/dev/null 2>&1; then echo "answers"
else echo "does not answer: is Docker running?"; fi
