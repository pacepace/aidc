#!/usr/bin/env bash
# desc: Give a prompt to the Claude of a session that has no container.
#
# Usage: aidc send <name> <prompt>, or - for a prompt on stdin
#
# On a tmux connection this is scripts/tmux/sessions.py. A session in a container has the MCP server for it.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
case "${1:-}" in
    ""|-h|--help)
        cat <<'EOF'
aidc send <name> <prompt>     (or - to read the prompt from stdin)

Types a prompt into the Claude of a session on a tmux connection, and submits it. It goes in only when
Claude is waiting for one. Otherwise it says why, and exits with 3: try again later.

  aidc status <name>    whether Claude is working, waiting, or asking you something
  aidc logs <name>      what it answered

Sessions in a container get prompts through aidc's server: docs/guide/orchestrators.md.
EOF
        exit 0 ;;
esac
die "$1 runs in a container: prompts go to it through aidc's server (session_send, docs/guide/orchestrators.md). aidc send is for sessions on a tmux connection"
