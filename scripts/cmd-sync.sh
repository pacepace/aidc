#!/usr/bin/env bash
# desc: One Claude history per repo across the cluster and your machines, with Syncthing (setup, pair, reconcile, prune; start|stop|status|logs|push-settings).
#
# This machine's side (setup, pair, reconcile, prune) runs here; the cluster's Syncthing pod is
# scripts/k8s/sync.sh. docs/design-12-kubernetes.md, "One history per repo, on every machine".

set -euo pipefail

: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
: "${AIDC_ROOT:?AIDC_ROOT not set}"
# shellcheck source=lib/common.sh
. "$AIDC_SCRIPTS/lib/common.sh"
# shellcheck source=lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=lib/claude-sync.sh
. "$AIDC_SCRIPTS/lib/claude-sync.sh"
# shellcheck source=lib/syncthing-local.sh
. "$AIDC_SCRIPTS/lib/syncthing-local.sh"
# shellcheck source=lib/audit.sh
. "$AIDC_SCRIPTS/lib/audit.sh"

CLAUDE_DIR="${HOME}/.claude"

usage() {
    cat <<'USAGE'
aidc sync <verb>

One Claude history per repo across the cluster and your machines (Mac, Linux, WSL), synced
by Syncthing over your LAN or VPN only, as three folders:
  aidc-claude-projects  ~/.claude/projects: conversations and memory, both ways (the lease
                        keeps two machines from writing one conversation at once)
  aidc-claude-shared    ~/.claude's CLAUDE.md, rules/, skills/, agents/, commands/,
                        output-styles/, hooks/, keybindings.json and statusline-command.sh:
                        between your machines both ways, and to the cluster, never from it;
                        sessions read them and cannot change them
  aidc-settings         ~/.config/aidc/synced: your connections (never a login), git.yaml, your git settings per repo
                        (git.admin_merge, git.repo_modes), and messages.yaml, your messaging service and its certificate
                        authority (aidc messages service; never a login): between your machines only
Never: credentials, .claude.json, live state. settings.json: push-settings.

On this machine:
  setup [--hooks]    Write the folders' ignore lists (~/.claude/.stignore, ~/.claude/projects/
                     .stignore, ~/.config/aidc/synced/.stignore); on a Mac, alias
                     the cluster's history folders (reconcile). With --hooks, also add aidc's
                     hooks to ~/.claude/settings.json: the conversation lease (two machines never
                     write one conversation at once) and, on a Mac, the alias reconciler
  pair [--keep-options]
                     Configure this machine's own Syncthing (it must be running): the three
                     folders, the cluster's pod and every other machine under sync.peers as
                     devices, and LAN/VPN only (one TCP listener; no discovery, relays, NAT
                     traversal, usage or crash reports). Once, git.yaml is made from this
                     machine's config, unless another machine sends one. Run it again after sync.peers changes.
                     --keep-options leaves Syncthing's own options alone (for one that also
                     serves other folders through discovery or relays)
  reconcile          On a Mac: each history folder under its Linux name gets a /Users alias, and
                     one Claude made here under the /Users name moves to the Linux name, merged
                     into it when both exist (nothing of either is lost)

  prune --older-than <age> [--project <text>] [--logs-only] [--dry-run] [--yes]
                     Remove conversations not written to for <age> (30d, 12h, 2w): each one's
                     transcript, its subagent logs and its saved tool output. --project keeps
                     to the history folders whose name contains <text>; --logs-only removes
                     the subagent logs and tool output and keeps the transcripts. Never memory,
                     never a conversation open on some machine. It lists what will go and
                     asks first. What is removed here is removed on every machine this history
                     is synced with. (Claude Code removes conversations older than its own
                     cleanupPeriodDays by itself; this is for sooner, or for one project.)

In the cluster (your Syncthing pod in your namespace; the other end of the two Claude folders):
  start              Start it, or apply changed peers (sync.peers in your config)
  stop               Stop it (its identity and your history are kept)
  status             Running state, its device ID (pair your machines with it), each peer
                     connected or not, each folder's state (aidc-settings: this machine's)
  logs [--follow]    Its log
  push-settings [--skip-hooks] [--sessions | --no-sessions] [--replace-template]
                     Copy this machine's Claude settings.json (as the template new sessions
                     start from) to the cluster, with a status line script directly under
                     ~/.claude that is not synced: laptop to cluster only, never back. A running session keeps its own copy: each one
                     that is not the template is listed, with whether it was changed in the
                     session, and you are asked whether to write the template into them (each
                     one's copy kept as settings.json.aidc-before; its Claude reads it at its
                     next start). --sessions writes without asking, --no-sessions only lists.
                     The cluster records which machine pushed its template: a push from
                     another machine (or over a template pushed before that was recorded)
                     whose settings differ asks first, and with no terminal pushes nothing;
                     --replace-template replaces it without asking. A hook of yours runs in a session as written,
                     so its script must be one the cluster has: under ~/.claude/hooks/ (synced).
                     A hook that names any other file under a home directory stops the
                     push (programs elsewhere are not checked); --skip-hooks pushes the
                     template without such hooks, naming each

  lease-hook         The lease hook itself (what setup --hooks adds; Claude Code runs it)

Config:
  sync:
    peers:                       # your machines, the same list on each: the pod dials each one,
                                 #   and each machine the others (pair skips its own entry)
      - {name: mac, device_id: ABCDEFG-..., address: 192.168.1.20}   # port 22000 unless given
      # cluster_address: 10.8.0.20   when the cluster reaches this machine at another address
      #                              than your other machines do (another VPN network)
USAGE
}

# linux_home: the cluster's home for this user, /home/<kubernetes.user (default: login name)>.
linux_home() {
    local u
    u=$(aidc_yq '.kubernetes.user' "$(_aidc_global_config_file)" 2>/dev/null || true)
    [ -n "$u" ] && [ "$u" != null ] || u=$(id -un)
    printf '/home/%s' "$u"
}

do_reconcile() {
    local quiet=0 out
    [ "${1:-}" = --hook ] && { quiet=1; cat >/dev/null 2>&1 || true; }
    out=$(aidc_sync_reconcile "${CLAUDE_DIR}/projects" "$HOME" "$(linux_home)" 2>&1; \
          aidc_sync_strip_links "${CLAUDE_DIR}/projects")
    [ "$quiet" = 1 ] || { [ -z "$out" ] || printf '%s\n' "$out" | sed 's/^/[aidc] /'; }
    return 0
}

# settings_folder: the folder of the git settings the user's machines share (GIT-10), with its
# ignore list.
settings_folder() {
    local dir
    dir=$(aidc_git_synced_dir)
    (umask 077 && mkdir -p "$dir") || die "cannot make ${dir}"
    aidc_sync_write_ignore "$dir" settings || exit 1
}

# settings_left_out <config> <git.yaml>: each repo with a setting in the config and none in the synced
# file, which replaces it: adding it there is the user's choice.
settings_left_out() {
    local old new note
    # shellcheck disable=SC2034  # read by the two readers (lib/config.sh)
    old=$(AIDC_CONFIG_FILE="$1"; printf 'admin_merge=%s\nrepo_modes=%s' "$(aidc_git_admin_merge)" "$(aidc_git_repo_modes)") || return 0
    new=$(printf 'admin_merge=%s\nrepo_modes=%s' "$(aidc_git_admin_merge)" "$(aidc_git_repo_modes)") || return 0
    while IFS= read -r note; do [ -z "$note" ] || info "WARNING: ${note} (add it to $2 to keep it)"; done \
        < <(aidc_git_settings_lost "$old" "$new")
}

# settings_status: the settings folder as this machine's Syncthing sees it; the pod never has it, so
# the cluster's status cannot say.
settings_status() {
    local dir st
    dir=$(aidc_git_synced_dir)
    [ -d "$dir" ] || { printf '%s (this machine): not set up (aidc sync pair)\n' "$AIDC_SYNC_SETTINGS_ID"; return 0; }
    if ! aidc_st_open 2>/dev/null; then st="unknown (this machine's Syncthing does not answer)"
    elif ! aidc_st GET "config/folders/${AIDC_SYNC_SETTINGS_ID}" >/dev/null 2>&1; then st="not shared yet (aidc sync pair)"
    else
        st=$(aidc_st GET "db/status?folder=${AIDC_SYNC_SETTINGS_ID}" 2>/dev/null | jq -r '
            "\(.state // "?")\(if ((.errors // 0) + (.pullErrors // 0)) > 0 then ", \((.errors // 0) + (.pullErrors // 0)) ERRORS" else "" end)\(if (.needFiles // 0) > 0 then ", \(.needFiles) files to fetch" else "" end)"' 2>/dev/null) || st=""
        [ -f "${dir}/git.yaml" ] || st="${st:-unknown}, no git.yaml here"
    fi
    printf '%s (this machine, %s): %s\n' "$AIDC_SYNC_SETTINGS_ID" "$dir" "${st:-unknown}"
}

# settings_file <machines paired with>: git.yaml from this machine's config, once the folder is shared
# and no other machine has sent one. Written before that, the last machine paired would replace the
# first one's (Syncthing keeps the newer file). With no such setting here nothing is written: an empty
# file could win the same way.
settings_file() {
    local dir cfg tmp i=0
    dir=$(aidc_git_synced_dir)
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] || return 0
    [ "$(aidc_yq '((.git.admin_merge // []) | length) + ((.git.repo_modes // {}) | length)' "$cfg" 2>/dev/null)" != 0 ] || return 0
    if [ "$1" -gt 0 ] && [ ! -e "${dir}/git.yaml" ]; then
        info "waiting up to ${AIDC_SYNC_SETTLE_S:-20}s for the git settings another of your machines may have"
        while [ "$i" -lt "${AIDC_SYNC_SETTLE_S:-20}" ] && [ ! -e "${dir}/git.yaml" ]; do sleep 1; i=$((i + 1)); done
    fi
    # Whenever it came, before the wait or during it, what it lacks of this config is named.
    if [ -e "${dir}/git.yaml" ] || [ -L "${dir}/git.yaml" ]; then
        info "git.admin_merge and git.repo_modes are read from ${dir}/git.yaml, not from ${cfg}"
        settings_left_out "$cfg" "${dir}/git.yaml"
        return 0
    fi
    # Read as git start reads them, so what it would refuse is never handed to every machine.
    aidc_git_admin_merge >/dev/null && aidc_git_repo_modes >/dev/null \
        || die "fix that in ${cfg} first: the git settings per repo are shared with your machines from it"
    tmp=$(mktemp "${dir}/.git.yaml.XXXXXX") || die "cannot write in ${dir}"
    if { printf '%s\n' '# Your git settings per repo, the same on each of your machines (aidc sync). Applied by: aidc git start' \
            && aidc_yq '{"git": {"admin_merge": (.git.admin_merge // []), "repo_modes": (.git.repo_modes // {})}}' "$cfg"; } > "$tmp" \
        && chmod 0600 "$tmp" && mv -f -- "$tmp" "${dir}/git.yaml"; then
        info "wrote ${dir}/git.yaml from ${cfg}: git.admin_merge and git.repo_modes are read from it now, on each of your machines (take them out of the config)"
    else
        rm -f -- "$tmp"; die "cannot write ${dir}/git.yaml"
    fi
}

do_setup() {
    local hooks=0
    case "${1:-}" in --hooks) hooks=1 ;; "") ;; *) die "unknown flag: $1 (aidc sync setup [--hooks])" ;; esac
    command -v jq >/dev/null 2>&1 || die "jq is needed (the hooks read Claude's JSON)"
    mkdir -p "${CLAUDE_DIR}/projects"
    aidc_sync_write_ignore "$CLAUDE_DIR" shared || exit 1
    aidc_sync_write_ignore "${CLAUDE_DIR}/projects" projects || exit 1
    info "wrote ${CLAUDE_DIR}/.stignore and ${CLAUDE_DIR}/projects/.stignore (what is synced)"
    settings_folder
    do_reconcile
    if [ "$hooks" = 1 ]; then
        command -v aidc >/dev/null 2>&1 || info "WARNING: no aidc on your PATH: the hooks run \`aidc sync lease-hook\` and will fail until it is"
        aidc_sync_install_hooks "${CLAUDE_DIR}/settings.json" lease || exit 1
        info "added the conversation lease hooks to ${CLAUDE_DIR}/settings.json"
        if [ "$HOME" != "$(linux_home)" ]; then
            aidc_sync_install_hooks "${CLAUDE_DIR}/settings.json" reconcile || exit 1
            info "added the alias reconciler hook (this machine's home is ${HOME}, the cluster's $(linux_home))"
        fi
    else
        info "no hooks added: two machines could write one conversation at once (aidc sync setup --hooks adds them)"
    fi
    cat >&2 <<NEXT
[aidc] next, once:
[aidc]   1. this machine under sync.peers in your aidc config (its Syncthing device ID and its
[aidc]      LAN/VPN address), in the same list on each of your machines
[aidc]   2. aidc sync start    the cluster's pod, or its changed peers
[aidc]   3. aidc sync pair     this machine's Syncthing: the three folders, the pod and your other
[aidc]      machines (it must be running; aidc does not install it)
[aidc]   4. aidc sync status   each machine connected or not, each folder's state
NEXT
}

# do_pair: this machine's own Syncthing configured for the three folders (lib/syncthing-local.sh).
# The ignore lists are written first, every time: the shared folder is ~/.claude itself, and
# without its list Syncthing would offer credentials and live state to every device.
do_pair() {
    local keep_options=0 peers me pod keep=0 ids="" machines="" name id ip port myport=22000 self=0 n=0
    case "${1:-}" in --keep-options) keep_options=1 ;; "") ;; *) die "unknown flag: $1 (aidc sync pair [--keep-options])" ;; esac
    command -v jq >/dev/null 2>&1 || die "jq is needed"
    command -v curl >/dev/null 2>&1 || die "curl is needed (Syncthing is configured over its REST API)"
    peers=$(bash "$AIDC_SCRIPTS/k8s/sync.sh" peers) || exit 1
    aidc_st_open || exit 1
    me=$(aidc_st_my_id) || me=""
    [ -n "$me" ] || die "Syncthing at ${AIDC_ST_URL} did not give its device ID"
    mkdir -p "${CLAUDE_DIR}/projects"
    aidc_sync_write_ignore "$CLAUDE_DIR" shared || exit 1
    aidc_sync_write_ignore "${CLAUDE_DIR}/projects" projects || exit 1
    settings_folder
    pod=$(bash "$AIDC_SCRIPTS/k8s/sync.sh" device-id 2>/dev/null) || pod=""
    while read -r name id ip port; do
        [ -n "$id" ] || continue
        if [ "$id" = "$me" ]; then self=1 myport="$port"; continue; fi
        [ "$id" != "$pod" ] || continue
        aidc_st_device "$id" "$name" "tcp://${ip}:${port}" || exit 1
        ids="${ids}${id}"$'\n' n=$((n + 1))
        info "device: ${name} at ${ip}:${port}"
    done <<<"$peers"
    machines="$ids"
    if [ -n "$pod" ]; then
        aidc_st_device "$pod" "$AIDC_ST_CLUSTER_NAME" dynamic || exit 1
        ids="${ids}${pod}"$'\n'
        info "device: the cluster's pod (it dials this machine; nothing here dials it)"
    else
        keep=1
        info "the cluster's pod did not give its device ID (not running, or the cluster did not answer): paired with your machines only; aidc sync start, then aidc sync pair again"
    fi
    if [ "$keep_options" = 1 ]; then
        info "Syncthing's own options left as they are: if discovery or relays are on, these folders' connections may use them"
    else
        aidc_st_lan_only "$myport" || exit 1
        info "LAN/VPN only: listening on tcp ${myport}; discovery, relays, NAT traversal, usage and crash reports off"
    fi
    aidc_st_folder "$AIDC_SYNC_SHARED_ID" "Claude files (aidc)" "$CLAUDE_DIR" "$ids" "$keep" || exit 1
    aidc_st_folder "$AIDC_SYNC_PROJECTS_ID" "Claude conversations (aidc)" "${CLAUDE_DIR}/projects" "$ids" "$keep" || exit 1
    # The machines alone, and a pod someone put there goes: what a machine applies from this folder
    # decides what a session's request may do.
    aidc_st_folder "$AIDC_SYNC_SETTINGS_ID" "Git settings per repo (aidc)" "$(aidc_git_synced_dir)" "$machines" 0 || exit 1
    info "folders: ${AIDC_SYNC_PROJECTS_ID} (${CLAUDE_DIR}/projects) and ${AIDC_SYNC_SHARED_ID} (${CLAUDE_DIR}), Send & Receive, with ${n} machine(s)$([ -n "$pod" ] && printf ' and the cluster')"
    info "folder: ${AIDC_SYNC_SETTINGS_ID} ($(aidc_git_synced_dir)), Send & Receive, with your machines only"
    # A folder already shared reads a changed ignore list only when it is scanned, by itself once an
    # hour: until then a file this aidc newly shares stays where it is.
    aidc_st POST "db/scan?folder=${AIDC_SYNC_SHARED_ID}" >/dev/null 2>&1 \
        || info "Syncthing did not finish scanning ${CLAUDE_DIR} yet: what is new in it syncs at its next scan, within the hour"
    settings_file "$n"
    info "this machine's device ID: ${me}"
    if [ "$self" = 0 ]; then
        cat >&2 <<NEXT
[aidc] this machine is not under sync.peers yet, so nothing dials it. Add, on each machine:
[aidc]   sync:
[aidc]     peers:
[aidc]       - {name: $(hostname -s 2>/dev/null || echo this-machine), device_id: ${me}, address: <this machine's LAN/VPN address>}
[aidc] then aidc sync start (the cluster) and aidc sync pair on the other machines.
NEXT
    fi
}

# do_prune: old conversations removed from this machine's history (and so, through the two
# folders, from every machine's): aidc_sync_prune_list says which.
do_prune() {
    local older="" text="" logs=0 dry=0 yes=0 age rows n kb answer path projects="${CLAUDE_DIR}/projects"
    while [ $# -gt 0 ]; do
        case "$1" in
            --older-than) older="${2:-}"; shift 2 || die "--older-than needs an age (30d, 12h, 2w)" ;;
            --older-than=*) older="${1#--older-than=}"; shift ;;
            --project) text="${2:-}"; shift 2 || die "--project needs some text of a history folder's name" ;;
            --project=*) text="${1#--project=}"; shift ;;
            --logs-only) logs=1; shift ;;
            --dry-run) dry=1; shift ;;
            --yes|-y) yes=1; shift ;;
            *) die "unknown argument: $1 (aidc sync prune --older-than <age> [--project <text>] [--logs-only] [--dry-run] [--yes])" ;;
        esac
    done
    command -v jq >/dev/null 2>&1 || die "jq is needed (a conversation's lease is JSON)"
    [ -n "$older" ] || die "say how old: --older-than <age> (30d, 12h, 2w); nothing removed"
    age=$(aidc_audit_parse_age "$older") || die "--older-than ${older}: an age is a number of days (30 or 30d), hours (12h) or weeks (2w)"
    [ "$age" -ge 3600 ] || die "--older-than ${older}: the least is 1h (a conversation that recent is likely still in use)"
    # The folder itself, when ~/.claude/projects is a symlink to it: find does not follow one.
    projects=$(cd "$projects" 2>/dev/null && pwd -P) || die "no ${CLAUDE_DIR}/projects here: nothing to remove"
    rows=$(aidc_sync_prune_list "$projects" "$((age / 60))" "$text" "$logs" "$(date +%s)")
    if [ -z "$rows" ]; then
        info "nothing to remove: no conversation$([ -n "$text" ] && printf ' in a folder named *%s*' "$text") has gone ${older} without being written to"
        return 0
    fi
    n=$(printf '%s\n' "$rows" | wc -l | tr -d ' ')
    kb=$(printf '%s\n' "$rows" | awk -F'\t' '{s += $1} END {print s + 0}')
    printf '%s\n' "$rows" | while IFS=$'\t' read -r k path; do
        printf '  %8s  %s\n' "$(aidc_audit_human "$((k * 1024))")" "${path#"$projects"/}"
    done
    printf '%s item(s), %s, in %s%s\n' "$n" "$(aidc_audit_human "$((kb * 1024))")" "$projects" \
        "$([ "$logs" = 1 ] && printf ' (subagent logs and tool output only; transcripts kept)')"
    [ "$dry" = 0 ] || { info "dry run: nothing removed"; return 0; }
    if [ "$yes" = 0 ]; then
        printf 'Remove these here and, through sync, on every machine this history is synced with? [y/N] ' >&2
        read -r answer || answer=""
        case "$answer" in y|Y|yes|YES) ;; *) info "nothing removed"; return 0 ;; esac
    fi
    printf '%s\n' "$rows" | while IFS=$'\t' read -r _ path; do
        case "$path" in "$projects"/*/*) rm -rf -- "$path" ;; esac
    done
    info "removed ${n} item(s), $(aidc_audit_human "$((kb * 1024))")"
}

VERB="${1:-}"
shift || true
case "$VERB" in
    setup|pair|prune|reconcile|push-settings)   # these read or write ~/.claude here
        # shellcheck source=lib/encryption.sh
        . "$AIDC_SCRIPTS/lib/encryption.sh"
        aidc_storage_require || exit 1 ;;
esac
case "$VERB" in
    ""|help|-h|--help) usage ;;
    setup) do_setup "$@" ;;
    pair) do_pair "$@" ;;
    prune) do_prune "$@" ;;
    reconcile) do_reconcile "$@" ;;
    # lease-hook and reconcile --hook, the hooks Claude Code runs, never reach here: scripts/aidc
    # sends them to their scripts ahead of its own checks.
    start|stop|status|logs|push-settings)
        # The cluster's side only: a Docker session bind-mounts this machine's own ~/.claude
        # history (share_memory), so there is nothing to sync for it.
        if [ "${AIDC_BACKEND_FLAG:-}" = docker ]; then
            err "aidc sync ${VERB} is for the cluster's Syncthing pod: a Docker session already uses this machine's own Claude history (share_memory bind-mounts it), so Docker needs no sync; drop --on local"
            exit 2
        fi
        [ "$VERB" = status ] || exec bash "$AIDC_SCRIPTS/k8s/sync.sh" "$VERB" "$@"
        rc=0; bash "$AIDC_SCRIPTS/k8s/sync.sh" status "$@" || rc=$?
        settings_status
        exit "$rc" ;;
    *) err "unknown 'aidc sync' verb: ${VERB} (try: aidc sync help)"; exit 2 ;;
esac
