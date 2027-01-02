#!/usr/bin/env bash
# aidc config-loading library.
#
# Loads global config at ~/.config/aidc/config.yaml plus an optional
# per-project config at <repo>/.aidc/config.yaml. Merges them into env vars:
#
#   AIDC_PROFILE
#   AIDC_TAINT_RESPONSE
#   AIDC_TLD_TAINTS
#   AIDC_AUDIT_DIR
#   AIDC_STATE_ACTOR_TLDS       (newline-separated)
#   AIDC_BLOCKLIST_ADDITIONS    (newline-separated)
#   AIDC_NOTIFY_WEBHOOK
#
# Merge rules:
#   - Scalars: per-project overrides global, which overrides built-in defaults.
#   - Lists  : concatenate-and-dedupe (built-in + global + project).
#
# Parsing strategy:
#   - Prefer yq (`yq eval`) when available.
#   - Otherwise fall back to a minimal awk/sed parser that handles the flat
#     schema we ship (scalars + simple lists). This is intentionally narrow:
#     no anchors, no nested mappings, no flow-style. The shard says "don't
#     hand-roll a YAML parser unless absolutely necessary"; this fallback
#     exists so the CLI degrades gracefully when yq isn't installed.

# shellcheck source=yq.sh
. "$(dirname "${BASH_SOURCE[0]}")/yq.sh"

# ---- defaults ----------------------------------------------------------------

aidc_config_defaults() {
    AIDC_PROFILE="multi"
    # Default to freeze: when Squid logs a malware-list hit, pause the dev
    # container immediately. Heavier hand than notify, but the right default
    # for a sandbox -- we'd rather stop a compromised agent mid-step than
    # let it keep running while a human gets paged.
    AIDC_TAINT_RESPONSE="freeze"
    AIDC_TLD_TAINTS="false"
    AIDC_AUDIT_DIR="$(aidc_host_home)/aidc-audit"
    AIDC_STATE_ACTOR_TLDS=".ru
.cn
.by
.ir
.kp"
    AIDC_BLOCKLIST_ADDITIONS=""
    AIDC_NOTIFY_WEBHOOK=""
    AIDC_CLAUDE_MODE="yolo"       # yolo|safe|default|acceptEdits|auto|bypassPermissions|dontAsk|plan
    AIDC_CLAUDE_RESUME="true"     # auto-pass --continue to claude on launch
    AIDC_SHARE_MEMORY="true"      # mount host's ~/.claude/projects/<repo>/ into container
    AIDC_SHARE_PLUGINS="true"     # bridge host's ~/.claude/plugins/ (read-only) and enable them in-container
    AIDC_SHARE_SCRATCHPAD="true"  # mount host's /tmp/claude-<uid>/<repo>/ (scratchpad + tasks) into container
    AIDC_PORTS=""                 # declared host:container forwards (CLI-13); newline-separated
    AIDC_CONTAINER_ONLY_PATHS=""  # paths overlaid by session-scoped volumes (CLI-18); newline-separated
    AIDC_DNS_SERVERS=""           # per-session DNS override; newline-separated IPs; empty = Quad9 default
    AIDC_NETWORKS=""              # foreign docker bridges to attach (NET-13); newline-separated
    AIDC_REQUIRE_ENCRYPTION="false"  # refuse a repo whose content would be on an unencrypted disk (SEC-10)
    AIDC_EGRESS="proxied"         # proxied|direct -- internal session bridge vs NATed (NET-14)
    AIDC_EGRESS_TCP=""            # host:port TCP destinations relayed to the session (NET-15); newline-separated
}

# ---- default config template -------------------------------------------------

default_config_yaml() {
    cat <<'EOF'
# aidc config (~/.config/aidc/config.yaml or <repo>/.aidc/config.yaml).
# Per-project overrides global; list fields concatenate-and-dedupe.

profile: multi              # python | node | go | rust | multi
taint_response: freeze      # log | notify | freeze
                            #   freeze (default): docker-pause the dev container on
                            #     a malware-blocklist hit -- safest stance; agent
                            #     stops mid-step, you investigate before resuming.
                            #   notify: write taint flag + webhook; agent keeps running.
                            #   log:    write taint flag only.
tld_taints: false           # also taint on state-actor TLD hits
audit_dir: ~/aidc-audit
require_encryption: false   # true: refuse any repo whose content would be on a disk not shown to
                            # be encrypted (aidc storage check). A repo can ask for itself, in its
                            # own .aidc/config.yaml; neither file turns off what the other asks for.
storage:
  encrypted_dir: ""         # a folder inside an encrypted mount, for what aidc and Claude keep on
                            # this machine (~/crypt/aidc). aidc refuses to run while it is locked.

claude_mode: yolo           # yolo (--dangerously-skip-permissions) | safe (=default) |
                            # default|acceptEdits|auto|bypassPermissions|dontAsk|plan (--permission-mode).
                            # Non-yolo modes surface approve prompts the orchestrator answers over session_send.
claude_resume: true         # auto-pass --continue so claude picks up prior conversation
share_memory: true          # mount host's ~/.claude/projects/<encoded>/ into session
share_plugins: true         # bridge host ~/.claude/plugins (read-only) + enable them in-container
share_scratchpad: true      # bridge host /tmp/claude-<uid>/<encoded>/ so a session's scratchpad
                            # and tasks survive moving between host and container

state_actor_tlds:
  - .ru
  - .cn
  - .by
  - .ir
  - .kp

blocklist_additions: []

# Foreign docker bridge networks to attach the dev container to, so the session
# can reach another stack's services (its postgres, NATS, redis) by container
# name on any port. Same as `aidc create --network <net>`; survives restart,
# upgrade, and recreate.
#
# This WIDENS THE SANDBOX: everything on an attached network is reachable from
# the session on every port, the traffic does not pass through squid, and taint
# detection never sees it. The attachment is bidirectional. List the narrowest
# networks that do the job -- never Docker's default `bridge`.
networks: []

# TCP destinations the session may reach, host:port, without a route out: a
# database over ZeroTier, a VPN or the LAN. Each gets a relay that answers to the
# name inside the session and forwards to that one address and port, logging every
# connection to the audit dir. Resolved on this machine at create. Same as
# `aidc create --egress-tcp`. A repo's own .aidc/config.yaml cannot set this.
egress_tcp: []

notify_webhook: ""

# Only relevant if you use `aidc mcp` (the control plane for AI orchestrators).
mcp:
  bind_address: 127.0.0.1   # change to your ZeroTier / Tailscale interface IP for remote access
  port: 7878
  session_create: false     # offer the session_create tool. Creating a session reads a repo and
                            # writes Claude's per-project memory on the HOST, so turning this on
                            # mounts your home into the aidc-mcp container. Off, the tool is not
                            # offered at all.
# repo_add: []              # cluster only: GitHub repos an orchestrator may add to your disk by itself,
                            # as owner/name or owner/*. None by default: you add each (aidc repo add)
  faces: local              # local (the MCP endpoint), mesh (a 3tears mesh), or both, from one server
  mesh_nats_url: ""         # mesh: the mesh's NATS, e.g. nats://nats.mesh.example:4222
  mesh_namespace: ""        # mesh: its subject namespace (3tears when empty)
  mesh_pod_id: ""           # mesh: the tool_pods.id the mesh registered for this server (a uuid, lower case, hyphenated)
  mesh_issuer: ""           # mesh: the issuer the hub's verifier pins for that pod id
  mesh_key_file: ""         # mesh: this server's Ed25519 identity key, a PKCS#8 PEM file
  mesh_customer_id: ""      # mesh: the customer claim of its own identity (3tears-platform when empty)
  mesh_jwks_root_key: ""    # mesh: the hub's JWKS root public key the server pins (not a secret)
  state_l3_url_file: ""     # a file holding a postgresql:// DSN: the server's state on Postgres
                            # (default: a SQLite file in its state dir). The database is its alone.

# Only relevant if an orchestrator drives sessions over MCP: where session_invoke_async /
# session_send POST results back.
orchestrator:
  callback_url: ""           # base URL of the orchestrator's callback endpoint, e.g. https://orchestrator.example.com
  send_speaker: false        # add "speaker": "human"|"agent" to session_send replies. Leave off until
                             # the orchestrator records human turns instead of dropping them.
EOF
}

# ---- yq vs fallback ----------------------------------------------------------

# _aidc_has_yq (yq.sh) says which parser runs; AIDC_NO_YQ=1 forces the awk fallback.

# ---- scalar getter -----------------------------------------------------------
#
# Read a top-level scalar from a YAML file. Returns the empty string if the
# key is absent. Strips surrounding quotes and trailing comments.

_aidc_yaml_scalar() {
    local file="$1" key="$2"
    [ -f "$file" ] || { printf ''; return 0; }
    if _aidc_has_yq; then
        # yq prints 'null' for a missing key; normalize to empty. NOT `.key // ""`:
        # yq's // treats false as "missing" too, so every `something: false`
        # (tld_taints, claude_resume, share_*) was silently dropped wherever yq
        # was installed, while the awk fallback read it. Found by CI 2026-09-22.
        local v
        v=$(aidc_yq ".${key}" "$file" 2>/dev/null || printf '')
        [ "$v" = "null" ] && v=""
        printf '%s' "$v"
        return 0
    fi
    # Fallback: line-based. Look for `key: value` at column 0.
    awk -v k="$key" '
        BEGIN { FS=":" }
        /^[[:space:]]*#/ { next }
        $0 ~ "^"k"[[:space:]]*:" {
            sub("^"k"[[:space:]]*:[[:space:]]*", "", $0)
            sub("[[:space:]]*#.*$", "", $0)            # strip inline comment
            sub("^[\"'\'']", "", $0); sub("[\"'\'']$", "", $0)  # strip quotes
            sub("[[:space:]]+$", "", $0)
            print $0
            exit
        }
    ' "$file"
}

# ---- list getter -------------------------------------------------------------
#
# Read a top-level YAML list as one item per line. Supports flow `[a, b]` and
# block `- a\n- b` styles. Empty list -> empty output.

_aidc_yaml_list() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    if _aidc_has_yq; then
        # `.x[]` over a missing or null key prints nothing; the `// []` guard
        # keeps yq quiet about traversing null.
        aidc_yq ".${key} // [] | .[]" "$file" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
        return 0
    fi
    # Fallback: detect `key:` line, then either read inline [..] or following
    # `  - item` lines until a non-indented / non-list line.
    awk -v k="$key" '
        BEGIN { in_block=0 }
        /^[[:space:]]*#/ { next }
        in_block == 1 {
            if ($0 ~ /^[[:space:]]*-[[:space:]]*/) {
                v = $0
                sub(/^[[:space:]]*-[[:space:]]*/, "", v)
                sub(/[[:space:]]*#.*$/, "", v)
                sub(/^["'\'']/, "", v); sub(/["'\'']$/, "", v)
                sub(/[[:space:]]+$/, "", v)
                if (v != "") print v
                next
            } else if ($0 ~ /^[[:space:]]*$/) {
                next
            } else {
                in_block=0
            }
        }
        $0 ~ "^"k"[[:space:]]*:" {
            rest = $0
            sub("^"k"[[:space:]]*:[[:space:]]*", "", rest)
            sub(/[[:space:]]*#.*$/, "", rest)
            if (rest ~ /^\[.*\]$/) {
                sub(/^\[/, "", rest); sub(/\]$/, "", rest)
                n = split(rest, parts, ",")
                for (i=1; i<=n; i++) {
                    p = parts[i]
                    sub(/^[[:space:]]+/, "", p); sub(/[[:space:]]+$/, "", p)
                    sub(/^["'\'']/, "", p); sub(/["'\'']$/, "", p)
                    if (p != "") print p
                }
            } else if (rest == "" || rest == "[]") {
                in_block=1
            }
        }
    ' "$file"
}

# ---- list-dedupe helper ------------------------------------------------------
#
# Dedupe lines, preserving first-occurrence order. Empty lines dropped.

_aidc_dedupe_lines() {
    awk 'NF && !seen[$0]++'
}

# ---- expansion helper --------------------------------------------------------
#
# The HOME of the person this aidc belongs to. Every path this CLI hands to docker
# (mounts, audit dir, the transcript mirror) is resolved by the daemon ON THE HOST, so
# it must be a host path. aidc-mcp runs this same CLI for session_create inside its own
# container, where HOME is /root: `aidc mcp start` passes the real one as
# AIDC_HOST_HOME, and every host path is derived from this.
aidc_host_home() {
    printf '%s' "${AIDC_HOST_HOME:-$HOME}"
}

# Where THIS process must write to land in a host directory.
#
# On the host the two are the same. Inside aidc-mcp, which runs this CLI for
# session_create, a host path like /home/you/.local/state/aidc-mcp is reachable only
# through the mount it was given (/var/log/aidc-mcp), and creating the host spelling
# there just makes a container-local directory the host never sees: the session's
# compose file then binds a host path nothing created, docker makes it root-owned, and
# the mirror that must write into it (running as vscode) silently writes nothing, so no
# reply from that session is ever delivered. Prints the path to use, or nothing when
# this process cannot reach it at all — which the caller must treat as fatal.
# Sets AIDC_LOCAL_PATH (where to write) and AIDC_LOCAL_MOUNT (the mount it came
# through, "" on the host). Returns 1 when this process cannot reach the path.
# aidc_local_path is the same lookup for callers that just want the path.
aidc_resolve_local() {
    local p="${1:-}" pair host mount mounts
    mounts="${AIDC_MCP_MOUNTS:-}"
    if [ -z "$mounts" ] && [ -n "${AIDC_MCP_STATE_HOST:-}" ] && [ -n "${AIDC_HOST_HOME:-}" ]; then
        # A container started before this list existed: /aidc is a read-only mount, so a
        # CLI update lands inside a RUNNING aidc-mcp whose env predates it. Fall back to
        # the two mounts that server was given, rather than declaring every host path
        # unreachable and failing a create with a message naming the wrong cause. Only
        # inside aidc-mcp (AIDC_HOST_HOME set): on the host AIDC_MCP_STATE_HOST just moves
        # the state dir, and /var/log/aidc-mcp exists only in the container.
        mounts="${AIDC_MCP_STATE_HOST}|/var/log/aidc-mcp"
        [ -n "${AIDC_AUDIT_HOST:-}" ] && mounts="${mounts},${AIDC_AUDIT_HOST}|/var/aidc-audit"
    fi
    for pair in $(printf '%s' "$mounts" | tr ',' ' '); do
        host="${pair%%|*}"
        mount="${pair##*|}"
        if [ -z "$host" ] || [ -z "$mount" ]; then
            continue
        fi
        case "$p" in
            "$host"|"$host"/*)
                # The mount root is who this tree belongs to on the host: see
                # aidc_mkdir_host.
                AIDC_LOCAL_MOUNT="$mount"
                AIDC_LOCAL_PATH="${mount}${p#"$host"}"
                export AIDC_LOCAL_MOUNT AIDC_LOCAL_PATH
                return 0 ;;
        esac
    done
    # No mapping needed on the host. Inside aidc-mcp (AIDC_HOST_HOME set) an unmapped
    # host path is unreachable: say so rather than writing where nobody looks.
    AIDC_LOCAL_MOUNT=""
    AIDC_LOCAL_PATH="$p"
    export AIDC_LOCAL_MOUNT AIDC_LOCAL_PATH
    [ -n "${AIDC_HOST_HOME:-}" ] && return 1
    return 0
}

aidc_local_path() {
    aidc_resolve_local "${1:-}" || return 1
    printf '%s' "$AIDC_LOCAL_PATH"
}

# Create a HOST directory and set AIDC_LOCAL_PATH to the path THIS process writes to (see
# aidc_local_path). Inside aidc-mcp the process is root, so a directory it makes
# through a mount lands root-owned on the host — and the session's own processes, which
# run as the container user, then cannot write into it: the transcript mirror fails
# silently and no reply is ever delivered. So it is given the owner of the tree it was
# made in, which is what creating it on the host would have done. Sets
# AIDC_HOST_OWNER (uid:gid) when it applied one, for files written afterwards. It sets
# rather than prints both, because a command substitution would run it in a subshell
# and lose them. Returns 1 when this process cannot reach the path at all.
aidc_mkdir_host() {
    local host="${1:-}" write owner
    # Resolve in THIS shell: a command substitution would lose AIDC_LOCAL_MOUNT.
    aidc_resolve_local "$host" || return 1
    write="$AIDC_LOCAL_PATH"
    # The topmost directory this call creates: everything from there down is ours to
    # hand to the host owner, not just the leaf.
    local top="$write"
    while [ ! -e "$top" ] && [ "$(dirname "$top")" != "$top" ] \
            && [ ! -e "$(dirname "$top")" ]; do
        top=$(dirname "$top")
    done
    # Never step outside the mount this path resolved into: an operator config with a
    # `..` in it (audit_dir: ~/aidc-audit/../..) would otherwise hand the chown below a
    # tree nobody meant to touch.
    case "$(cd "$(dirname "$write")" 2>/dev/null && pwd -P || printf '%s' "$(dirname "$write")")" in
        "$AIDC_LOCAL_MOUNT"|"$AIDC_LOCAL_MOUNT"/*|"") ;;
        *) if [ -n "${AIDC_LOCAL_MOUNT:-}" ]; then
               printf '[aidc] error: refusing to create %s: it resolves outside %s\n' \
                   "$write" "$AIDC_LOCAL_MOUNT" >&2
               return 1
           fi ;;
    esac
    mkdir -p "$write" || return 1
    AIDC_HOST_OWNER=""
    if [ -n "${AIDC_HOST_HOME:-}" ] && [ -n "${AIDC_LOCAL_MOUNT:-}" ]; then
        # The mount root carries the host owner of this whole tree — not the deepest
        # existing directory, which may itself be a root-owned leftover from a create
        # that ran before this fix.
        owner=$(stat -c '%u:%g' "$AIDC_LOCAL_MOUNT" 2>/dev/null || true)
        if [ -n "$owner" ] && [ "$owner" != "$(id -u):$(id -g)" ]; then
            # Loud on failure: a directory left owned by this process is one the
            # session's own mirror cannot write, and nothing downstream would say so.
            # printf, not die/err: this library is sourced on its own by tests and by
            # callers that have not sourced common.sh, where `die` would be a
            # command-not-found that the || swallowed — exactly the silent pass this
            # check exists to prevent.
            if ! chown -R "$owner" "$top" 2>/dev/null; then
                printf '[aidc] error: could not give %s to %s: a session created here could not write its transcripts\n' \
                    "$top" "$owner" >&2
                return 1
            fi
            AIDC_HOST_OWNER="$owner"
        fi
    fi
    export AIDC_HOST_OWNER
}

# Give files written into a host dir the owner of the tree that dir belongs to. $1 is the
# HOST path; the chown runs on where this process reaches it (the mount inside aidc-mcp),
# because a mount at another path (/var/aidc-audit) has no host spelling in here. The
# owner is read for THIS path, not carried from whatever aidc_mkdir_host was called last:
# the audit dir and the state dir are different mounts and can have different owners.
aidc_fix_host_owner() {
    local path="${1:-}" owner
    [ -n "${AIDC_HOST_HOME:-}" ] || return 0
    aidc_resolve_local "$path" >/dev/null 2>&1 || return 0
    [ -n "${AIDC_LOCAL_MOUNT:-}" ] || return 0
    owner=$(stat -c '%u:%g' "$AIDC_LOCAL_MOUNT" 2>/dev/null || true)
    [ -n "$owner" ] && [ "$owner" != "$(id -u):$(id -g)" ] || return 0
    if ! chown -R "$owner" "$AIDC_LOCAL_PATH" 2>/dev/null; then
        printf '[aidc] error: could not give %s to %s; files there may be unreadable to you\n' \
            "$path" "$owner" >&2
        return 1
    fi
}

# Expand a leading ~ or $HOME so audit_dir/foo and ~/foo both resolve.

_aidc_expand_path() {
    local p="${1:-}"
    # SC2088: the quoted '~' below is a case *pattern* (a literal tilde to
    # match), not a path we want the shell to tilde-expand -- expansion is done
    # explicitly via ${HOME} in the branch body.
    # shellcheck disable=SC2088
    case "$p" in
        '~'|'~/'*) printf '%s' "$(aidc_host_home)${p#\~}" ;;
        *)         printf '%s' "$p" ;;
    esac
}

# ---- repo-config trust (SEC-09) ---------------------------------------------

# How hard a taint response bites, for "a repo may only make it stricter".
# Unknown values rank lowest, so they never count as a tightening.
_aidc_taint_rank() {
    case "$1" in
        freeze) printf '3' ;;
        notify) printf '2' ;;
        log)    printf '1' ;;
        *)      printf '0' ;;
    esac
}

# _aidc_config_value_ok <file> <key> <value>: whether the value has the form its key takes (SEC-11).
# Values are written into the compose file and the cluster's manifests, so one that carries a
# quote or a line of its own could add a mount or an object there; a session can write its repo's
# config file. Returns 1, saying which, and nothing is made. Which words a key knows is each
# create's to say.
_aidc_config_value_ok() {
    local re
    case "$2" in
        profile|claude_mode|claude_resume|taint_response|tld_taints|share_*|egress) re='^[A-Za-z]+$' ;;
        notify_webhook) re='^https?://[^[:space:][:cntrl:]"'"'"'\\`$<>]+$' ;;
        *) re='^[^[:cntrl:]"'"'"'\\`$]*$' ;;
    esac
    [[ "$3" =~ $re ]] && return 0
    printf '[aidc] error: %s: %s holds a value it cannot have (%s): correct it first\n' "$1" "$2" \
        "$(printf '%s' "$3" | LC_ALL=C tr '\000-\037\177' ' ' | cut -c1-80)" >&2
    return 1
}

# Every config key load_config reads, one row each: key|kind|class|variable.
#   kind   scalar | list | block (a nested mapping with its own loader) | own (load_config reads
#          it apart from the table)
#   class  what a workspace/repo config may do with it (SEC-09):
#          safe     applied as written: it cannot open a path out or reach the host
#          tighten  applied only when the value tightens (_aidc_repo_tightens)
#          operator never applied from there, only reported: global config and flags only
#          global   not read from a repo config at all (block keys)
# load_config reads ONLY the keys listed here, so a new key does nothing until it has
# a row, and so a class. tests/unit/test-config-sources.sh fails on any key in the
# shipped config template without one.
_aidc_config_keys() {
    cat <<'ROWS'
profile|scalar|safe|AIDC_PROFILE
claude_mode|scalar|safe|AIDC_CLAUDE_MODE
claude_resume|scalar|safe|AIDC_CLAUDE_RESUME
taint_response|scalar|tighten|AIDC_TAINT_RESPONSE
tld_taints|scalar|tighten|AIDC_TLD_TAINTS
share_memory|scalar|tighten|AIDC_SHARE_MEMORY
share_plugins|scalar|tighten|AIDC_SHARE_PLUGINS
share_scratchpad|scalar|tighten|AIDC_SHARE_SCRATCHPAD
egress|scalar|tighten|AIDC_EGRESS
require_encryption|own|tighten|
audit_dir|scalar|operator|AIDC_AUDIT_DIR
notify_webhook|scalar|operator|AIDC_NOTIFY_WEBHOOK
state_actor_tlds|list|safe|AIDC_STATE_ACTOR_TLDS
blocklist_additions|list|safe|AIDC_BLOCKLIST_ADDITIONS
container_only_paths|list|safe|AIDC_CONTAINER_ONLY_PATHS
ports|list|operator|AIDC_PORTS
dns_servers|list|operator|AIDC_DNS_SERVERS
networks|list|operator|AIDC_NETWORKS
egress_tcp|list|operator|AIDC_EGRESS_TCP
mcp|block|global|
orchestrator|block|global|
storage|block|global|
ROWS
}

# _aidc_requires_encryption <config file>: does it ask for encrypted storage? Anything it says but
# a plain false counts, a misspelt true and a file the parser cannot read included: the other way
# round, a typo would put the repo on a bare disk with nothing said.
_aidc_requires_encryption() {
    local v
    grep -E '^[[:space:]]*["'"'"']?require_encryption["'"'"']?[[:space:]]*:' "$1" >/dev/null 2>&1 || return 1
    v=$(_aidc_yaml_scalar "$1" require_encryption | tr '[:upper:]' '[:lower:]')
    [ "$v" != false ]
}

# _aidc_repo_tightens <key> <value> <current>: does a repo's value only tighten?
_aidc_repo_tightens() {
    case "$1" in
        taint_response) [ "$(_aidc_taint_rank "$2")" -ge "$(_aidc_taint_rank "$3")" ] ;;
        tld_taints)     [ "$2" = "true" ] ;;
        share_*)        [ "$2" = "false" ] ;;
        egress)         [ "$2" = "proxied" ] ;;
        *)              return 1 ;;
    esac
}

# Record a setting a workspace/repo config asked for and did not get.
_aidc_repo_request() {
    AIDC_REPO_REQUESTED="${AIDC_REPO_REQUESTED}${1}: ${2}
"
}

# The same, for each entry of a list (newline-separated $3) under key $2.
_aidc_repo_request_list() {
    local item
    while IFS= read -r item; do
        if [ -n "$item" ]; then
            _aidc_repo_request "$1" "$2: $item"
        fi
    done <<EOF_REQ
$3
EOF_REQ
    return 0
}

# ---- main entry --------------------------------------------------------------
#
# load_config [project_dir] [workspace_dir]
#
# Reads global + (if --workspace was given) workspace + (if present)
# <project_dir>/.aidc/config.yaml and sets the AIDC_* env vars. Resolution
# order is global -> workspace -> project (later wins for scalars; lists
# are aggregated-and-deduped). Idempotent: safe to call repeatedly.

load_config() {
    local project_dir="${1:-}"
    local workspace_dir="${2:-}"
    # The host's ~/.config/aidc/config.yaml, or the copy mounted into the aidc-mcp
    # container, which runs this same CLI for session_create. Without the mount the
    # MCP created every session on the defaults, ignoring the profile, taint
    # response and audit dir the host is configured with. Paths in that config are
    # host paths, which is what they must be: the container drives the host's docker.
    local global_cfg
    global_cfg=$(_aidc_global_config_file)
    local workspace_cfg=""
    local project_cfg=""
    if [ -n "$workspace_dir" ] && [ -f "${workspace_dir}/.aidc/config.yaml" ]; then
        workspace_cfg="${workspace_dir}/.aidc/config.yaml"
    fi
    if [ -n "$project_dir" ] && [ -f "${project_dir}/.aidc/config.yaml" ]; then
        # Don't double-read if workspace == project (i.e. --workspace pointed
        # at the same dir as --repo).
        if [ "$project_dir" != "$workspace_dir" ]; then
            project_cfg="${project_dir}/.aidc/config.yaml"
        fi
    fi

    # If yq isn't available we still use the awk fallback. The shard prefers
    # yq; we degrade rather than die, because the schema is flat enough that
    # the fallback covers it.
    aidc_config_defaults

    # Which files were actually read, for `aidc create` to report: a session created
    # on the defaults because no config was found looks identical otherwise.
    AIDC_CONFIG_SOURCES=""
    export AIDC_CONFIG_SOURCES
    AIDC_REPO_REQUESTED=""
    # The scalar keys a config file set (applied, not set aside), " key key ": a setting's
    # merged value alone cannot say whether anyone set it, since most have a default.
    AIDC_CONFIG_SET=" "

    local f val
    for f in "$global_cfg" "$workspace_cfg" "$project_cfg"; do
        [ -z "$f" ] && continue
        [ -f "$f" ] || continue

        AIDC_CONFIG_SOURCES="${AIDC_CONFIG_SOURCES:+${AIDC_CONFIG_SOURCES} }${f}"

        # A config file in the workspace or the repo is writable from inside the
        # session, so an agent can edit it and the next `aidc create` would read it.
        # From there (SEC-09) only settings that cannot widen the sandbox apply:
        # anything that opens a path out, mounts a host directory, moves where aidc
        # writes on the host, or softens the response to a taint is set aside in
        # AIDC_REPO_REQUESTED for `aidc create` to show, and applies only with
        # --trust-repo-config. A request that tightens (freeze over log, sharing
        # turned off, proxied egress) always applies: refusing it helps no one.
        local trusted=false
        if [ "$f" = "$global_cfg" ] || [ "${AIDC_TRUST_REPO_CONFIG:-false}" = "true" ]; then
            trusted=true
        fi

        # Apart from the table below: any file turns it on and none turns it off, trusted or not.
        if _aidc_requires_encryption "$f"; then AIDC_REQUIRE_ENCRYPTION=true; fi

        local key kind class var cur
        while IFS='|' read -r key kind class var; do
            [ -n "$key" ] || continue
            case "$kind" in
                scalar)
                    val=$(_aidc_yaml_scalar "$f" "$key")
                    [ -n "$val" ] || continue
                    _aidc_config_value_ok "$f" "$key" "$val" || return 1
                    cur="${!var}"
                    if [ "$trusted" = true ] || [ "$class" = safe ] || \
                       { [ "$class" = tighten ] && _aidc_repo_tightens "$key" "$val" "$cur"; }; then
                        if [ "$key" = audit_dir ]; then val=$(_aidc_expand_path "$val"); fi
                        printf -v "$var" '%s' "$val"
                        case "$AIDC_CONFIG_SET" in *" ${key} "*) ;; *) AIDC_CONFIG_SET="${AIDC_CONFIG_SET}${key} " ;; esac
                    else
                        _aidc_repo_request "$f" "${key}: ${val}"
                    fi
                    ;;
                list)
                    val=$(_aidc_yaml_list "$f" "$key" || true)
                    [ -n "$val" ] || continue
                    while IFS= read -r cur; do _aidc_config_value_ok "$f" "$key" "$cur" || return 1; done <<<"$val"
                    if [ "$trusted" = true ] || [ "$class" = safe ]; then
                        cur="${!var}"
                        printf -v "$var" '%s' "$(printf '%s\n%s' "$cur" "$val" | _aidc_dedupe_lines)"
                    else
                        _aidc_repo_request_list "$f" "$key" "$val"
                    fi
                    ;;
                *) : ;;   # block: a nested mapping, read from the global config by its own loader;
                          # own: read above (require_encryption)
            esac
        done <<EOF_KEYS
$(_aidc_config_keys)
EOF_KEYS
    done

    # Final dedupe pass on defaults-only paths too (idempotent under -e).
    AIDC_STATE_ACTOR_TLDS=$(printf '%s\n' "$AIDC_STATE_ACTOR_TLDS" | _aidc_dedupe_lines)
    AIDC_BLOCKLIST_ADDITIONS=$(printf '%s\n' "$AIDC_BLOCKLIST_ADDITIONS" | _aidc_dedupe_lines)
    AIDC_CONTAINER_ONLY_PATHS=$(printf '%s\n' "$AIDC_CONTAINER_ONLY_PATHS" | _aidc_dedupe_lines)
    AIDC_PORTS=$(printf '%s\n' "$AIDC_PORTS" | _aidc_dedupe_lines)
    AIDC_DNS_SERVERS=$(printf '%s\n' "$AIDC_DNS_SERVERS" | _aidc_dedupe_lines)
    AIDC_NETWORKS=$(printf '%s\n' "$AIDC_NETWORKS" | _aidc_dedupe_lines)
    AIDC_EGRESS_TCP=$(printf '%s\n' "$AIDC_EGRESS_TCP" | _aidc_dedupe_lines)

    export AIDC_PROFILE AIDC_TAINT_RESPONSE AIDC_TLD_TAINTS AIDC_AUDIT_DIR \
           AIDC_STATE_ACTOR_TLDS AIDC_BLOCKLIST_ADDITIONS AIDC_NOTIFY_WEBHOOK \
           AIDC_CLAUDE_MODE AIDC_CLAUDE_RESUME AIDC_SHARE_MEMORY \
           AIDC_SHARE_PLUGINS AIDC_SHARE_SCRATCHPAD \
           AIDC_PORTS AIDC_CONTAINER_ONLY_PATHS AIDC_DNS_SERVERS AIDC_NETWORKS \
           AIDC_REQUIRE_ENCRYPTION AIDC_EGRESS AIDC_EGRESS_TCP AIDC_REPO_REQUESTED AIDC_CONFIG_SET
}

# Emit the loaded config as YAML, for `aidc config` printing.
emit_loaded_config_yaml() {
    printf 'profile: %s\n' "$AIDC_PROFILE"
    printf 'taint_response: %s\n' "$AIDC_TAINT_RESPONSE"
    printf 'tld_taints: %s\n' "$AIDC_TLD_TAINTS"
    printf 'audit_dir: %s\n' "$AIDC_AUDIT_DIR"
    printf 'claude_mode: %s\n' "$AIDC_CLAUDE_MODE"
    printf 'claude_resume: %s\n' "$AIDC_CLAUDE_RESUME"
    printf 'share_memory: %s\n' "$AIDC_SHARE_MEMORY"
    printf 'share_plugins: %s\n' "$AIDC_SHARE_PLUGINS"
    printf 'share_scratchpad: %s\n' "$AIDC_SHARE_SCRATCHPAD"
    printf 'require_encryption: %s\n' "$AIDC_REQUIRE_ENCRYPTION"
    printf 'egress: %s\n' "$AIDC_EGRESS"
    printf 'notify_webhook: "%s"\n' "$AIDC_NOTIFY_WEBHOOK"
    printf 'state_actor_tlds:\n'
    if [ -n "$AIDC_STATE_ACTOR_TLDS" ]; then
        printf '%s\n' "$AIDC_STATE_ACTOR_TLDS" | awk 'NF { printf "  - %s\n", $0 }'
    else
        printf '  []\n'
    fi
    printf 'blocklist_additions:\n'
    if [ -n "$AIDC_BLOCKLIST_ADDITIONS" ]; then
        printf '%s\n' "$AIDC_BLOCKLIST_ADDITIONS" | awk 'NF { printf "  - %s\n", $0 }'
    else
        printf '  []\n'
    fi
    printf 'ports:\n'
    if [ -n "$AIDC_PORTS" ]; then
        printf '%s\n' "$AIDC_PORTS" | awk 'NF { printf "  - \"%s\"\n", $0 }'
    else
        printf '  []\n'
    fi
    printf 'container_only_paths:\n'
    if [ -n "$AIDC_CONTAINER_ONLY_PATHS" ]; then
        printf '%s\n' "$AIDC_CONTAINER_ONLY_PATHS" | awk 'NF { printf "  - \"%s\"\n", $0 }'
    else
        printf '  []\n'
    fi
    printf 'dns_servers:\n'
    if [ -n "$AIDC_DNS_SERVERS" ]; then
        printf '%s\n' "$AIDC_DNS_SERVERS" | awk 'NF { printf "  - %s\n", $0 }'
    else
        printf '  []  # default: Quad9 (9.9.9.9, 149.112.112.112)\n'
    fi
    printf 'networks:\n'
    if [ -n "$AIDC_NETWORKS" ]; then
        printf '%s\n' "$AIDC_NETWORKS" | awk 'NF { printf "  - %s\n", $0 }'
    else
        printf '  []\n'
    fi
    printf 'egress_tcp:\n'
    if [ -n "$AIDC_EGRESS_TCP" ]; then
        printf '%s\n' "$AIDC_EGRESS_TCP" | awk 'NF { printf "  - \"%s\"\n", $0 }'
    else
        printf '  []\n'
    fi
    if [ -n "${AIDC_REPO_REQUESTED:-}" ]; then
        printf '# Asked for by a workspace/repo config and NOT applied (SEC-09);\n'
        printf '# aidc create --trust-repo-config applies them:\n'
        printf '%s' "$AIDC_REPO_REQUESTED" | awk 'NF { printf "#   %s\n", $0 }'
    fi
}

# Tell the person creating a session what a workspace/repo config asked for and
# did not get, and how to grant it. Silent when there is nothing to say.
aidc_report_repo_requests() {
    [ -n "${AIDC_REPO_REQUESTED:-}" ] || return 0
    printf '[aidc] a workspace/repo config asked to widen the sandbox; NOT applied:\n' >&2
    printf '%s' "$AIDC_REPO_REQUESTED" | awk 'NF { printf "[aidc]   %s\n", $0 }' >&2
    printf '[aidc] that file is writable from inside a session. If you wrote it and want it,\n' >&2
    printf '[aidc] recreate with --trust-repo-config, or move the settings to your own config.\n' >&2
}

# Read a single child key of a top-level YAML mapping.
# Args: file parent-key child-key
# Echoes the value (stripped of quotes / comments / surrounding whitespace) or
# nothing if absent. Handles the flat-block schema aidc uses; not a general YAML
# parser.
_aidc_yaml_nested() {
    local file="$1" parent="$2" child="$3"
    [ -f "$file" ] || return 0
    awk -v parent="$parent" -v child="$child" '
        BEGIN { in_block=0 }
        $0 ~ "^"parent":" { in_block=1; next }
        /^[A-Za-z]/      { in_block=0 }
        in_block && $0 ~ "^[[:space:]]+"child":" {
            v=$0
            sub("^[[:space:]]+"child":[[:space:]]*", "", v)
            sub(/[[:space:]]*#.*$/, "", v)
            sub(/^["'\'']/, "", v); sub(/["'\'']$/, "", v)
            sub(/[[:space:]]+$/, "", v)
            print v
            exit
        }
    ' "$file"
}

# The global config file readable from here: the host's ~/.config/aidc, or, inside
# the aidc-mcp container (which runs `aidc create` for session_create, with HOME
# /root), the /aidc-config mount. Echoes nothing when neither exists.
# AIDC_CONFIG_FILE names the one to use instead, while a command acts as another aidc user (their
# settings, k8s/lib.sh, k8s_act_as); AIDC_CONNECTION_CONFIG the one of an added cluster
# (lib/connections.sh).
_aidc_global_config_file() {
    if [ -n "${AIDC_CONFIG_FILE:-}" ]; then printf '%s' "$AIDC_CONFIG_FILE"; return 0; fi
    if [ -n "${AIDC_CONNECTION_CONFIG:-}" ]; then printf '%s' "$AIDC_CONNECTION_CONFIG"; return 0; fi
    local host_cfg="${HOME}/.config/aidc/config.yaml"
    local mcp_cfg="${AIDC_MCP_CONFIG_MOUNT:-/aidc-config}/config.yaml"
    if [ -f "$host_cfg" ]; then
        printf '%s' "$host_cfg"
    elif [ -f "$mcp_cfg" ]; then
        printf '%s' "$mcp_cfg"
    fi
}

# aidc_storage_dir: the folder, from the user's own config only (a repo's says nothing about where
# aidc writes); nothing when it is not set.
aidc_storage_dir() {
    local cfg v=""
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] || return 0
    if _aidc_has_yq; then v=$(aidc_yq '.storage.encrypted_dir' "$cfg" 2>/dev/null) || v=""; fi
    [ "$v" != null ] || v=""
    [ -n "$v" ] || v=$(_aidc_yaml_nested "$cfg" storage encrypted_dir)
    [ -n "$v" ] || return 0
    v=$(_aidc_expand_path "$v")
    printf '%s' "${v%/}"
}

# aidc_bind <folder here> <path inside> <rw|ro>: AIDC_BIND, the docker run arguments that mount it.
# With storage.encrypted_dir set it is --mount, which fails while the folder is not there; -v would
# have Docker make it, in the clear when its disk is locked.
aidc_bind() {
    if [ -n "$(aidc_storage_dir)" ]; then
        AIDC_BIND=(--mount "type=bind,src=$1,dst=$2$([ "$3" != ro ] || printf ',readonly')")
    else
        AIDC_BIND=(-v "$1:$2:$3")
    fi
}

# aidc_git_synced_dir: the folder whose git.yaml the user's machines share (GIT-10; aidc sync setup
# makes it, aidc sync pair gives it to their Syncthing): beside the global config. Nothing while a
# command acts as another aidc user (AIDC_CONFIG_FILE): their settings are never this user's file.
aidc_git_synced_dir() {
    local cfg
    [ -z "${AIDC_CONFIG_FILE:-}" ] || return 0
    cfg=$(AIDC_CONNECTION_CONFIG="" _aidc_global_config_file)
    printf '%s/synced' "$(dirname -- "${cfg:-${HOME}/.config/aidc/config.yaml}")"
}

# aidc_git_repo_settings_file: the file git.admin_merge and git.repo_modes are read from: the synced
# one when it is there (it alone, so a repo taken off it on one machine is off on all), else the
# global config. Nothing when there is neither.
aidc_git_repo_settings_file() {
    local dir
    dir=$(aidc_git_synced_dir)
    if [ -n "$dir" ] && [ -f "${dir}/git.yaml" ]; then printf '%s/git.yaml' "$dir"; return 0; fi
    _aidc_global_config_file
}

# aidc_git_synced_notes: what a person applying the per-repo git settings should know about where
# they came from, one line each: a synced file that has not arrived, a copy Syncthing set aside, or
# settings in the global config that the synced file has replaced.
aidc_git_synced_notes() {
    local dir cfg f
    dir=$(aidc_git_synced_dir)
    [ -n "$dir" ] && [ -d "$dir" ] || return 0
    if [ ! -f "${dir}/git.yaml" ]; then
        printf 'no %s/git.yaml: the repo git settings (git.admin_merge, git.repo_modes) come from this machine'"'"'s config alone; if another of your machines has them, let Syncthing bring the file, then run this again\n' "$dir"
        return 0
    fi
    for f in "$dir"/git.sync-conflict-*.yaml; do
        [ -e "$f" ] || continue
        printf 'two machines changed the repo git settings at once: %s/git.yaml is used; compare it with %s, then delete that copy\n' "$dir" "$f"
    done
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] && _aidc_has_yq || return 0
    if [ "$(aidc_yq '((.git.admin_merge // []) | length) + ((.git.repo_modes // {}) | length)' "$cfg" 2>/dev/null)" != 0 ]; then
        printf 'git.admin_merge and git.repo_modes in %s are not read any more: %s/git.yaml has them, for all your machines (take them out of the config)\n' "$cfg" "$dir"
    fi
}

# aidc_git_settings_lost <settings in force> <settings to apply>: each repo that has an admin merge or
# a mode of its own in the first and not in the second, one line each. Both are the request holder's
# settings text. A machine whose config lacks a repo would otherwise take its setting away unsaid.
aidc_git_settings_lost() {
    local old new r
    old=$(printf '%s\n' "$1" | sed -n 's/^admin_merge=//p' | tr '[:upper:]' '[:lower:]')
    new=" $(printf '%s\n' "$2" | sed -n 's/^admin_merge=//p' | tr '[:upper:]' '[:lower:]') "
    for r in $old; do
        case "$new" in *" $r "*) ;; *) printf '%s is no longer in admin merge mode: it was, and the settings here do not list it\n' "$r" ;; esac
    done
    old=$(printf '%s\n' "$1" | sed -n 's/^repo_modes=//p' | tr '[:upper:]' '[:lower:]')
    new=" $(printf '%s\n' "$2" | sed -n 's/^repo_modes=//p' | tr '[:upper:]' '[:lower:]')"
    for r in $old; do
        case "$new" in *" ${r%:*}:"*) ;; *) printf '%s no longer has a git mode of its own (it was %s), and the settings here do not give it one\n' "${r%:*}" "${r##*:}" ;; esac
    done
}

# aidc_git_admin_merge: the repos the user put in admin merge mode (git.admin_merge, a list of
# owner/name), space-separated, or nothing. A merge there always waits for the user, and runs
# past the branch's protection when the user approves it (owner ruling 2026-12-17). Returns 1,
# saying why, for an entry that is not owner/name, or a list yq cannot read.
aidc_git_admin_merge() {
    local cfg out r
    cfg=$(aidc_git_repo_settings_file)
    [ -n "$cfg" ] || return 0
    out=$(aidc_yq '(.git.admin_merge // []) | (select(type == "!!seq") // error("not a list")) | .[]' "$cfg" 2>/dev/null) \
        || { printf 'git.admin_merge: not a list of owner/name (in %s)\n' "$cfg" >&2; return 1; }
    for r in $out; do
        [[ "$r" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || { printf 'git.admin_merge: %s is not owner/name (in %s)\n' "$r" "$cfg" >&2; return 1; }
    done
    printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//'
}

# aidc_git_mode_ok <mode>: a git mode a user or a repo can have.
aidc_git_mode_ok() { case "$1" in ask|own-branch|rules) ;; *) return 1 ;; esac; }

# aidc_mcp_repo_add_list: the repos the user's MCP server may add by itself (mcp.repo_add, a list of
# owner/name, or owner/* for every repo of an owner), lower-case, space-separated; nothing when none
# is listed. Returns 1, saying why, for a bad entry: it is never read as a wider one than was meant.
aidc_mcp_repo_add_list() {
    local cfg out r
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] || return 0
    out=$(aidc_yq '(.mcp.repo_add // []) | (select(type == "!!seq") // error("not a list")) | .[]' "$cfg" 2>/dev/null) \
        || { printf 'mcp.repo_add: not a list of owner/name\n' >&2; return 1; }
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        [[ "$r" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/([A-Za-z0-9._-]+|\*)$ ]] \
            || { printf 'mcp.repo_add: %s is not owner/name or owner/*\n' "$r" >&2; return 1; }
    done <<<"$out"
    printf '%s' "$out" | tr '[:upper:]\n' '[:lower:] ' | sed 's/ *$//'
}

# aidc_git_repo_modes: the repos given a git mode of their own (git.repo_modes, a map of owner/name
# to a mode), as "owner/name:mode", space-separated, or nothing. Returns 1, saying why, for a bad
# entry, so a typo never leaves a repo at another mode than the one meant.
aidc_git_repo_modes() {
    local cfg out r low seen=" "
    cfg=$(aidc_git_repo_settings_file)
    [ -n "$cfg" ] || return 0
    out=$(aidc_yq '(.git.repo_modes // {}) | (select(type == "!!map") // error("not a map")) | to_entries | .[] | .key + ":" + (.value | tostring)' "$cfg" 2>/dev/null) \
        || { printf 'git.repo_modes: not a map of owner/name to a mode (in %s)\n' "$cfg" >&2; return 1; }
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        [[ "${r%:*}" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || { printf 'git.repo_modes: %s is not owner/name (in %s)\n' "${r%:*}" "$cfg" >&2; return 1; }
        aidc_git_mode_ok "${r##*:}" || { printf "git.repo_modes: %s: '%s' is not ask, own-branch or rules (in %s)\n" "${r%:*}" "${r##*:}" "$cfg" >&2; return 1; }
        low=$(printf '%s' "${r%:*}" | tr '[:upper:]' '[:lower:]')
        case "$seen" in *" $low "*) printf 'git.repo_modes: %s is there twice (in %s)\n' "${r%:*}" "$cfg" >&2; return 1 ;; esac
        seen="${seen}${low} "
    done <<<"$out"
    printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//'
}

# aidc_git_orchestrator: whether an orchestrator may approve this aidc user's git requests
# (git.orchestrator_approve, K8S-31): "yes" (unset too) or "no". Returns 1, saying why, for any
# other value or a config that cannot be read, so a typo never leaves approvals on.
aidc_git_orchestrator() {
    local cfg v=""
    cfg=$(_aidc_global_config_file)
    if [ -n "$cfg" ]; then
        if _aidc_has_yq; then
            v=$(aidc_yq '.git.orchestrator_approve' "$cfg" 2>/dev/null) \
                || { printf 'git.orchestrator_approve: the config cannot be read\n' >&2; return 1; }
        else
            v=$(_aidc_yaml_nested "$cfg" git orchestrator_approve)
        fi
    fi
    case "$v" in
        ""|null|true) printf yes ;;
        false) printf no ;;
        *) printf 'git.orchestrator_approve: %s is not true or false\n' "$v" >&2; return 1 ;;
    esac
}

# aidc_claude_broker_config_json: the Claude account broker's settings from the user's config, as
# one line of JSON ({accounts: [{name, switch_at, stop_at}], switch}): claude_accounts (the order, each
# account's switch_at, default 90, and its stop_at, left out when unset) and claude_account_switch (auto, the default, or wait). Both
# backends hand the broker this (a ConfigMap in a cluster, a file in its container on Docker).
# {} when there is no config or yq cannot read it.
aidc_claude_broker_config_json() {
    local cfg json='{}'
    cfg=$(_aidc_global_config_file)
    if [ -n "$cfg" ]; then
        json=$(aidc_yq '{"accounts": ((.claude_accounts // []) | map({"name": .name, "switch_at": (.switch_at // 90), "stop_at": .stop_at})), "switch": (.claude_account_switch // "auto")} | del(.accounts[].stop_at | select(. == null))' -o=json -I=0 "$cfg" 2>/dev/null) || json='{}'
    fi
    [ -n "$json" ] || json='{}'
    printf '%s\n' "$json"
}

# aidc_claude_stop_at_check: returns 1, naming the account on stderr, when a stop_at in
# claude_accounts is not a whole number from 1 to 100: a hard limit that cannot be read must not be
# dropped without a word.
aidc_claude_stop_at_check() {
    local cfg bad
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] || return 0
    if ! _aidc_has_yq; then
        # Without yq the broker runs on its defaults (aidc_claude_broker_config_json).
        grep -E '^[^#]*stop_at["'\'']?[[:space:]]*:' "$cfg" >/dev/null || return 0
        printf 'claude_accounts sets a stop_at, and reading it needs yq (https://github.com/mikefarah/yq), which is not installed\n' >&2
        return 1
    fi
    bad=$(aidc_yq '[(.claude_accounts // [])[] | select(has("stop_at")) | select((.stop_at | tag) != "!!int" or .stop_at < 1 or .stop_at > 100) | .name] | join(", ")' "$cfg") \
        || { printf 'cannot read claude_accounts in %s\n' "$cfg" >&2; return 1; }
    [ -z "$bad" ] || { printf "claude_accounts: the stop_at of %s is not a whole number from 1 to 100 (the percentage of its week, without a %% sign)\n" "$bad" >&2; return 1; }
}

# aidc_callback_url_misplaced [file]: the top-level section, other than `orchestrator:`, that
# holds a callback_url key (a config written before the section was renamed), echoed; returns
# 1 when there is none. aidc-mcp reads only `orchestrator:` (no fallback). A key is
# `callback_url:` at the start of an indented line, with or without a space after the colon:
# the same test aidc-mcp's _callback_url_misplaced makes, and the readers of both (this file's
# _aidc_yaml_nested, aidc-mcp's _orchestrator_setting) take `callback_url:"x"` as a key too.
aidc_callback_url_misplaced() {
    local file="${1:-$(_aidc_global_config_file)}"
    [ -n "$file" ] && [ -f "$file" ] || return 1
    local section
    section=$(awk '
        /^[[:space:]]*(#|$)/ { next }
        /^[^[:space:]]/ { s = $0; sub(/[[:space:]]*(#.*)?$/, "", s)
                          if (s ~ /:$/) { sub(/:$/, "", s); sec = s } else sec = ""; next }
        sec != "" && sec != "orchestrator" && $0 ~ /^[[:space:]]+callback_url:/ { print sec; exit }
    ' "$file")
    [ -n "$section" ] || return 1
    printf '%s\n' "$section"
}

# aidc_callback_url_warning [file]: what `aidc mcp start` says, one line each, when
# callback_url sits under another section AND orchestrator.callback_url is unset, so every
# callback aidc-mcp makes would fail; nothing otherwise. With orchestrator.callback_url set,
# the other section is only a leftover: callbacks work and there is nothing to warn about.
aidc_callback_url_warning() {
    local file="${1:-$(_aidc_global_config_file)}" misplaced
    [ -n "$file" ] || return 0
    [ -z "$(_aidc_yaml_nested "$file" orchestrator callback_url)" ] || return 0
    misplaced=$(aidc_callback_url_misplaced "$file") || return 0
    printf '%s\n' \
        "callback_url is under \`${misplaced}:\` in ~/.config/aidc/config.yaml, which aidc-mcp does not read:" \
        "rename that section to \`orchestrator:\` (keys unchanged), or every callback fails with" \
        "'orchestrator.callback_url not set'"
}

mcp_load_settings() {
    # Read mcp.bind_address and mcp.port from global config into
    # AIDC_MCP_BIND_ADDRESS / AIDC_MCP_PORT (defaults 127.0.0.1 / 7878), and the faces with
    # the mesh face's settings (mcp.faces, mcp.mesh_*) into AIDC_MCP_FACES / AIDC_MCP_MESH_*.
    # Prefer yq when present, otherwise use the nested-aware awk parser.
    local cfg
    cfg=$(_aidc_global_config_file)
    AIDC_MCP_BIND_ADDRESS="127.0.0.1"
    AIDC_MCP_PORT="7878"
    AIDC_MCP_SESSION_CREATE="false"
    AIDC_MCP_FACES="local"
    AIDC_MCP_MESH_NATS_URL="" AIDC_MCP_MESH_NAMESPACE="" AIDC_MCP_MESH_POD_ID=""
    AIDC_MCP_MESH_ISSUER="" AIDC_MCP_MESH_KEY_FILE="" AIDC_MCP_MESH_CUSTOMER_ID=""
    AIDC_MCP_MESH_JWKS_ROOT_KEY="" AIDC_MCP_STATE_L3_URL_FILE=""
    export AIDC_MCP_MESH_JWKS_ROOT_KEY AIDC_MCP_STATE_L3_URL_FILE
    export AIDC_MCP_BIND_ADDRESS AIDC_MCP_PORT AIDC_MCP_SESSION_CREATE AIDC_MCP_FACES \
        AIDC_MCP_MESH_NATS_URL AIDC_MCP_MESH_NAMESPACE AIDC_MCP_MESH_POD_ID \
        AIDC_MCP_MESH_ISSUER AIDC_MCP_MESH_KEY_FILE AIDC_MCP_MESH_CUSTOMER_ID
    # These three may be said in the environment too, for this start.
    AIDC_MCP_ALLOWED_SESSIONS="${AIDC_MCP_ALLOWED_SESSIONS:-}" AIDC_MCP_OTEL_ENDPOINT="${AIDC_MCP_OTEL_ENDPOINT:-}"
    AIDC_MCP_METRICS="${AIDC_MCP_METRICS:-}"
    export AIDC_MCP_ALLOWED_SESSIONS AIDC_MCP_OTEL_ENDPOINT AIDC_MCP_METRICS
    [ -n "$cfg" ] || return 0

    local b="" p="" c=""
    if _aidc_has_yq; then
        # Not `// ""`: yq's // treats false as missing (see _aidc_yaml_scalar).
        b=$(aidc_yq '.mcp.bind_address' "$cfg" 2>/dev/null || printf '')
        p=$(aidc_yq '.mcp.port' "$cfg" 2>/dev/null || printf '')
        c=$(aidc_yq '.mcp.session_create' "$cfg" 2>/dev/null || printf '')
        [ "$b" = "null" ] && b=""
        [ "$p" = "null" ] && p=""
        [ "$c" = "null" ] && c=""
    else
        # Only without yq: this one takes the key at any depth under mcp:, a line of a multi-line
        # text included, so it must not answer for a key yq says is not there.
        b=$(_aidc_yaml_nested "$cfg" "mcp" "bind_address")
        p=$(_aidc_yaml_nested "$cfg" "mcp" "port")
        c=$(_aidc_yaml_nested "$cfg" "mcp" "session_create")
    fi
    [ -n "$b" ] && AIDC_MCP_BIND_ADDRESS="$b"
    [ -n "$p" ] && AIDC_MCP_PORT="$p"
    [ "$c" = "true" ] && AIDC_MCP_SESSION_CREATE="true"
    local key var v
    for key in faces mesh_nats_url mesh_namespace mesh_pod_id mesh_issuer mesh_key_file \
            mesh_customer_id mesh_jwks_root_key state_l3_url_file; do
        v=""
        if _aidc_has_yq; then
            v=$(aidc_yq ".mcp.${key}" "$cfg" 2>/dev/null || printf '')
            [ "$v" = "null" ] && v=""
        else
            v=$(_aidc_yaml_nested "$cfg" "mcp" "$key")
        fi
        [ -n "$v" ] || continue
        # Another user's settings are written by others: they never name a file read here (CLI-32).
        # Only while theirs is the config read: on Docker it is this machine's own, whoever is kept.
        case "${AIDC_ACT_AS:+${AIDC_CONFIG_FILE:+acting}}/${key}" in acting/*_file) continue ;; esac
        var="AIDC_MCP_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
        printf -v "$var" '%s' "$v"
    done
    for key in allowed_sessions otel_endpoint metrics; do
        var="AIDC_MCP_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
        [ -z "${!var}" ] || continue
        if _aidc_has_yq; then v=$(aidc_yq ".mcp.${key}" "$cfg" 2>/dev/null || printf ''); [ "$v" != null ] || v=""
        else v=$(_aidc_yaml_nested "$cfg" mcp "$key"); fi
        # A list, one a line or in brackets, as well as names with commas.
        v=$(printf '%s\n' "$v" | sed 's/^- *//' | tr -d '[]"'"'" | tr '\n' ',')
        printf -v "$var" '%s' "${v%,}"
    done
    [ -z "$AIDC_MCP_MESH_KEY_FILE" ] || AIDC_MCP_MESH_KEY_FILE=$(_aidc_expand_path "$AIDC_MCP_MESH_KEY_FILE")
    [ -z "$AIDC_MCP_STATE_L3_URL_FILE" ] \
        || AIDC_MCP_STATE_L3_URL_FILE=$(_aidc_expand_path "$AIDC_MCP_STATE_L3_URL_FILE")
    export AIDC_MCP_BIND_ADDRESS AIDC_MCP_PORT AIDC_MCP_SESSION_CREATE AIDC_MCP_FACES \
        AIDC_MCP_MESH_NATS_URL AIDC_MCP_MESH_NAMESPACE AIDC_MCP_MESH_POD_ID \
        AIDC_MCP_MESH_ISSUER AIDC_MCP_MESH_KEY_FILE AIDC_MCP_MESH_CUSTOMER_ID \
        AIDC_MCP_MESH_JWKS_ROOT_KEY AIDC_MCP_STATE_L3_URL_FILE
}

# mcp_plain_settings_check: whether mcp.allowed_sessions, mcp.otel_endpoint and mcp.metrics are what they
# should be (they go into the server's environment as they are). Says why not, and returns 1.
mcp_plain_settings_check() {
    local LC_ALL=C
    case "${AIDC_MCP_ALLOWED_SESSIONS:-}" in *[!a-z0-9@,\ -]*) printf '[aidc] error: mcp.allowed_sessions is a list of session names (one on another connection: demo@mac)\n' >&2; return 1 ;; esac
    case "${AIDC_MCP_OTEL_ENDPOINT:-}" in ""|http://*|https://*) ;; *) printf '[aidc] error: mcp.otel_endpoint is the http:// or https:// address of a collector\n' >&2; return 1 ;; esac
    case "${AIDC_MCP_OTEL_ENDPOINT:-}" in *[!A-Za-z0-9:/._~?=\&%-]*) printf '[aidc] error: mcp.otel_endpoint has a character an address cannot have\n' >&2; return 1 ;; esac
    case "${AIDC_MCP_METRICS:-}" in ""|true|false) ;; *) printf '[aidc] error: mcp.metrics is true or false\n' >&2; return 1 ;; esac
}

# mcp_limit_kept <running server's allowed sessions>: refuses a start that would lift the limit a running
# server has, when this machine says nothing of one.
mcp_limit_kept() {
    [ -n "$1" ] && [ -z "${AIDC_MCP_ALLOWED_SESSIONS:-}" ] || return 0
    printf '[aidc] error: the running server serves only these sessions: %s. This start would serve every one. Keep the limit with mcp.allowed_sessions in ~/.config/aidc/config.yaml, or lift it: aidc mcp stop, then start\n' "$1" >&2
    return 1
}

# mcp_mesh_on: whether mcp.faces (after mcp_load_settings) includes the mesh face. Unloaded, the
# faces are the default, local alone (a manifest rendered without the settings, as a test does).
mcp_mesh_on() {
    case "${AIDC_MCP_FACES:-local}" in mesh|both) return 0 ;; esac
    return 1
}

# mcp_state_l3_check: whether the state store's Postgres (mcp.state_l3_url_file, after
# mcp_load_settings) can be used: none named, or a readable file whose first line is a
# postgresql:// DSN. Never prints the DSN: it holds a password. Says why on stderr and returns 1,
# so `aidc mcp start` refuses before it changes anything.
mcp_state_l3_check() {
    local dsn
    [ -n "$AIDC_MCP_STATE_L3_URL_FILE" ] || return 0
    dsn=$(head -n1 "$AIDC_MCP_STATE_L3_URL_FILE" 2>/dev/null) || dsn=""
    case "$dsn" in
        postgresql://?*|postgres://?*) return 0 ;;
    esac
    printf '[aidc] error: mcp.state_l3_url_file %s: expected a readable file whose first line is a postgresql:// DSN\n' \
        "$AIDC_MCP_STATE_L3_URL_FILE" >&2
    return 1
}

# mcp_faces_check: whether the faces (mcp_load_settings) can be served: mcp.faces is local, mesh
# or both, and the mesh face, when on, has its NATS URL, pod id, issuer and a readable key file.
# Says each problem on stderr and returns 1, so `aidc mcp start` refuses before it changes
# anything rather than starting a server that refuses to start.
mcp_faces_check() {
    local bad=0
    case "$AIDC_MCP_FACES" in
        local|mesh|both) ;;
        *) printf '[aidc] error: mcp.faces %s: expected local, mesh or both\n' "$AIDC_MCP_FACES" >&2
           return 1 ;;
    esac
    mcp_mesh_on || return 0
    case "$AIDC_MCP_MESH_NATS_URL" in
        nats://?*|tls://?*) ;;
        *) printf '[aidc] error: mcp.mesh_nats_url %s: expected nats://<host>:<port> (or tls://)\n' \
               "${AIDC_MCP_MESH_NATS_URL:-(not set)}" >&2; bad=1 ;;
    esac
    if [ -z "$AIDC_MCP_MESH_POD_ID" ]; then
        printf '[aidc] error: mcp.mesh_pod_id is not set: the tool pod id the mesh registered for this server\n' >&2; bad=1
    elif ! printf '%s' "$AIDC_MCP_MESH_POD_ID" | grep -xE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' >/dev/null; then
        # the server refuses any other spelling at start (mesh.py, the identity's kid and the
        # subject name it); refused here first, so a cluster server is never left restarting
        printf '[aidc] error: mcp.mesh_pod_id is not a uuid in lower case with hyphens: %s\n' "$AIDC_MCP_MESH_POD_ID" >&2; bad=1
    fi
    [ -n "$AIDC_MCP_MESH_ISSUER" ] \
        || { printf '[aidc] error: mcp.mesh_issuer is not set: the issuer the hub verifies this server'"'"'s identity with\n' >&2; bad=1; }
    if [ -z "$AIDC_MCP_MESH_KEY_FILE" ] || [ ! -r "$AIDC_MCP_MESH_KEY_FILE" ]; then
        printf '[aidc] error: mcp.mesh_key_file %s: this server'"'"'s Ed25519 identity key (PKCS#8 PEM) cannot be read\n' \
            "${AIDC_MCP_MESH_KEY_FILE:-(not set)}" >&2
        bad=1
    fi
    [ "$bad" = 0 ]
}

# mcp_faces_env: the server's environment for its faces, one NAME=value a line: AIDC_MCP_FACES,
# and with the mesh face on, its settings, the key at /aidc-mesh/identity-key.pem in the
# server (both backends mount it there), and the hub's JWKS root key under the name 3tears
# reads it by (THREETEARS_HUB_JWKS_ROOT_PUBLIC_KEY: the server verifies the hub's signed JWKS
# with it).
MCP_MESH_KEY_IN_SERVER=/aidc-mesh/identity-key.pem
# and the file holding the state store's Postgres DSN, when mcp.state_l3_url_file names one
MCP_STATE_L3_IN_SERVER=/aidc-state-l3/url
mcp_faces_env() {
    printf 'AIDC_MCP_FACES=%s\n' "${AIDC_MCP_FACES:-local}"
    [ -z "${AIDC_MCP_ALLOWED_SESSIONS:-}" ] || printf 'AIDC_MCP_ALLOWED_SESSIONS=%s\n' "$AIDC_MCP_ALLOWED_SESSIONS"
    [ -z "${AIDC_MCP_OTEL_ENDPOINT:-}" ] || printf 'AIDC_MCP_OTEL_ENDPOINT=%s\n' "$AIDC_MCP_OTEL_ENDPOINT"
    [ -z "${AIDC_MCP_METRICS:-}" ] || printf 'AIDC_MCP_METRICS=%s\n' "$AIDC_MCP_METRICS"
    [ -z "${AIDC_MCP_STATE_L3_URL_FILE:-}" ] || printf 'AIDC_MCP_STATE_L3_URL_FILE=%s\n' "$MCP_STATE_L3_IN_SERVER"
    mcp_mesh_on || return 0
    printf 'AIDC_MCP_MESH_NATS_URL=%s\n' "$AIDC_MCP_MESH_NATS_URL"
    printf 'AIDC_MCP_MESH_NAMESPACE=%s\n' "${AIDC_MCP_MESH_NAMESPACE:-3tears}"
    printf 'AIDC_MCP_MESH_POD_ID=%s\n' "$AIDC_MCP_MESH_POD_ID"
    printf 'AIDC_MCP_MESH_ISSUER=%s\n' "$AIDC_MCP_MESH_ISSUER"
    printf 'AIDC_MCP_MESH_KEY_FILE=%s\n' "$MCP_MESH_KEY_IN_SERVER"
    [ -z "$AIDC_MCP_MESH_CUSTOMER_ID" ] || printf 'AIDC_MCP_MESH_CUSTOMER_ID=%s\n' "$AIDC_MCP_MESH_CUSTOMER_ID"
    [ -z "$AIDC_MCP_MESH_JWKS_ROOT_KEY" ] \
        || printf 'THREETEARS_HUB_JWKS_ROOT_PUBLIC_KEY=%s\n' "$AIDC_MCP_MESH_JWKS_ROOT_KEY"
}

# mcp_status_jq: the jq program `aidc mcp status` reads the server's /status with (in the
# server's own container, which has jq): its faces, and with the mesh face on, whether it is
# connected and registered, its tools, its failed audit publishes and its deliveries.
mcp_status_jq() {
    cat <<'EOF_MCP_STATUS_JQ'
"  faces:       \(.faces)",
(if .mesh then
  "  mesh:        \(if .mesh.ready then "registered" elif .mesh.connected then "connected, not registered yet" else "not connected" end) (pod \(.mesh.pod_id), \(.mesh.nats_url), namespace \(.mesh.namespace))",
  "  mesh tools:  \(.mesh.tools)\(if (.mesh.refused_tools | length) > 0 then ", refused by the registry: " + ([.mesh.refused_tools[] | "\(.name) (\(.code))"] | join(", ")) else "" end)",
  "  mesh audit:  \(.mesh.audit_publish_failures) failed publish(es) since the server started",
  "  deliveries:  \(.mesh.delivery_subject): \(.mesh.deliveries.published // 0) published, \(.mesh.deliveries.failed_attempts // 0) failed attempt(s), \(.mesh.deliveries.dead_lettered // 0) dead-lettered",
  (if .mesh.jwks_root_pinned == false then "  mesh jwks:   no hub JWKS root key pinned (mcp.mesh_jwks_root_key)" else empty end),
  (if (.mesh.last_error // "") != "" then "  mesh error:  \(.mesh.last_error)" else empty end)
else empty end)
EOF_MCP_STATUS_JQ
}

# mcp_status_script: the shell the server's container runs for `aidc mcp status`: its /status,
# with its own token, through jq (mcp_status_jq is $1). curl's answer is read first: a curl that
# fails (the server not listening yet, an image without /status, a refused token) fails the
# script, so the caller says the server did not answer, never a blank line from jq.
# shellcheck disable=SC2016,SC2034  # expanded in the server's container; read by cmd-mcp.sh and k8s/mcp.sh
MCP_STATUS_SCRIPT='said=$(curl -fsS --max-time 5 -H "Authorization: Bearer $(cat "${AIDC_MCP_TOKEN_FILE:-/aidc-config/mcp-token}")" "http://127.0.0.1:${AIDC_MCP_PORT:-7878}/status") && [ -n "$said" ] || exit 1; printf "%s\n" "$said" | jq -r "$1"'

# The host directories aidc-mcp is given, as `<host>|<mount>` pairs, one per line.
#
# ONE list with two consumers, because they were written twice and drifted: the
# `docker run -v` flags in `aidc mcp start`, and the table aidc_resolve_local uses to
# decide which host paths the CLI can reach from inside that container. When the home
# mount arrived in the first and not the second, the operator opted into sharing Claude's
# per-project memory and got "memory: NOT shared" anyway. `aidc mcp start` passes this
# list to the container as AIDC_MCP_MOUNTS, and aidc_resolve_local reads only that.
aidc_mcp_mount_pairs() {
    local enc
    printf '%s|/var/log/aidc-mcp\n' "${AIDC_MCP_STATE_DIR:-$(aidc_host_home)/.local/state/aidc-mcp}"
    printf '%s|/var/aidc-audit\n' "${AIDC_AUDIT_DIR:-$(aidc_host_home)/aidc-audit}"
    # The operator's home, at the same path it has on the host, so a repo and Claude's
    # per-project memory are reachable. Only with mcp.session_create (see below).
    if [ "${AIDC_MCP_SESSION_CREATE:-}" = "true" ]; then
        printf '%s|%s\n' "$(aidc_host_home)" "$(aidc_host_home)"
        enc=$(aidc_storage_dir)   # a folder outside the home holds what is linked from inside it
        case "$enc" in ""|"$(aidc_host_home)"/*) ;; *) printf '%s|%s\n' "$enc" "$enc" ;; esac
    fi
}

# The `-v host:mount:rw` flags for the pairs above, one per line — the same list
# aidc_resolve_local is given, so a mount cannot be granted without being reachable.
mcp_mount_args() {
    local pair
    aidc_mcp_mount_pairs | while IFS= read -r pair; do
        [ -n "$pair" ] || continue
        aidc_bind "${pair%%|*}" "${pair##*|}" rw
        printf '%s\n' "${AIDC_BIND[@]}"
    done
}

# The extra `docker run` arguments `aidc mcp start` needs when mcp.session_create is on.
#
# Creating a session means reading a repo and writing Claude's per-project memory on the
# HOST, so the server needs the operator's home at the same path it has on the host.
# That is a real widening — the container can then read and write everything under it —
# so it is opt-in, and with it off the MCP does not offer session_create at all rather
# than offering one that cannot work. (The container already has the docker socket,
# which is root-equivalent on the host, so this grants no power it lacked; it makes the
# paths line up.) Prints nothing when the setting is off.
# The home mount itself comes from mcp_mount_args, like every other; this adds only the
# env that makes the tool exist.
mcp_session_create_args() {
    [ "${AIDC_MCP_SESSION_CREATE:-}" = "true" ] || return 0
    printf -- '-e\nAIDC_MCP_SESSION_CREATE=true\n'
}

# AIDC_MCP_MOUNTS for the container: the same pairs, comma-separated.
mcp_mounts_env() {
    aidc_mcp_mount_pairs | paste -sd, -
}

# aidc_mcp_deny_target: "addr:port" of the aidc-mcp server that sessions must not
# reach (MCP-12), for the session's squid. The running aidc-mcp container's
# published binding is what is actually listening, so it wins; without one, the
# configured bind address and port (what `aidc mcp start` would use). The same
# answer holds on the host and inside the aidc-mcp container, which reaches the
# host docker daemon through its socket.
aidc_mcp_deny_target() {
    local bound
    bound=$(docker inspect aidc-mcp \
        --format '{{range $p, $conf := .HostConfig.PortBindings}}{{range $conf}}{{.HostIp}}:{{.HostPort}}{{"\n"}}{{end}}{{end}}' \
        2>/dev/null | awk 'NF { print; exit }') || bound=""
    case "$bound" in
        :*) bound="0.0.0.0${bound}" ;;   # empty HostIp: published on every interface
    esac
    if [ -n "$bound" ]; then
        printf '%s' "$bound"
        return 0
    fi
    mcp_load_settings
    printf '%s:%s' "$AIDC_MCP_BIND_ADDRESS" "$AIDC_MCP_PORT"
}
