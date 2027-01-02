#!/usr/bin/env bash
# desc: Create and start a new aidc session (proxy stack + dev container).
#
# Usage: aidc create <name> [--profile P] [--repo PATH]
#
# Steps:
#   1. Validate name; fail if session already exists.
#   2. Resolve repo path; load merged config; apply CLI overrides.
#   3. Create audit dir, write config snapshot + meta.json.
#   4. Build any missing aidc/* images (squid, refresher, policy, audit,
#      dev-base) -- best-effort; if a tag already exists locally we skip.
#   5. Render the compose template into /tmp.
#   6. `docker compose up -d` the stack.
#   7. Wait for Squid healthy.
#   8. Print a session summary.

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_ROOT:?AIDC_ROOT not set}"

# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=lib/claude-state.sh
. "$AIDC_SCRIPTS/lib/claude-state.sh"
# shellcheck source=lib/claude-sync.sh
. "$AIDC_SCRIPTS/lib/claude-sync.sh"
# shellcheck source=lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"
# shellcheck source=docker/lib.sh
. "$AIDC_SCRIPTS/docker/lib.sh"
# The container's Claude-state helpers, for the one rule both sides must agree on:
# the project-dir name (aidc_claude_project_name).
# shellcheck source=../.devcontainer/claude-state-install.sh
. "$AIDC_ROOT/.devcontainer/claude-state-install.sh"
# shellcheck source=lib/network.sh
. "$AIDC_SCRIPTS/lib/network.sh"
# shellcheck source=lib/egress.sh
. "$AIDC_SCRIPTS/lib/egress.sh"
# shellcheck source=lib/quantity.sh
. "$AIDC_SCRIPTS/lib/quantity.sh"
# shellcheck source=lib/messages.sh
. "$AIDC_SCRIPTS/lib/messages.sh"
# shellcheck source=lib/git-identity.sh
. "$AIDC_SCRIPTS/lib/git-identity.sh"

trap 'err "command failed at line $LINENO (exit=$?)"' ERR

# ---- arg parsing -------------------------------------------------------------

NAME=""
PROFILE_OVERRIDE=""
REPO_ARG=""
WORKSPACE_ARG=""
RESUME_OVERRIDE=""   # "", "true", or "false" — empty means defer to config
CONVERSATION_ARG=""  # --conversation <id|latest>: the conversation the session takes up first
GIT_NAME_ARG="" GIT_EMAIL_ARG=""   # --git-name, --git-email: whom the session commits as
PORT_FLAGS=()         # repeatable --port N or --port H:C (CLI-13)
DNS_FLAGS=()          # repeatable --dns <ip>; overrides Quad9 + config dns_servers
NETWORK_FLAGS=()      # repeatable --network <net>; merges with config networks: (NET-13)
EGRESS_OVERRIDE=""    # "", "proxied", or "direct" -- empty defers to config (NET-14)
EGRESS_TCP_FLAGS=()   # repeatable --egress-tcp host:port; merges with config egress_tcp: (NET-15)
AIDC_TRUST_REPO_CONFIG=false  # --trust-repo-config: apply a repo's sandbox-widening settings (SEC-09)
# Size and GPU, with the kubernetes backend's meaning (scripts/k8s/session-create.sh): empty
# means Docker's own default (no reservation, no limit), as before these flags.
CPU="" MEMORY="" CPU_LIMIT="" MEMORY_LIMIT="" GPU=0
# need_value <flag> <value>: a flag's value, not missing and not the next flag.
need_value() { case "${2:-}" in ""|-*) die "$1 needs a value" ;; esac; }

while [ $# -gt 0 ]; do
    case "$1" in
        --profile)
            [ $# -ge 2 ] || die "--profile requires a value"
            PROFILE_OVERRIDE="$2"; shift 2 ;;
        --profile=*) PROFILE_OVERRIDE="${1#--profile=}"; shift ;;
        --repo)
            [ $# -ge 2 ] || die "--repo requires a value"
            REPO_ARG="$2"; shift 2 ;;
        --repo=*) REPO_ARG="${1#--repo=}"; shift ;;
        --workspace)
            [ $# -ge 2 ] || die "--workspace requires a value"
            WORKSPACE_ARG="$2"; shift 2 ;;
        --workspace=*) WORKSPACE_ARG="${1#--workspace=}"; shift ;;
        --resume)    RESUME_OVERRIDE="true";  shift ;;
        --no-resume) RESUME_OVERRIDE="false"; shift ;;
        --conversation) need_value "$1" "${2:-}"; CONVERSATION_ARG="$2"; shift 2 ;;
        --conversation=*) CONVERSATION_ARG="${1#--conversation=}"; need_value --conversation "$CONVERSATION_ARG"; shift ;;
        --port)
            [ $# -ge 2 ] || die "--port requires a value"
            PORT_FLAGS+=("$2"); shift 2 ;;
        --port=*) PORT_FLAGS+=("${1#--port=}"); shift ;;
        --dns)
            [ $# -ge 2 ] || die "--dns requires a value"
            DNS_FLAGS+=("$2"); shift 2 ;;
        --dns=*) DNS_FLAGS+=("${1#--dns=}"); shift ;;
        --network)
            [ $# -ge 2 ] || die "--network requires a value"
            NETWORK_FLAGS+=("$2"); shift 2 ;;
        --network=*) NETWORK_FLAGS+=("${1#--network=}"); shift ;;
        --egress)
            [ $# -ge 2 ] || die "--egress requires a value (proxied|direct)"
            EGRESS_OVERRIDE="$2"; shift 2 ;;
        --egress=*) EGRESS_OVERRIDE="${1#--egress=}"; shift ;;
        --egress-tcp)
            [ $# -ge 2 ] || die "--egress-tcp requires a value (host:port)"
            EGRESS_TCP_FLAGS+=("$2"); shift 2 ;;
        --egress-tcp=*) EGRESS_TCP_FLAGS+=("${1#--egress-tcp=}"); shift ;;
        --git-name) need_value "$1" "${2:-}"; GIT_NAME_ARG="$2"; shift 2 ;;
        --git-name=*) GIT_NAME_ARG="${1#*=}"; need_value --git-name "$GIT_NAME_ARG"; shift ;;
        --git-email) need_value "$1" "${2:-}"; GIT_EMAIL_ARG="$2"; shift 2 ;;
        --git-email=*) GIT_EMAIL_ARG="${1#*=}"; need_value --git-email "$GIT_EMAIL_ARG"; shift ;;
        --trust-repo-config) AIDC_TRUST_REPO_CONFIG=true; shift ;;
        --cpu|--memory|--cpu-limit|--memory-limit)
            need_value "$1" "${2:-}"
            case "$1" in --cpu) CPU="$2" ;; --memory) MEMORY="$2" ;; --cpu-limit) CPU_LIMIT="$2" ;; --memory-limit) MEMORY_LIMIT="$2" ;; esac
            shift 2 ;;
        --cpu=*) CPU="${1#*=}"; shift ;;
        --memory=*) MEMORY="${1#*=}"; shift ;;
        --cpu-limit=*) CPU_LIMIT="${1#*=}"; shift ;;
        --memory-limit=*) MEMORY_LIMIT="${1#*=}"; shift ;;
        --gpu) GPU=1; shift ;;
        -h|--help)
            cat <<'EOF'
aidc create <name> [--profile P] [--repo PATH] [--workspace PATH] [--resume|--no-resume] [--port H:C ...]
                   [--conversation ID|latest]
                   [--cpu N] [--memory Q] [--cpu-limit N] [--memory-limit Q] [--gpu]

  --profile     python | node | go | rust | multi  (default: multi)
  --repo        repo to launch Claude in (becomes container's working_dir)
  --workspace   parent dir mounted into the container so sibling repos are
                visible; --repo MUST be a subdirectory of --workspace.
                If omitted, only the repo is mounted.
  --resume      pass --continue to claude on launch (resume prior conversation)
  --no-resume   start claude fresh, ignore any prior conversation
                (both override `claude_resume` from config.yaml for this session)
  --conversation  carry on in this conversation of the repo: its id, or `latest` for
                this machine's newest. Exit Claude there first: one left open is
                refused only where aidc sync's hooks are set up.
  --git-name, --git-email  whom the session commits as (both, or neither: this
                machine's git config user.name and user.email).
  --port        publish a host port to the dev container. Repeatable.
                Accepts H:C (host:container) or N (shorthand for N:N).
                Merges with `ports:` list from .aidc/config.yaml (CLI wins
                on same host port).
  --dns         DNS server IP for this session. Repeatable; order matters.
                OVERRIDES the Quad9 default and any dns_servers config list
                (no merging -- resolver order must be deterministic).
                Applies to BOTH the dev container's direct lookups AND
                squid's resolution of proxied traffic.
                Example: --dns 10.0.0.1 --dns 9.9.9.9
  --network     attach the dev container to an existing docker bridge network
                so the session can reach another stack's services by container
                name, on any port. Repeatable. Merges with the `networks:`
                config list. Survives restart, upgrade, and recreate.
                Example: --network webapp_default

                This WIDENS THE SANDBOX. Traffic to an attached network does
                not pass through squid and is invisible to taint detection,
                and the attachment is bidirectional. Attach the narrowest
                network that does the job. For a temporary attachment to a
                session that is already running, use 'aidc network <s> add'.
  --egress      proxied (default) | direct
                proxied: the session bridge is a Docker `internal` network, so
                  there is NO route to the internet except through squid. This
                  is real enforcement -- not a firewall rule the container could
                  flush, but the absence of a path.
                direct: the pre-v1.3.0 NATed bridge. The proxy still works and
                  is still the default for HTTP, but nothing STOPS a process
                  from going around it. Use only when the session genuinely
                  needs direct reachability an attached --network can't give it
                  (overlay networks like ZeroTier/Tailscale, direct DNS).
  --egress-tcp  let the session reach one TCP destination the host can reach
                (a database over ZeroTier, a VPN, the LAN) without a route out.
                host:port. Repeatable. Merges with the `egress_tcp:` list in
                your config. The session connects to the same host:port it
                would outside; a relay forwards to that one address and port
                and logs every connection to the audit dir. The name is
                resolved on this machine now; if its address changes,
                recreate the session.
                Example: --egress-tcp db.internal.example:5432
  --trust-repo-config
                apply the settings in the workspace's or repo's .aidc/config.yaml
                that widen the sandbox (egress, networks, ports, egress_tcp,
                dns_servers, audit_dir, notify_webhook, share_*, a softer
                taint_response). Without it they are listed and ignored: that
                file is writable from inside the session it configures.
  --cpu, --memory
                what the dev container is reserved (as on the kubernetes
                backend: CPU as 2, 1.5 or 500m; memory as 8Gi or 512Mi).
                The CPU request is the session's CPU weight (cpu_shares: 2 CPUs
                is twice the default 1024), its share when CPUs are contended,
                which is what a request guarantees on the cluster; Docker keeps
                no CPU reservation outside swarm. The memory request is a
                compose reservation, a soft limit Docker enforces under memory
                pressure.
  --cpu-limit, --memory-limit
                the most the dev container may use (compose limits). A
                request above its limit is refused. Without these flags the
                session has no reservation and no limit, as before.
  --gpu         one NVIDIA GPU (a compose device request). The Docker host
                needs the NVIDIA Container Toolkit: without it the session's
                start fails with "could not select device driver".
EOF
            exit 0 ;;
        --*) die "unknown flag: $1" ;;
        *)
            if [ -z "$NAME" ]; then
                NAME="$1"; shift
            else
                die "unexpected positional argument: $1"
            fi ;;
    esac
done

validate_session_name "$NAME"
aidc_git_identity "$GIT_NAME_ARG" "$GIT_EMAIL_ARG"
# The names of aidc's own parts, on both backends: the git agent's container would collide, and
# `aidc upgrade <name>` means the part.
! aidc_is_git_session "$NAME" || die "'${AIDC_GIT_SESSION}' is the name of your git agent (aidc git start); choose another session name"
! aidc_is_part "$NAME" || die "'${NAME}' is reserved: aidc upgrade ${NAME} means aidc's own ${NAME}; choose another session name"

# ---- size and GPU ------------------------------------------------------------
#
# The kubernetes backend's flags with its meaning (scripts/k8s/session-create.sh), on the dev
# service: a CPU request is its cpu_shares weight (1024 a CPU; Docker honours no CPU reservation
# outside swarm, and a weight is what a request guarantees under contention), a memory request a
# compose reservation, a limit a limit, --gpu one NVIDIA device request. The quantities are the cluster's grammar (lib/quantity.sh), checked
# here, before anything is built or made. Docker has no configured ceiling to raise, so a request
# alone leaves the session unlimited, and a request above a limit given with it is refused (the
# cluster refuses that too: k8s_check_size). Nothing given renders nothing: the session is as
# before these flags.
DEV_RESOURCES_BLOCK=""
SIZE_LINE=""
# _cpus <millicores>: compose's decimal CPUs ("2", "1.5", "0.25").
_cpus() { awk -v m="$1" 'BEGIN { s = sprintf("%.3f", m / 1000); sub(/0+$/, "", s); sub(/\.$/, "", s); print s }'; }
_res_limits="" _res_reserve="" _cpu_shares=""
for _what in cpu memory; do
    if [ "$_what" = cpu ]; then
        _req="$CPU" _lim="$CPU_LIMIT" _fn=aidc_cpu_milli _ex="2, 1.5 or 500m" _key=cpus
    else
        _req="$MEMORY" _lim="$MEMORY_LIMIT" _fn=aidc_memory_bytes _ex="8Gi or 512Mi" _key=memory
    fi
    _rq="" _lq=""
    if [ -n "$_req" ]; then _rq=$("$_fn" "$_req") || die "--${_what} ${_req} is not a quantity (e.g. ${_ex})"; fi
    if [ -n "$_lim" ]; then _lq=$("$_fn" "$_lim") || die "--${_what}-limit ${_lim} is not a quantity (e.g. ${_ex})"; fi
    if [ -n "$_rq" ] && [ -n "$_lq" ] && awk -v a="$_rq" -v b="$_lq" 'BEGIN { exit !(a > b) }'; then
        die "the ${_what} request (--${_what} ${_req}) is above its limit (--${_what}-limit ${_lim})"
    fi
    if [ "$_what" = cpu ] && [ -n "$_lq" ]; then
        # A CPU limit compose takes: from 0.01 CPU up to the CPUs the daemon has. Either side
        # fails only at `compose up`, after the networks, volumes and audit dir are made, so it is
        # refused here. Below 10m the limit renders as "0.005", which compose refuses outright.
        [ "$_lq" -ge 10 ] || die "--cpu-limit ${_lim} is below the least Docker takes (10m, a hundredth of a CPU)"
        # The ceiling is the daemon's CPU count, not this machine's: compose checks against the
        # daemon, and Docker Desktop's VM can have fewer CPUs than its host. This create needs
        # docker anyway; when the daemon does not answer, the local count (nproc, or getconf on
        # macOS), and with neither no ceiling here (require_docker then says what is wrong).
        _ncpu=$(docker info --format '{{.NCPU}}' 2>/dev/null) || _ncpu=""
        case "$_ncpu" in ''|*[!0-9]*|0) _ncpu=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null) || _ncpu="" ;; esac
        case "$_ncpu" in ''|*[!0-9]*|0) ;; *)
            [ "$_lq" -le $((_ncpu * 1000)) ] ||
                die "--cpu-limit ${_lim} is above the ${_ncpu} CPUs Docker has on this host (the most a limit can be)" ;;
        esac
    fi
    if [ "$_what" = cpu ]; then
        # The request is a weight, not a reservation (never below Docker's floor of 2).
        [ -z "$_rq" ] || _cpu_shares=$(awk -v m="$_rq" 'BEGIN { s = int(m * 1024 / 1000 + 0.5); print (s < 2 ? 2 : s) }')
        _rq=""
        [ -z "$_lq" ] || _lq=$(_cpus "$_lq")
    fi
    [ -z "$_lq" ] || _res_limits="${_res_limits}          ${_key}: \"${_lq}\"
"
    [ -z "$_rq" ] || _res_reserve="${_res_reserve}          ${_key}: \"${_rq}\"
"
    [ -z "${_req}${_lim}" ] || SIZE_LINE="${SIZE_LINE:+${SIZE_LINE}; }${_what} ${_req:-no reservation}, up to ${_lim:-no limit}"
done
if [ "$GPU" = 1 ]; then
    _res_reserve="${_res_reserve}          devices:
            - {driver: nvidia, count: 1, capabilities: [gpu]}
"
fi
if [ -n "$_cpu_shares" ] && [ -z "${_res_limits}${_res_reserve}" ]; then
    DEV_RESOURCES_BLOCK="    cpu_shares: ${_cpu_shares}"
fi
if [ -n "${_res_limits}${_res_reserve}" ]; then
    DEV_RESOURCES_BLOCK="${_cpu_shares:+    cpu_shares: ${_cpu_shares}
}    deploy:
      resources:
${_res_limits:+        limits:
${_res_limits}}${_res_reserve:+        reservations:
${_res_reserve}}"
    DEV_RESOURCES_BLOCK="${DEV_RESOURCES_BLOCK%$'\n'}"
fi
export DEV_RESOURCES_BLOCK
unset _what _req _lim _fn _ex _key _rq _lq _res_limits _res_reserve _cpu_shares _ncpu

require_docker
aidc_retire_auth_bridge
require_cmd jq envsubst

# ---- pre-flight: existing session? -------------------------------------------

if session_exists "$NAME"; then
    die "session '$NAME' already exists (try: aidc kill $NAME)"
fi

# ---- resolve repo path -------------------------------------------------------

if [ -z "$REPO_ARG" ]; then
    REPO_ARG="$(pwd -P)"
fi
REPO_ARG=$(translate_wsl_path "$REPO_ARG")
REPO_PATH=$(realpath_portable "$REPO_ARG")
if [ ! -d "$REPO_PATH" ]; then
    # Inside aidc-mcp this process sees its own filesystem, not the host's: say which
    # it is rather than claiming a host path does not exist.
    if [ -n "${AIDC_HOST_HOME:-}" ] && ! aidc_resolve_local "$REPO_PATH" >/dev/null 2>&1; then
        die "repo path is not reachable from aidc-mcp: $REPO_PATH (it only sees $(aidc_host_home))"
    fi
    die "repo path does not exist: $REPO_PATH"
fi

# Workspace: defaults to repo (only that repo is mounted). When set, the
# whole workspace dir is mounted so sibling repos are visible inside; repo
# must be a subdirectory of workspace.
if [ -n "$WORKSPACE_ARG" ]; then
    WORKSPACE_ARG=$(translate_wsl_path "$WORKSPACE_ARG")
    WORKSPACE_PATH=$(realpath_portable "$WORKSPACE_ARG")
    [ -d "$WORKSPACE_PATH" ] || die "workspace path does not exist: $WORKSPACE_PATH"
    case "$REPO_PATH/" in
        "$WORKSPACE_PATH/"*) : ;;
        *) die "--repo ($REPO_PATH) must be a subdirectory of --workspace ($WORKSPACE_PATH)" ;;
    esac
else
    WORKSPACE_PATH="$REPO_PATH"
fi

# ---- load config (per-project overrides workspace overrides global) ---------
#
# Resolution: global -> workspace (if --workspace given) -> repo. Scalars
# override; lists aggregate. The workspace path is passed only when --workspace
# was given; otherwise it's the same as repo and load_config skips the
# double-read.
export AIDC_TRUST_REPO_CONFIG
load_config "$REPO_PATH" "$WORKSPACE_PATH"

# require_encryption (SEC-10), before anything of the repo is written anywhere.
# shellcheck source=docker/storage.sh
. "$AIDC_SCRIPTS/docker/storage.sh"
aidc_storage_require || die "nothing was made"
aidc_enc_require "$REPO_PATH" "$WORKSPACE_PATH" || die "nothing was made"

# --conversation, before anything is built or made.
if [ -n "$CONVERSATION_ARG" ]; then
    [ "$RESUME_OVERRIDE" != false ] || die "--conversation and --no-resume say opposite things: give one"
    [ "${AIDC_SHARE_MEMORY:-true}" = true ] \
        || die "--conversation needs share_memory: true: without it the session does not see this machine's conversations"
    CONVERSATION_SPEC=$(aidc_conversation_spec \
        "$(aidc_host_home)/.claude/projects/$(aidc_claude_project_name "$REPO_PATH")" \
        "$CONVERSATION_ARG" "$AIDC_ROOT/.devcontainer/claude-lease.sh" "$NAME") || exit 1
fi
aidc_report_repo_requests

if [ -n "$PROFILE_OVERRIDE" ]; then
    AIDC_PROFILE="$PROFILE_OVERRIDE"
fi
case "$AIDC_PROFILE" in
    python|node|go|rust|multi) : ;;
    *) die "invalid profile '$AIDC_PROFILE' (must be: python|node|go|rust|multi)" ;;
esac
case "$AIDC_TAINT_RESPONSE" in
    log|notify|freeze) : ;;
    *) die "invalid taint_response '$AIDC_TAINT_RESPONSE' (must be: log|notify|freeze)" ;;
esac

# ---- egress enforcement (NET-14) ---------------------------------------------
#
# proxied (default): the session bridge renders `internal: true`. Docker installs
#   no NAT for it, so there is NO route off that bridge -- squid, dual-homed onto
#   the egress network, is the only way out. This is the enforcement NET-10 always
#   claimed: not a rule inside the (privileged) dev container that it could flush,
#   but the absence of a path. Verified against a privileged container that added
#   an explicit default route via squid and still could not get out.
#
# direct: the pre-v1.3.0 NATed bridge. HTTP_PROXY still points at squid, but
#   nothing STOPS a process going around it. For sessions needing reachability an
#   attached --network cannot provide (ZeroTier/Tailscale, direct DNS).
#
# Precedence: --egress flag > `egress:` config > proxied.
_egress="${EGRESS_OVERRIDE:-}"
if [ -z "$_egress" ]; then
    _egress="${AIDC_EGRESS:-proxied}"
fi
case "$_egress" in
    proxied) NET_INTERNAL="true" ;;
    direct)  NET_INTERNAL="false" ;;
    *) die "invalid --egress/egress value '${_egress}' (must be: proxied|direct)" ;;
esac
AIDC_EGRESS="$_egress"
export AIDC_EGRESS NET_INTERNAL
if [ "$NET_INTERNAL" = "false" ]; then
    info "egress: direct -- the session bridge is NOT internal."
    info "  squid stays the configured proxy, but nothing prevents a process in the"
    info "  session from bypassing it. Blocklist and taint detection see only"
    info "  proxied traffic. Use --egress proxied for enforcement."
fi
unset _egress

# ---- attached bridge networks (NET-13) ---------------------------------------
#
# MERGE semantics (unlike --dns, which overrides): every named network is
# something the session needs to reach, so more sources means more networks.
# Sources, deduped first-wins:
#   1. --network flags (CLI), in command-line order
#   2. `networks:` list from the config layers
#
# Resolved and validated HERE -- immediately after config load, before the
# audit dir is created and long before `ensure_image` starts building. A typo'd
# network name must not cost a 20-minute dev-base build first. The rendered
# blocks are just carried forward to the compose render further down.
#
# Each network must already exist and be a bridge: compose declares them
# `external: true` and will not create them.
EXTNET_DECLARATIONS=""
DEV_NETWORKS_BLOCK="      - default"
_net_list=""
for _net in ${NETWORK_FLAGS[@]+"${NETWORK_FLAGS[@]}"}; do
    _net_list="${_net_list}${_net}
"
done
if [ -n "${AIDC_NETWORKS:-}" ]; then
    _net_list="${_net_list}${AIDC_NETWORKS}
"
fi
_net_list=$(printf '%s' "$_net_list" | _aidc_dedupe_lines)

if [ -n "$_net_list" ]; then
    while IFS= read -r _net; do
        [ -z "$_net" ] && continue
        aidc_assert_attachable "$NAME" "$_net" || exit 1
    done <<EOFNET
${_net_list}
EOFNET

    # gw_priority is what keeps aidc-<session>-net as the default gateway.
    # Compose learned the key in 2.34; older ones reject the rendered file
    # outright. Fail here with the reason rather than letting compose emit a
    # schema error about a key the user never typed.
    if ! aidc_compose_supports_gw_priority; then
        err "this docker compose does not support the 'gw_priority' network key (needs 2.34+):"
        err "  $(docker compose version 2>/dev/null || printf 'unknown version')"
        err "Without it, an attached network takes over the session's default route and all"
        err "outbound traffic -- squid-proxied included -- would exit through it."
        die "upgrade docker compose, or drop --network / the networks: config entries"
    fi

    aidc_render_extnet_blocks "$_net_list"
    # Replace the raw list with the validated one so the audit dir's
    # config-snapshot.yaml (written just below) records what was actually
    # attached, including networks that came in via --network rather than config.
    AIDC_NETWORKS="$_net_list"
    export AIDC_NETWORKS
    info "networks: $(printf '%s' "$_net_list" | tr '\n' ' ')"
    info "  attached to the dev container only; the proxy sidecars stay isolated"
    info "  traffic to these networks does NOT pass through squid and is NOT"
    info "  visible to taint detection -- this is a deliberate sandbox widening"
fi
unset _net_list _net
export EXTNET_DECLARATIONS DEV_NETWORKS_BLOCK

# ---- TCP egress relays (NET-15) ----------------------------------------------
#
# Sources merge, deduped: --egress-tcp flags, then `egress_tcp:` from config.
# Parsed, resolved and checked HERE, before any image build: a typo or a name this
# machine cannot resolve must cost a message, not a dev-base build. Rendered into
# compose services further down, once the audit dir exists. See lib/egress.sh.
_etcp_specs=""
for _spec in ${EGRESS_TCP_FLAGS[@]+"${EGRESS_TCP_FLAGS[@]}"}; do
    _etcp_specs="${_etcp_specs}${_spec}
"
done
if [ -n "${AIDC_EGRESS_TCP:-}" ]; then
    _etcp_specs="${_etcp_specs}${AIDC_EGRESS_TCP}
"
fi
_etcp_specs=$(printf '%s' "$_etcp_specs" | _aidc_dedupe_lines)
EGRESS_TCP_LINES=""   # "host port ip" per destination
if [ -n "$_etcp_specs" ]; then
    _etcp_deny=$(aidc_mcp_deny_target)
    while IFS= read -r _spec; do
        [ -z "$_spec" ] && continue
        aidc_egress_parse "$_spec" || die "invalid --egress-tcp/egress_tcp entry: ${_spec}"
        _ip=$(aidc_egress_resolve_explained "$AIDC_EGRESS_HOST") || \
            die "egress_tcp: ${AIDC_EGRESS_HOST} has no address to relay to"
        aidc_docker_side_ip "$_ip"; _ip="$AIDC_DOCKER_SIDE_IP"
        if _why=$(aidc_egress_refusal "$_ip" "$AIDC_EGRESS_PORT" "$_etcp_deny"); then
            die "egress_tcp: refusing ${_spec}: ${_why}"
        fi
        EGRESS_TCP_LINES="${EGRESS_TCP_LINES}${AIDC_EGRESS_HOST} ${AIDC_EGRESS_PORT} ${_ip}
"
    done <<EOFETCP
${_etcp_specs}
EOFETCP
    # The snapshot records what the session was actually given.
    AIDC_EGRESS_TCP="$_etcp_specs"
    export AIDC_EGRESS_TCP
    unset _etcp_deny _ip _why
fi
unset _etcp_specs _spec

# ---- audit dir + snapshot ----------------------------------------------------

TS=$(aidc_timestamp)
# AUDIT_DIR is the HOST path (it goes into the session's compose file, which the host's
# docker daemon resolves). AUDIT_WRITE is where this process writes to land there: the
# same thing on the host, the mount inside aidc-mcp.
AUDIT_DIR="${AIDC_AUDIT_DIR}/${NAME}-${TS}"
aidc_mkdir_host "$AUDIT_DIR" || \
    die "cannot write the audit dir ${AUDIT_DIR} from here: aidc-mcp needs it mounted (aidc mcp start gives it that)"
AUDIT_WRITE="$AIDC_LOCAL_PATH"
if [ "$AUDIT_WRITE" = "$AUDIT_DIR" ]; then
    AUDIT_DIR=$(realpath_portable "$AUDIT_DIR")
    AUDIT_WRITE="$AUDIT_DIR"
fi

info "config: ${AIDC_CONFIG_SOURCES:-none found (defaults)}"
info "  profile=${AIDC_PROFILE} taint_response=${AIDC_TAINT_RESPONSE} audit_dir=${AIDC_AUDIT_DIR}"
[ -z "$SIZE_LINE" ] || info "  size: ${SIZE_LINE}"
[ "$GPU" != 1 ] || info "  gpu: one (NVIDIA; the host needs the NVIDIA Container Toolkit)"

# Config snapshot -- a frozen record of what was active at session start.
emit_loaded_config_yaml > "${AUDIT_WRITE}/config-snapshot.yaml"

# Initial meta.json. Audit sidecar's finalize.sh stamps killed_at on teardown.
jq -n \
    --arg session "$NAME" \
    --arg profile "$AIDC_PROFILE" \
    --arg repo "$REPO_PATH" \
    --arg created "$(date -u +%FT%TZ)" \
    --arg taint "$AIDC_TAINT_RESPONSE" \
    '{session:$session, profile:$profile, repo:$repo, created_at:$created, taint_response:$taint}' \
    > "${AUDIT_WRITE}/meta.json"

# ---- ensure images exist -----------------------------------------------------
#
# v1 strategy: if the tag isn't present, build it. Sidecars use their own
# Dockerfile in proxy/<role>/. The dev image is single-Dockerfile (one image
# all profiles) per the task shard's "Image naming convention" note.

# ensure_image lives in lib/common.sh (inventory-driven; shared with cmd-mcp
# and cmd-proxy). We build the proxy stack + dev-base eagerly here; mcp is built
# by `aidc mcp`, and forwarder just below, only when this session needs it.
for _role in squid refresher policy audit dev-base; do
    ensure_image "$_role"
done
unset _role
# Declared port forwards and TCP egress relays are aidc/forwarder services in the
# compose file, so compose needs the image before `up` (it would otherwise try to
# pull it from a registry, where it does not exist).
if [ "${#PORT_FLAGS[@]}" -gt 0 ] 2>/dev/null || [ -n "${AIDC_PORTS:-}" ] || [ -n "$EGRESS_TCP_LINES" ]; then
    ensure_image forwarder
fi

# ---- the session's network ranges ---------------------------------------------
#
# Its two networks each get a /24 of docker_network_pool, free of Docker's networks and of the
# routes of the machine Docker runs on (owner ruling 2026-12-11): a range Docker picks can cover
# that machine's LAN. Networks an earlier session of this name left are removed below, so their
# ranges do not count. Read with the squid image, which is here now.
_subnets=$(dk_pick_subnets 2 "aidc/squid:${AIDC_VERSION_TAG}" "aidc-${NAME}-net" "aidc-${NAME}-egress") \
    || die "no address range for ${NAME}'s networks (above)"
NET_SUBNET=$(printf '%s\n' "$_subnets" | sed -n 1p)
EGRESS_SUBNET=$(printf '%s\n' "$_subnets" | sed -n 2p)
NET_IPAM_BLOCK=$(aidc_compose_ipam_block "$NET_SUBNET")
EGRESS_IPAM_BLOCK=$(aidc_compose_ipam_block "$EGRESS_SUBNET")
export NET_IPAM_BLOCK EGRESS_IPAM_BLOCK
info "networks: aidc-${NAME}-net on ${NET_SUBNET}, aidc-${NAME}-egress on ${EGRESS_SUBNET}"
unset _subnets

# ---- Claude Code memory bridge -----------------------------------------------
#
# Claude Code stores per-project memory at:
#   $HOME/.claude/projects/<encoded-repo-path>/
# where <encoded-repo-path> is the name Claude derives from the absolute path (see
# aidc_claude_project_name; the container computes it the same way).
# We want the container's Claude to see the same memory dir, so we:
#   1. Compute the encoded name from REPO_PATH
#   2. Ensure the host dir exists (Claude expects it)
#   3. Bind-mount it at /home/vscode/.claude/projects/<encoded-repo-path>/
#      (compose template handles the mount declaration)

ENCODED_REPO=$(aidc_claude_project_name "$REPO_PATH")
HOST_CLAUDE_PROJECT_DIR="$(aidc_host_home)/.claude/projects/${ENCODED_REPO}"

# Memory mount toggleable via config.
CLAUDE_MEMORY_MOUNT=""
if [ "${AIDC_SHARE_MEMORY:-true}" = "true" ]; then
    if aidc_mkdir_host "$HOST_CLAUDE_PROJECT_DIR"; then
        CLAUDE_MEMORY_MOUNT="- ${HOST_CLAUDE_PROJECT_DIR}:/home/vscode/.claude/projects/${ENCODED_REPO}:rw"
        info "memory: sharing host's per-project Claude memory dir"
    else
        # Only reachable from inside aidc-mcp, which does not mount the host's home.
        # Sharing memory is a convenience; refusing to create the session is not.
        info "memory: NOT shared -- ${HOST_CLAUDE_PROJECT_DIR} is not reachable from here"
    fi
else
    info "memory: NOT shared (share_memory=false); container will use its own memory"
fi

# ---- Claude scratchpad bridge ------------------------------------------------
#
# The memory bridge above carries the conversation; this one carries the working
# files that go with it. Claude Code puts them at
#   /tmp/claude-<uid>/<encoded-repo>/<session-id>/{scratchpad,tasks}
# on the container's writable layer, where `aidc upgrade` and `aidc kill` destroy
# them -- so a session moved between host and container kept its transcript and
# lost its scratchpad. Bridging the same ENCODED_REPO the memory mount uses puts
# both on the same footing: resume the session on either side and it finds its
# own files.
#
# Bound to /tmp on the host, which is where Claude Code itself keeps them, so a
# bridged scratchpad is as durable as a host session's -- no more, and a host
# reboot clears both.
CLAUDE_SCRATCHPAD_MOUNT=""
if [ "${AIDC_SHARE_SCRATCHPAD:-true}" = "true" ]; then
    HOST_UID=$(id -u)
    HOST_CLAUDE_SCRATCHPAD_DIR=$(aidc_scratchpad_host_dir "$HOST_UID" "$ENCODED_REPO")
    # Both levels are created at 0700, matching what Claude Code creates them
    # as. The root matters independently: when this session is the first thing
    # to need it, `mkdir -p` would otherwise leave it at the invoking umask --
    # typically group-writable and world-listable, in shared /tmp, holding
    # every project's scratchpad names.
    if ! CLAUDE_SCRATCHPAD_MOUNT=$(aidc_scratchpad_mount "$HOST_UID" "$ENCODED_REPO"); then
        info "scratchpad: NOT shared -- host uid ${HOST_UID} is not the container's ${AIDC_CONTAINER_UID}, so the mount would be unwritable inside"
    elif ! aidc_scratchpad_prepare_host_dir "$HOST_CLAUDE_SCRATCHPAD_DIR"; then
        # Refused, not failed: see aidc_scratchpad_prepare_host_dir. Losing the
        # bridge costs this session its scratchpad continuity; letting the
        # failure escape would cost it the whole session.
        CLAUDE_SCRATCHPAD_MOUNT=""
        info "scratchpad: NOT shared -- could not safely claim ${HOST_CLAUDE_SCRATCHPAD_DIR} (not yours, or a symlink)"
    else
        info "scratchpad: sharing host's per-project Claude scratchpad dir"
    fi
else
    info "scratchpad: NOT shared (share_scratchpad=false); scratchpad dies with the container"
fi

# The audit dir's config snapshot was written before this decision, so it still
# claims the bridge is on. Record what actually happened instead: a snapshot
# that disagrees with the mounts is worse than no snapshot, and this one is the
# artifact an audit reads to reconstruct the session.
if [ -z "$CLAUDE_SCRATCHPAD_MOUNT" ] && [ "${AIDC_SHARE_SCRATCHPAD:-true}" = "true" ]; then
    AIDC_SHARE_SCRATCHPAD="false"
    emit_loaded_config_yaml > "${AUDIT_WRITE}/config-snapshot.yaml"
fi

# Authentication: the container owns its Claude config directory.
#
# The compose template sets CLAUDE_CONFIG_DIR=/home/vscode/.claude, so Claude's
# credentials, its ~/.claude.json and its session state all live on the
# dev-home volume -- the same layout as Anthropic's reference devcontainer.
# Nothing auth-related is bind-mounted from the host: Claude Code replaces
# .credentials.json and .claude.json by rename on every refresh and login, so
# a single-file bind mount goes stale on one side (dangling inode,
# anthropics/claude-code#18443) and cannot be written on the other (EBUSY).
# That is what made in-container logins expire and account switches not stick.
#
# Three ways in:
#
# 0. The user's Claude account broker (aidc claude account add; scripts/docker/broker.sh), when it
#    runs now: the session's Claude config dir is then its own folder of the aidc-claude-config
#    volume instead (mounted over dev-home's), which the broker keeps holding the active
#    account's credentials, without the refresh token, and switches with it. No token is handed
#    on (CLAUDE_CODE_OAUTH_TOKEN would override them). The choice is in the compose file, so
#    restart and upgrade keep it; sessions made with no broker keep 1 or 2.
# 1. Long-lived OAuth token (~/.config/aidc/claude-oauth-token, written by
#    `aidc claude-token setup`): injected as CLAUDE_CODE_OAUTH_TOKEN. No login,
#    no refresh -- but the token is inference-only, so Remote Control is not
#    available in sessions that use it.
# 2. Otherwise, `/login` once inside the session (aidc attach <name>). That
#    claude.ai session belongs to the container: it refreshes on the volume,
#    survives restart and upgrade, supports Remote Control, and may be a
#    different account from the host's. `aidc kill` discards it.
AIDC_CLAUDE_TOKEN_FILE="$(aidc_host_home)/.config/aidc/claude-oauth-token"
AIDC_CLAUDE_TOKEN=""
USING_LONG_LIVED_TOKEN=0

dk_claude_session_ready "$NAME"
export CLAUDE_CONFIG_MOUNT CLAUDE_CONFIG_VOLUME_DECL CLAUDE_BROKER AUDIT_CLAUDE_CONFIG_MOUNT AUDIT_CLAUDE_PROJECTS
# A create that fails from here until compose is asked to start the session forgets the folder
# the broker just made (scripts/docker/broker.sh, dk_claude_create_cleanup).
AIDC_COMPOSE_STARTED=0
trap 'dk_claude_create_cleanup "$NAME" "$?" "$AIDC_COMPOSE_STARTED"' EXIT
if [ "$DK_CLAUDE_VIA" = broker ]; then
    if [ -f "$AIDC_CLAUDE_TOKEN_FILE" ]; then
        info "auth: your long-lived token is not handed on (it would override the broker's credentials)"
    fi
elif [ -f "$AIDC_CLAUDE_TOKEN_FILE" ]; then
    AIDC_CLAUDE_TOKEN=$(tr -d '[:space:]' 2>/dev/null < "$AIDC_CLAUDE_TOKEN_FILE" || true)
    case "$AIDC_CLAUDE_TOKEN" in
        sk-ant-oat01-*)
            USING_LONG_LIVED_TOKEN=1
            info "auth: long-lived CLAUDE_CODE_OAUTH_TOKEN from ${AIDC_CLAUDE_TOKEN_FILE} (no login needed; Remote Control unavailable)"
            ;;
        *)
            info "auth: ${AIDC_CLAUDE_TOKEN_FILE} exists but token shape is invalid; ignoring it (run 'aidc claude-token setup' to fix)"
            AIDC_CLAUDE_TOKEN=""
            ;;
    esac
fi
if [ "$USING_LONG_LIVED_TOKEN" -eq 0 ] && [ "$DK_CLAUDE_VIA" != broker ]; then
    info "auth: log in inside the session once it is up ('aidc attach ${NAME}', then /login)"
fi
export AIDC_CLAUDE_TOKEN USING_LONG_LIVED_TOKEN

# Settings: a COPY of the host's ~/.claude/settings.json (theme, model, status line,
# plugins, env, hooks), installed by user-main.sh on the session's first start, like
# the onboarding seed below. Until 2026-09-22 the file was bind-mounted read-write,
# so a session could write `hooks` into it and the HOST's Claude Code would run
# them (review rev-20260922T015403Z-28cf6fcf). The cost: a preference changed inside
# a session stays inside it, and a host change reaches only sessions created after it.
# Without `aidc sync`'s hooks, as in a cluster session: they run this machine's aidc, which no
# session has, so each failed at every prompt and turn there.
CLAUDE_SETTINGS_MOUNT=""
HOST_CLAUDE_SETTINGS="$(aidc_host_home)/.claude/settings.json"
if [ -f "$HOST_CLAUDE_SETTINGS" ]; then
    if ( umask 0077; aidc_sync_settings_template "$HOST_CLAUDE_SETTINGS" "$(aidc_host_home)/.claude" \
             > "${AUDIT_WRITE}/claude-settings-seed.json" ); then
        info "settings: copied from host ~/.claude/settings.json (installed on first start; not shared live)"
    else
        rm -f "${AUDIT_WRITE}/claude-settings-seed.json"
        info "settings: could not use host ~/.claude/settings.json (the session starts with Claude's defaults)"
    fi
    # The status line's script: the command runs inside the session too, and
    # without the file the line stays empty. Only ~/.claude/statusline-command.sh
    # is ever bridged (see aidc_statusline_scripts for why nothing else named in a
    # file the session can write may become a mount). Read-only; the same path
    # under the container's home.
    while read -r _verdict _sl; do
        [ -n "$_sl" ] || continue
        if [ "$_verdict" = bridge ]; then
            CLAUDE_SETTINGS_MOUNT="- $(aidc_host_home)/.claude/${_sl}:/home/vscode/.claude/${_sl}:ro"
            info "settings: status line script ~/.claude/${_sl} bridged (read-only)"
        else
            info "settings: status line script ~/.claude/${_sl} NOT bridged (only"
            info "  ~/.claude/statusline-command.sh is, as a plain file: settings.json is"
            info "  writable from inside a session, so it cannot pick what gets mounted)"
        fi
    done <<EOFSL
$(aidc_statusline_scripts "$HOST_CLAUDE_SETTINGS" "$(aidc_host_home)")
EOFSL
    unset _verdict _sl
else
    info "settings: no host settings.json"
fi

# Onboarding seed. ~/.claude.json holds hasCompletedOnboarding, theme, output
# style and the per-project trust decision; without it the container's first
# launch runs the theme picker and the trust dialog before the login. The
# container's own copy is seeded ONCE, from the host's file minus the host's
# account and every other project's state (lib/claude-state.sh); user-main.sh
# installs it on first start only, so whatever Claude writes there afterwards
# (the account you log in with, settings you change) is never overwritten.
CLAUDE_STATE_SEED="${AUDIT_WRITE}/claude-state-seed.json"
HOST_CLAUDE_STATE="$(aidc_host_home)/.claude.json"
if [ -f "$HOST_CLAUDE_STATE" ]; then
    if ( umask 0077; aidc_claude_state_seed "$HOST_CLAUDE_STATE" "$REPO_PATH" "$WORKSPACE_PATH" > "$CLAUDE_STATE_SEED" ); then
        info "state: seeded from host ~/.claude.json (onboarding + this project's trust; no account)"
    else
        rm -f "$CLAUDE_STATE_SEED"
        info "state: could not read host ~/.claude.json (Claude will run first-launch onboarding inside)"
    fi
else
    info "state: no host ~/.claude.json (Claude will run first-launch onboarding inside)"
fi

# Plugin bridge. ~/.claude/plugins/ holds the installed plugin caches AND the
# marketplace registry. Two facts about how Claude Code resolves plugins drive
# the DUAL mount below:
#   1. The plugin CACHE is found by convention (a scan of ~/.claude/plugins/
#      cache/), so it resolves once mounted at the container's home path.
#   2. The MARKETPLACE is loaded via the absolute installLocation recorded in
#      known_marketplaces.json (a host path like /Users/you/.claude/plugins/
#      marketplaces/<name>), so it only resolves when that SAME host-absolute
#      path also exists inside the container.
# We therefore mount the host plugins dir at BOTH the container home path and
# its own host-absolute path (the second is skipped when they coincide, e.g. a
# Linux host whose home is already /home/vscode). This mirrors the workspace
# mount, which is bound at ${WORKSPACE_PATH}:${WORKSPACE_PATH} for the same
# path-alignment reason.
#
# Read-only is deliberate: the plugins dir is shared mutable state across every
# Claude session (host + all containers). A container writing back would race
# the host's registry, could evict cache versions the host still uses, and would
# poison installed_plugins.json with container paths. The host stays the single
# writer; host updates flow in on the next container start. Enablement is handled
# container-locally by the entrypoint (managed-settings.json), separate from the
# session's settings.json copy.
CLAUDE_PLUGINS_MOUNT=""
CLAUDE_PLUGINS_MOUNT_ABS=""
HOST_CLAUDE_PLUGINS="$(aidc_host_home)/.claude/plugins"
if [ "${AIDC_SHARE_PLUGINS:-true}" = "true" ] && [ -d "$HOST_CLAUDE_PLUGINS" ]; then
    CLAUDE_PLUGINS_MOUNT="- ${HOST_CLAUDE_PLUGINS}:/home/vscode/.claude/plugins:ro"
    if [ "$HOST_CLAUDE_PLUGINS" != "/home/vscode/.claude/plugins" ]; then
        CLAUDE_PLUGINS_MOUNT_ABS="- ${HOST_CLAUDE_PLUGINS}:${HOST_CLAUDE_PLUGINS}:ro"
    fi
    info "plugins: bridged from host ~/.claude/plugins (read-only; enabled in-container)"
else
    info "plugins: NOT shared (share_plugins=false or no host plugins dir)"
fi

# ---- transcript mirror surface (design-09, MCP-15) --------------------------
#
# The MCP server is a single long-lived container and cannot take a per-session
# mount; the one RW host path it already mounts is its audit volume
# (${XDG_STATE_HOME:-~/.local/state}/aidc-mcp -> /var/log/aidc-mcp). So we
# surface this session's Claude transcripts under that volume at
# transcripts/<session>/, and bind that dir into the dev container at
# /var/aidc/transcript-out. An in-container mirror (user-main.sh) copy-forwards
# ~/.claude/projects/<enc>/*.jsonl into it every ~2s, giving MCP direct, scoped,
# per-session read access with no blanket mount of the host's ~/.claude/projects.
# See docs/design-09-callback-delivery.md. Must match cmd-mcp.sh's AUDIT_DIR base.
MCP_AUDIT_BASE="${AIDC_MCP_STATE_HOST:-${XDG_STATE_HOME:-$(aidc_host_home)/.local/state}/aidc-mcp}"
MCP_TRANSCRIPTS_DIR="${MCP_AUDIT_BASE}/transcripts/${NAME}"
# Created through the mount when this runs inside aidc-mcp (see aidc_local_path); the
# mount string below always carries the HOST spelling, which is what docker resolves.
aidc_mkdir_host "$MCP_TRANSCRIPTS_DIR" || \
    die "cannot write the transcript mirror dir ${MCP_TRANSCRIPTS_DIR} from here: aidc-mcp needs its state dir mounted (aidc mcp start gives it that)"
MCP_TRANSCRIPTS_WRITE="$AIDC_LOCAL_PATH"
MCP_AUDIT_BASE_WRITE=$(aidc_local_path "$MCP_AUDIT_BASE") || MCP_AUDIT_BASE_WRITE="$MCP_TRANSCRIPTS_WRITE"
# Keep the whole tree private (transcripts hold conversation content).
chmod 0700 "$MCP_AUDIT_BASE_WRITE" "$MCP_TRANSCRIPTS_WRITE"
# The session's Claude Code hook events (MCP-46) start empty: a session killed and created
# again under this name must not have its state read from the old session's last event.
rm -rf -- "${MCP_TRANSCRIPTS_WRITE}/hook-events"
TRANSCRIPT_MIRROR_MOUNT="- ${MCP_TRANSCRIPTS_DIR}:/var/aidc/transcript-out:rw"
export TRANSCRIPT_MIRROR_MOUNT
info "transcript mirror: ${MCP_TRANSCRIPTS_DIR} -> dev:/var/aidc/transcript-out"

# ---- render compose ----------------------------------------------------------

# Kept with the operator's state for the session's whole life: upgrade, network and
# kill read it back (aidc_session_compose_path says why not /tmp). Made through
# aidc_mkdir_host, so a create run inside aidc-mcp writes it where the host reads it,
# owned by the operator.
COMPOSE_HOST=$(aidc_session_compose_path "$NAME")
aidc_mkdir_host "$(dirname "$COMPOSE_HOST")" || \
    die "cannot create $(dirname "$COMPOSE_HOST") for the session's compose file"
chmod 0700 "$AIDC_LOCAL_PATH"
COMPOSE_OUT="${AIDC_LOCAL_PATH}/$(basename "$COMPOSE_HOST")"
# A file an older aidc left in /tmp for an earlier session of this name is stale.
rm -f "$(aidc_legacy_compose_path "$NAME")"

export SESSION="$NAME"
export PROFILE="$AIDC_PROFILE"
export REPO_PATH
export WORKSPACE_PATH
export AUDIT_DIR
export ENCODED_REPO
export HOST_CLAUDE_PROJECT_DIR
export CLAUDE_MEMORY_MOUNT
export CLAUDE_SCRATCHPAD_MOUNT
export CLAUDE_SETTINGS_MOUNT
export CLAUDE_PLUGINS_MOUNT
export CLAUDE_PLUGINS_MOUNT_ABS
export AIDC_SHARE_PLUGINS
AIDC_MESSAGES=$(aidc_messages_env); export AIDC_MESSAGES
export CLAUDE_MODE="${AIDC_CLAUDE_MODE:-yolo}"

# Resume: --resume / --no-resume override the config value for this session.
if [ -n "$RESUME_OVERRIDE" ]; then
    CLAUDE_RESUME="$RESUME_OVERRIDE"
    info "claude resume: ${CLAUDE_RESUME} (from CLI flag)"
else
    CLAUDE_RESUME="${AIDC_CLAUDE_RESUME:-true}"
fi
export CLAUDE_RESUME
CLAUDE_CONVERSATION=""
if [ -n "$CONVERSATION_ARG" ]; then
    CLAUDE_CONVERSATION="$CONVERSATION_SPEC"
    CLAUDE_RESUME=true
    info "conversation: ${CLAUDE_CONVERSATION%%:*} (taken up when Claude first starts)"
fi
export CLAUDE_CONVERSATION

# The session's git identity (aidc_git_identity, above). None yields empty env, and the entrypoint
# then writes no .gitconfig.
GIT_USER_NAME="$GIT_ID_NAME" GIT_USER_EMAIL="$GIT_ID_EMAIL"
export GIT_USER_NAME GIT_USER_EMAIL
if [ -n "$GIT_USER_NAME" ] && [ -n "$GIT_USER_EMAIL" ]; then
    info "git identity: ${GIT_USER_NAME} <${GIT_USER_EMAIL}>"
else
    info "git identity: NOT bridged (set host's git config --global user.name and user.email, or give --git-name and --git-email)"
fi
# The git container (aidc git start, scripts/docker/lib.sh). Every session gets its own random
# token: its gh stand-in sends it with each request, so a git mode the user gives this session
# (aidc git mode) applies to its requests alone. Only its dev container holds it. When the git
# container is set up, the session also gets its request folder (the aidc-git-requests volume,
# the git container's: sessions may only drop requests in and read their own results).
GIT_TOKEN=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
printf '%s' "$GIT_TOKEN" | grep -E '^[0-9a-f]{64}$' >/dev/null || die "could not make the session's git token"
GIT_REQUESTS_PATH="" GIT_REQUESTS_MOUNT="" GIT_REQUESTS_VOLUME_DECL=""
if docker volume inspect aidc-git-requests >/dev/null 2>&1; then
    GIT_REQUESTS_PATH=/var/aidc/git-requests
    GIT_REQUESTS_MOUNT="- git-requests:${GIT_REQUESTS_PATH}:rw"
    GIT_REQUESTS_VOLUME_DECL="  git-requests:
    name: aidc-git-requests
    external: true"
    info "git container: requests go to ${GIT_REQUESTS_PATH} (gh pr create asks it)"
else
    info "git container: none set up (aidc git start); this session cannot ask for pushes"
fi
export GIT_TOKEN GIT_REQUESTS_PATH GIT_REQUESTS_MOUNT GIT_REQUESTS_VOLUME_DECL
export TAINT_RESPONSE="$AIDC_TAINT_RESPONSE"
export TLD_TAINTS="$AIDC_TLD_TAINTS"
export NOTIFY_WEBHOOK="$AIDC_NOTIFY_WEBHOOK"

# ---- declared port forwards (CLI-13) -----------------------------------------
#
# Sources, in dedupe order (first-wins on host port):
#   1. --port flags (CLI), in command-line order
#   2. ports: list from .aidc/config.yaml (project) and ~/.config/aidc/config.yaml (global)
#
# Spec accepted as "H:C" or "N" (shorthand for "N:N"). Validation is a cheap
# regex bound to 1-5 digits per side; docker compose enforces the real range
# at create time.
PORT_FORWARDER_SERVICES=""
# Bash 3.2 doesn't support associative arrays; track seen host ports in a
# delimited string. Wrap with spaces so substring tests match whole tokens.
_ports_seen=" "
_ports_yaml=""
_ports_summary=""
_validate_port_pair() {
    case "$1" in
        [1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}
# Each declared port becomes a dual-homed aidc/forwarder SERVICE rather than a
# `ports:` entry on dev. Since NET-14 the session bridge is `internal`, which
# has no NAT, so publishing from dev itself would silently do nothing. The
# sidecar publishes on `egress` and reaches dev across `default`.
#
# Named aidc-<session>-dfwd-<hostport> ("declared forward"), deliberately
# distinct from the adhoc aidc-<session>-fwd-<hostport> that `aidc proxy`
# creates -- remove_adhoc_forwards() filters on "-fwd-", which does not match
# "-dfwd-", so a restart/upgrade sweep never touches these.
_emit_port_pair() {
    local spec="$1" host_p container_p
    case "$spec" in
        *:*) host_p="${spec%%:*}"; container_p="${spec##*:}" ;;
        *)   host_p="$spec";       container_p="$spec" ;;
    esac
    _validate_port_pair "$host_p" || die "invalid host port in --port/config entry: ${spec}"
    _validate_port_pair "$container_p" || die "invalid container port in --port/config entry: ${spec}"
    case "$_ports_seen" in
        *" ${host_p} "*) return 0 ;;   # first-wins; later duplicates dropped silently
    esac
    _ports_seen="${_ports_seen}${host_p} "
    _ports_yaml="${_ports_yaml}
  dfwd-${host_p}:
    image: aidc/forwarder:${AIDC_VERSION_TAG}
    container_name: aidc-${NAME}-dfwd-${host_p}
    networks:
      default: {}
      egress: {}
    ports:
      - \"${host_p}:${container_p}\"
    command:
      - \"TCP-LISTEN:${container_p},fork,reuseaddr\"
      - \"TCP:aidc-${NAME}-dev:${container_p}\"
    depends_on:
      - dev
    restart: unless-stopped
"
    if [ -z "$_ports_summary" ]; then
        _ports_summary="${host_p}:${container_p}"
    else
        _ports_summary="${_ports_summary},${host_p}:${container_p}"
    fi
}
for _spec in ${PORT_FLAGS[@]+"${PORT_FLAGS[@]}"}; do
    _emit_port_pair "$_spec"
done
if [ -n "${AIDC_PORTS:-}" ]; then
    while IFS= read -r _spec; do
        [ -z "$_spec" ] && continue
        _emit_port_pair "$_spec"
    done <<EOF
${AIDC_PORTS}
EOF
fi
if [ -n "$_ports_yaml" ]; then
    PORT_FORWARDER_SERVICES=$(printf '%s' "$_ports_yaml")
    info "ports: ${_ports_summary} (via dual-homed forwarder sidecars)"
fi
unset _ports_seen _ports_yaml _ports_summary _spec
export PORT_FORWARDER_SERVICES

# ---- render TCP egress relays (NET-15) ---------------------------------------
EGRESS_RELAY_SERVICES=""
if [ -n "$EGRESS_TCP_LINES" ]; then
    while read -r _host _ip _ports; do
        [ -z "$_host" ] && continue
        # shellcheck disable=SC2086  # _ports is a space-separated list, one arg each
        EGRESS_RELAY_SERVICES="${EGRESS_RELAY_SERVICES}$(aidc_egress_render_service \
            "$NAME" "$AUDIT_DIR" "$AIDC_VERSION_TAG" "$_host" "$_ip" $_ports)
"
        info "egress_tcp: $(aidc_egress_reach_as "$NAME" "$_host") port(s) ${_ports} -> ${_ip}"
    done <<EOFREL
$(printf '%s' "$EGRESS_TCP_LINES" | aidc_egress_group)
EOFREL
    info "  each connection is logged to ${AUDIT_DIR}/egress-*.log"
    unset _host _ip _ports
fi
export EGRESS_RELAY_SERVICES

# ---- per-session DNS (--dns flags / dns_servers config) ----------------------
#
# OVERRIDE semantics, not merge: DNS resolver order must be deterministic.
#   - CLI --dns flags given        -> use exactly those, in order
#   - else config dns_servers set  -> use exactly those (aggregated across
#                                     global/workspace/repo config layers)
#   - else                         -> Quad9 default (NET-03 threat-intel DNS)
#
# The chosen list applies to BOTH resolution paths:
#   DNS_BLOCK    dev container's `dns:` (direct lookups: db conns, ssh, dig)
#   DNS_SERVERS  squid's dns_nameservers (proxied HTTP/HTTPS traffic)
#
# NOTE: overriding DNS trades away Quad9's DNS-level malware blocking for
# this session. The squid blocklist (primary enforcement) still applies.
DNS_SERVERS=""
DNS_BLOCK=""
_dns_list=""
if [ "${#DNS_FLAGS[@]}" -gt 0 ] 2>/dev/null; then
    _dns_list=$(printf '%s\n' "${DNS_FLAGS[@]}")
elif [ -n "${AIDC_DNS_SERVERS:-}" ]; then
    _dns_list="$AIDC_DNS_SERVERS"
fi
if [ -n "$_dns_list" ]; then
    # Validate each entry: IPv4/IPv6 charset only.
    while IFS= read -r _ip; do
        [ -z "$_ip" ] && continue
        case "$_ip" in
            *[!0-9a-fA-F:.]*) die "invalid DNS server address: '${_ip}'" ;;
        esac
    done <<EOFDNS
${_dns_list}
EOFDNS
    DNS_SERVERS=$(printf '%s' "$_dns_list" | tr '\n' ' ' | sed 's/ $//')
    DNS_BLOCK=$(printf '%s\n' "$_dns_list" | awk 'NF { printf "      - %s\n", $0 }' | sed '$ s/$//')
    # Strip trailing newline from DNS_BLOCK (command substitution does it).
    info "dns: ${DNS_SERVERS} (overriding Quad9 default for this session)"
fi
unset _dns_list _ip
# squid's resolver (aidc-squid-resolver, in its container) passes the names it does not answer itself on to Quad9, or,
# with the session's own servers, to Docker's DNS, which forwards to them with the failover squid's
# own resolver lacks (proxy/squid/aidc-entrypoint.sh says why).
RESOLVER_UPSTREAM=$(aidc_names_upstream docker "$DNS_SERVERS")
export DNS_SERVERS DNS_BLOCK RESOLVER_UPSTREAM

# ---- keep the dev container away from aidc-mcp (MCP-12) ---------------------
#
# The session's squid allows every destination for local sources, and aidc-mcp
# listens on a host interface (mcp.bind_address:mcp.port). Without a rule, a dev
# container can reach it through squid and only the bearer token stops a request.
# The squid entrypoint turns MCP_DENY into a deny rule ahead of `allow localnet`,
# and refuses to start on a malformed value; check it here too, so a bad
# mcp.bind_address / mcp.port says so instead of surfacing as an unhealthy squid.
MCP_DENY=$(aidc_mcp_deny_target)
case "${MCP_DENY%:*}" in
    ''|*[!0-9a-fA-F:.]*) die "mcp.bind_address '${MCP_DENY%:*}' is not an IP address (needed to keep sessions away from aidc-mcp)" ;;
esac
case "${MCP_DENY##*:}" in
    ''|*[!0-9]*) die "mcp.port '${MCP_DENY##*:}' is not a port number (needed to keep sessions away from aidc-mcp)" ;;
esac
export MCP_DENY

# ---- container-only-path overlays (CLI-18/19) -------------------------------
#
# For each entry in AIDC_CONTAINER_ONLY_PATHS, expand globs against the
# workspace root, then declare a session-scoped Docker named volume per
# resolved path and mount it at that path in the dev container. Result:
# the container sees an empty dir there while the host's same-named dir
# is invisible from inside.
#
# Slug rules (per task-16):
#   - Path is relative to workspace; convert to a Docker-safe slug.
#   - Replace '/' with '-'.
#   - Replace leading '.' with 'dot' (so .venv -> dotvenv).
#   - Lowercase only; underscores and digits pass through.
#   - Reject any other char with a clear error.
OVERLAY_VOLUMES_DECLARATIONS=""
OVERLAY_VOLUMES_MOUNTS=""

_aidc_slug_path() {
    # Convert relative path -> Docker-safe slug.
    local p="$1"
    # Strip leading slash if any (shouldn't be, but defensive).
    p="${p#/}"
    # Leading dot -> "dot".
    if [ "${p#.}" != "$p" ]; then
        p="dot${p#.}"
    fi
    # / -> -
    p="${p//\//-}"
    # Validate charset: lowercase + digits + underscore + dash.
    case "$p" in
        *[!a-z0-9_-]*|"")
            die "container_only_paths: slug '${p}' contains characters outside [a-z0-9_-] after normalization"
            ;;
    esac
    printf '%s' "$p"
}

if [ -n "${AIDC_CONTAINER_ONLY_PATHS:-}" ]; then
    # Validate raw patterns BEFORE expanding. Reject ** (recursive glob is
    # a footgun), absolute paths, and .. traversal.
    while IFS= read -r _pat; do
        [ -z "$_pat" ] && continue
        if printf '%s' "$_pat" | grep '\*\*' >/dev/null; then
            die "container_only_paths '${_pat}' uses ** (recursive glob is not supported)"
        fi
        if printf '%s' "$_pat" | grep '^/' >/dev/null; then
            die "container_only_paths '${_pat}' must be relative to the workspace"
        fi
        if printf '%s' "$_pat" | grep '\.\.' >/dev/null; then
            die "container_only_paths '${_pat}' must not contain .."
        fi
    done <<EOFCO_VAL
${AIDC_CONTAINER_ONLY_PATHS}
EOFCO_VAL
    unset _pat

    # Annotate each pattern with whether it has glob metacharacters BEFORE
    # entering the expansion subshell -- bash's parser doesn't love case
    # patterns containing `*` and `?` inside nested $(...) command
    # substitutions. Format: "GLOB|<pattern>" or "LIT|<pattern>".
    _annotated=$(
        while IFS= read -r _g; do
            [ -z "$_g" ] && continue
            if printf '%s' "$_g" | grep '[*?]' >/dev/null; then
                printf 'GLOB|%s\n' "$_g"
            else
                printf 'LIT|%s\n' "$_g"
            fi
        done <<EOFCO_ANN
${AIDC_CONTAINER_ONLY_PATHS}
EOFCO_ANN
    )

    # Expand globs in a subshell so shopt nullglob doesn't leak. For each
    # entry:
    #   - LIT: emit pattern literally (the container creates the dir at
    #     mount time -- handles "I declared .venv before running uv sync").
    #   - GLOB: expand against the workspace; emit matches only. No match
    #     means no overlay for that pattern (correct semantics: "wherever
    #     these match" -- if nothing matches, nothing to overlay).
    _expanded=$(
        cd "$WORKSPACE_PATH" || exit 1
        shopt -s nullglob
        while IFS='|' read -r _kind _pat; do
            [ -z "$_pat" ] && continue
            if [ "$_kind" = "GLOB" ]; then
                for _match in $_pat; do
                    printf '%s\n' "$_match"
                done
            else
                printf '%s\n' "$_pat"
            fi
        done <<EOFCO
${_annotated}
EOFCO
    )
    if [ -n "$_expanded" ]; then
        # Dedupe and accumulate volume declarations + mount lines.
        _seen_slug=" "
        _decls=""
        _mounts=""
        _expanded_resolved=""
        while IFS= read -r rel_path; do
            [ -z "$rel_path" ] && continue
            slug=$(_aidc_slug_path "$rel_path")
            # Dedupe by slug (in case workspace + project lists overlap).
            case "$_seen_slug" in
                *" ${slug} "*) continue ;;
            esac
            _seen_slug="${_seen_slug}${slug} "
            vol_name="aidc-sovl-${NAME}-${slug}"
            mount_path="${WORKSPACE_PATH}/${rel_path}"
            _decls="${_decls}  ${vol_name}:
    name: ${vol_name}
"
            _mounts="${_mounts}      - ${vol_name}:${mount_path}:rw
"
            _expanded_resolved="${_expanded_resolved}${rel_path}
"
        done <<<"$_expanded"
        if [ -n "$_decls" ]; then
            OVERLAY_VOLUMES_DECLARATIONS=$(printf '%s' "$_decls")
            OVERLAY_VOLUMES_MOUNTS=$(printf '%s' "$_mounts")
            # Replace the raw glob list with the post-expansion resolved list
            # so the audit dir's config-snapshot.yaml reflects what was
            # actually mounted.
            AIDC_CONTAINER_ONLY_PATHS=$(printf '%s' "$_expanded_resolved" | _aidc_dedupe_lines)
            export AIDC_CONTAINER_ONLY_PATHS
            info "container-only paths: $(printf '%s' "$AIDC_CONTAINER_ONLY_PATHS" | tr '\n' ' ')"
        fi
        unset _seen_slug _decls _mounts _expanded_resolved
    fi
    unset _expanded
fi
export OVERLAY_VOLUMES_DECLARATIONS OVERLAY_VOLUMES_MOUNTS

# The rendered compose embeds CLAUDE_CODE_OAUTH_TOKEN (and other secrets). Create it
# 0600 in a umask subshell BEFORE any secret is written, so it never exists
# world-readable even briefly, whatever its directory allows. Re-asserted
# after the yq splice below (which rewrites the file in place and can reset mode).
( umask 0077
  "$AIDC_ROOT/proxy/compose-render.sh" \
      < "$AIDC_ROOT/proxy/compose.yaml.template" \
      > "$COMPOSE_OUT" )
chmod 600 "$COMPOSE_OUT"
aidc_storage_strict_binds "$COMPOSE_OUT" || die "nothing was started"
aidc_storage_session_volumes "$COMPOSE_OUT" "$NAME" || die "could not put ${NAME}'s volumes in your encrypted folder; nothing was started"

# Inject aidc.session / aidc.role labels onto every service so list/status
# can discover sessions even when container_name is unknown. The template
# doesn't include labels, so we splice them in post-render via yq if
# available; otherwise we fall back to appending via a YAML-aware insertion.
# Best-effort: if either path fails we still proceed (label is a nicety,
# not load-bearing for container_name lookups).
if _aidc_has_yq; then
    for svc in squid refresher policy audit dev; do
        # Compute the role label. Sidecar role = service name; dev = "dev".
        aidc_yq "
            .services.${svc}.labels[\"aidc.session\"] = \"${NAME}\" |
            .services.${svc}.labels[\"aidc.role\"] = \"${svc}\" |
            .services.${svc}.labels[\"aidc.profile\"] = \"${AIDC_PROFILE}\"
        " -i "$COMPOSE_OUT" 2>/dev/null || true
    done
fi

# Re-assert 0600: yq -i rewrites the file in place, which can reset its mode to
# the umask default (0644). The file carries CLAUDE_CODE_OAUTH_TOKEN.
chmod 600 "$COMPOSE_OUT"
# Written by root inside aidc-mcp: give it to the operator, who upgrades and kills.
aidc_fix_host_owner "$COMPOSE_HOST" || \
    die "the session's compose file ${COMPOSE_HOST} could not be given to its owner"

# ---- bring up the stack ------------------------------------------------------

PROJECT=$(compose_project_name "$NAME")

# Ensure the cross-session pyenv-versions volume exists. The compose file
# declares it as external: true, which means compose won't auto-create it
# (deliberately — we want it shared across every aidc session, never owned
# by a single compose project).
if ! docker volume inspect aidc-pyenv-versions >/dev/null 2>&1; then
    info "creating shared volume aidc-pyenv-versions (first time on this host)"
    docker volume create aidc-pyenv-versions >/dev/null
fi

# A network left behind by an earlier session with this name would be reused, id and
# all, and aidc-mcp would take this new session for that one.
remove_session_networks "$NAME" || \
    die "a network from an earlier session named '${NAME}' could not be removed; remove it by hand: docker network rm aidc-${NAME}-net aidc-${NAME}-egress"

info "starting compose project: $PROJECT"
AIDC_COMPOSE_STARTED=1
docker compose -p "$PROJECT" -f "$COMPOSE_OUT" up -d

# ---- wait for Squid healthy --------------------------------------------------

SQUID_CT="$(container_name "$NAME" squid)"
info "waiting for $SQUID_CT to report healthy..."
HEALTHY=0
i=0
while [ $i -lt 60 ]; do
    status=$(docker inspect --format '{{.State.Health.Status}}' "$SQUID_CT" 2>/dev/null || printf 'none')
    case "$status" in
        healthy)   HEALTHY=1; break ;;
        unhealthy) die "squid reported unhealthy; check: docker logs $SQUID_CT" ;;
    esac
    i=$((i + 1))
    sleep 1
done
[ "$HEALTHY" -eq 1 ] || die "squid did not become healthy within 60s"
# Its relays, told to squid's resolver, so a relayed name reaches its relay through squid too.
[ -z "${EGRESS_RELAY_SERVICES:-}" ] || aidc_egress_names_sync "$NAME" \
    || info "WARNING: ${NAME}'s relays are reached directly, but not through its proxy yet (above)"

# ---- wait for dev container's entrypoint to finish setup --------------------
#
# Squid being healthy doesn't mean the dev container is ready. The entrypoint
# still has to: start inner dockerd, write the gitconfig, maybe `pyenv install`
# a Python version the repo asked for (this is the slow case — 2-5 min source
# compile), then start tmux. Until tmux is up, `aidc attach` returns "no sessions".
#
# Poll for tmux. Surface the latest entrypoint log line every few seconds so
# the user can see what's taking the time (pyenv compile is the usual culprit).

DEV_CT="$(container_name "$NAME" dev)"
info "waiting for $DEV_CT setup to finish..."
if ! wait_for_dev_ready "$NAME"; then
    die "dev container did not become ready in time; check 'docker logs $DEV_CT'"
fi

# Files written into the audit dir after it was created (the config snapshot, meta.json,
# the Claude state seed) belong to whoever owns the tree, not to whatever user this
# process happens to be: see aidc_mkdir_host.
aidc_fix_host_owner "$AUDIT_DIR"

# The git container keys this session's git mode on its token (git-requests register: the
# user's mode until `aidc git mode` gives it its own; a session made again under an old name
# starts afresh). Without it, the session's requests wait for the user's approval in every mode,
# until aidc git start registers it.
if [ -n "$GIT_REQUESTS_PATH" ]; then
    if [ "$(docker inspect -f '{{.State.Running}}' "$DK_GIT_CT" 2>/dev/null)" = true ] \
            && printf '%s\n' "$GIT_TOKEN" | docker exec -i -u gitreq -e HOME=/var/lib/gitctl/gitreq "$DK_GIT_CT" git-requests register "$NAME" >/dev/null 2>&1; then
        info "git container: session ${NAME} registered (your git mode applies to it)"
    else
        info "git container: not running, so ${NAME} is not registered yet: its requests wait for your approval until aidc git start"
    fi
fi

# Its person's agent at their messaging service, when one is set (docs/guide/messages.md).
aidc_messages_created "$NAME"

# ---- summary -----------------------------------------------------------------

if [ "${DK_CLAUDE_VIA:-none}" = broker ]; then
    CLAUDE_AUTH_LINE="  claude:     your account broker's active account (aidc claude account list; switches reach the session)"
elif [ "${USING_LONG_LIVED_TOKEN:-0}" = "1" ]; then
    CLAUDE_AUTH_LINE="  claude:     long-lived OAuth token (no login; Remote Control unavailable)"
else
    CLAUDE_AUTH_LINE="  claude:     log in once inside: 'aidc attach ${NAME}', then /login (persists across restart/upgrade)"
fi

if [ "$WORKSPACE_PATH" != "$REPO_PATH" ]; then
    WORKSPACE_LINE="
  workspace:  ${WORKSPACE_PATH}"
else
    WORKSPACE_LINE=""
fi

cat <<EOF
Session '${NAME}' created.
  profile:    ${AIDC_PROFILE}
  repo:       ${REPO_PATH}${WORKSPACE_LINE}
  audit:      ${AUDIT_DIR}
  memory:     ${HOST_CLAUDE_PROJECT_DIR}
${CLAUDE_AUTH_LINE}
  compose:    ${COMPOSE_HOST}
Attach with: aidc attach ${NAME}
EOF
