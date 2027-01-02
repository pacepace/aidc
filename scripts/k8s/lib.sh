# shellcheck shell=bash
# aidc Kubernetes backend: settings, kubectl, and the names of what aidc makes in a cluster.
#
# Everything cluster-specific comes from the `kubernetes:` block of the global config
# (~/.config/aidc/config.yaml), so the backend works on any cluster that has Sysbox (or
# another runtime that runs Docker without privileged mode) and a storage class several pods on
# one node can share. docs/design-12-kubernetes.md is the design; docs/guide/kubernetes.md
# shows the block.
#
# Sourced by scripts/k8s/*.sh and by the cmd-*.sh verbs that route to them. Sources the
# shared libraries itself, so it never calls a helper it has not loaded.

# shellcheck source=../lib/common.sh
. "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/lib/common.sh"
# shellcheck source=../lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"
# shellcheck source=../lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"
# shellcheck source=../lib/quantity.sh
. "$AIDC_SCRIPTS/lib/quantity.sh"

# _k8s_cfg <yq-path>: a scalar from the global config's kubernetes block, "" when unset.
_k8s_cfg() {
    local cfg v
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] || return 0
    v=$(aidc_yq "$1" "$cfg" 2>/dev/null || printf '')
    [ "$v" = "null" ] && v=""
    printf '%s' "$v"
}

# _k8s_cfg_json <yq-path> <empty>: a mapping or list from the kubernetes block as compact
# JSON, <empty> ("{}" or "[]") when unset.
_k8s_cfg_json() {
    local cfg v
    cfg=$(_aidc_global_config_file)
    if [ -n "$cfg" ]; then
        v=$(aidc_yq "$1" -o=json -I=0 "$cfg" 2>/dev/null || printf '')
    fi
    case "${v:-null}" in null|'') printf '%s' "$2" ;; *) printf '%s' "$v" ;; esac
}

# Another aidc user than this machine's own (CLI-32; lib/act-as.sh settles which, AIDC_ACT_AS).
# Their settings (orchestrator, claude_accounts, git, mcp and the rest) are kept on the cluster, in
# this ConfigMap of their area, for everyone who works as them: sent from whoever ran a command
# last, they would replace each other's callback address, accounts and token (owner ruling
# 2026-12-23). How to reach the cluster and what is in it stay this machine's `kubernetes:` block.
K8S_SETTINGS_CM=aidc-settings
# K8S_SETTINGS_BAD (jq): the paths in the kept settings that may not be there: a key that names a
# file, and text with a quote, a line break or another character that could end the value it is
# written into (a manifest applied with the login of whoever runs the command).
K8S_SETTINGS_BAD='def bad: test("[\\x00-\\x1f\\x7f\"\\\\`$]");
    [paths as $p | select(($p[-1] | strings | (endswith("_file") or bad)) // (getpath($p) | strings | bad) // false) | $p]'
# What may be kept there: what aidc puts in that user's sessions and services. Every other setting
# is a machine's own and comes from this machine's config: others write the kept ones, so none may
# make this machine read a file, use a login of its owner's or run a program (testament.repo is
# cloned and built here). A new setting is a machine's own until it is named here.
K8S_SETTINGS_KEYS='["profile","claude_mode","claude_resume","taint_response","tld_taints","share_memory","share_plugins","share_scratchpad","egress","require_encryption","notify_webhook","state_actor_tlds","blocklist_additions","container_only_paths","dns_servers","networks","egress_tcp","mcp","orchestrator","git","claude_accounts","claude_account_switch"]'
# k8s_home_path <path>: with the literal "~/" a user wrote in the config file as their home.
# shellcheck disable=SC2088
k8s_home_path() { case "$1" in "~/"*) printf '%s/%s' "$HOME" "${1#\~/}" ;; *) printf '%s' "$1" ;; esac; }
# Another user's login, kept on this machine: one set a connection (lib/connections.sh).
k8s_user_kubeconfig() { printf '%s/users/%s.kubeconfig' "${AIDC_CONNECTION_DIR:-${HOME}/.config/aidc}" "$1"; }
# k8s_conn: the cluster as a sentence names it: by its connection's name when it was given one.
k8s_conn() { aidc_connection_words "${AIDC_CONNECTION:-cluster}"; }

# k8s_act_as: with AIDC_ACT_AS set, writes the settings the command uses (this machine's cluster,
# that user's everything else, and their kubeconfig when this machine has one) and points
# AIDC_CONFIG_FILE at them; AIDC_K8S_SETTINGS says whether they keep any ("kept" or "none").
# Processes it starts inherit both and do not ask again. Returns 1, saying why, when they cannot be read.
k8s_act_as() {
    local cfg kc dir f tmp raw="" theirs mine
    [ -n "${AIDC_ACT_AS:-}" ] && [ -z "${AIDC_CONFIG_FILE:-}" ] || return 0
    cfg=$(_aidc_global_config_file)
    [ -n "$cfg" ] && mine=$(aidc_yq '.' -o=json -I=0 "$cfg" 2>/dev/null) || return 0   # k8s_require says it
    [ "$(printf '%s' "$mine" | jq -r '.kubernetes | type' 2>/dev/null)" = object ] || return 0
    AIDC_K8S_PREFIX=$(printf '%s' "$mine" | jq -r '.kubernetes.namespace_prefix // "aidc"')
    AIDC_K8S_CONTEXT=$(printf '%s' "$mine" | jq -r '.kubernetes.context // ""')
    AIDC_K8S_KUBECONFIG=$(printf '%s' "$mine" | jq -r '.kubernetes.kubeconfig // ""')
    AIDC_K8S_KUBECONFIG=$(k8s_home_path "$AIDC_K8S_KUBECONFIG")
    kc=$(k8s_user_kubeconfig "$AIDC_ACT_AS")
    if [ -f "$kc" ]; then
        AIDC_K8S_KUBECONFIG="$kc" AIDC_K8S_CONTEXT=$(k8s_user_ns "$AIDC_ACT_AS")
    fi
    k8s_admin_login
    k8s_login_ok || return 1
    if ! raw=$(k8s_get "$(k8s_user_ns "$AIDC_ACT_AS")" configmap "$K8S_SETTINGS_CM" -o json); then
        if k8s_login_refused "$raw"; then K8S_LOGIN_ENDED=1; return 1; fi
        printf '[aidc] error: cannot read the settings of the aidc user %s: %s\n' "$AIDC_ACT_AS" "$raw" >&2
        if [ ! -f "$kc" ]; then
            info "this machine has no login of its own for ${AIDC_ACT_AS} (${kc})"
            case "$raw" in *Forbidden*) K8S_LOGIN_ENDED=1 ;; esac
            k8s_login_fix
        fi
        return 1
    fi
    AIDC_K8S_SETTINGS=none theirs='{}'
    # No settings: is there such a user at all? A mistyped name must not read as an empty area.
    if [ -z "$raw" ]; then
        if ! raw=$(k8s_get "$(k8s_user_ns "$AIDC_ACT_AS")" pvc disk -o name); then
            printf '[aidc] error: cannot tell whether there is an aidc user %s: %s\n' "$AIDC_ACT_AS" "$raw" >&2; return 1
        fi
        [ -n "$raw" ] || { printf '[aidc] error: there is no aidc user %s in the cluster (an admin adds one with aidc user add %s)\n' "$AIDC_ACT_AS" "$AIDC_ACT_AS" >&2; return 1; }
    else
        AIDC_K8S_SETTINGS=kept
        theirs=$(printf '%s' "$raw" | jq -r '.data["config.yaml"] // ""' | aidc_yq '. // {}' -o=json -I=0 2>/dev/null) \
            && [ "$(printf '%s' "$theirs" | jq -r type 2>/dev/null)" = object ] \
            || { printf '[aidc] error: the settings of the aidc user %s are not YAML settings (ConfigMap %s in %s)\n' \
                     "$AIDC_ACT_AS" "$K8S_SETTINGS_CM" "$(k8s_user_ns "$AIDC_ACT_AS")" >&2; return 1; }
    fi
    # What may not be kept (K8S_SETTINGS_KEYS, K8S_SETTINGS_BAD) is dropped here too:
    # aidc config global edit refuses it, but the ConfigMap can be written without that.
    dir="${AIDC_CONNECTION_STATE:-${XDG_STATE_HOME:-${HOME}/.local/state}/aidc}/users" f="${dir}/${AIDC_ACT_AS}.yaml"
    (umask 077 && mkdir -p "$dir") && tmp=$(umask 077 && mktemp "${f}.XXXXXX") \
        || { printf '[aidc] error: cannot write %s\n' "$f" >&2; return 1; }
    if ! printf '%s\n%s\n' "$mine" "$theirs" | jq -s --argjson keys "$K8S_SETTINGS_KEYS" --arg u "$AIDC_ACT_AS" --arg kc "$AIDC_K8S_KUBECONFIG" --arg ctx "$AIDC_K8S_CONTEXT" "def settings_bad: ${K8S_SETTINGS_BAD};"'
            # Anything but a plain false asks for encryption, on either side (SEC-10).
            def asks: has("require_encryption") and (.require_encryption | tostring | ascii_downcase) != "false";
            .[0] as $m | .[1] as $t
            | ($m | with_entries(select(.key | IN($keys[]) | not)))
            + ($t | with_entries(select(.key | IN($keys[])))
                  | delpaths(settings_bad))
            + ({require_encryption: (if ($m | asks) or ($t | asks) then true else null end),
                kubernetes: ($m.kubernetes | del(.git_mode, .git_storage_warn)
                    | .user = $u | .kubeconfig = $kc | .context = $ctx)}
               | with_entries(select(.value != null)))' | yq -p=json -P '.' > "$tmp"; then
        rm -f "$tmp"; printf '[aidc] error: cannot put together the settings of the aidc user %s\n' "$AIDC_ACT_AS" >&2; return 1
    fi
    mv -f "$tmp" "$f" || return 1
    AIDC_CONFIG_FILE="$f"
    export AIDC_CONFIG_FILE AIDC_K8S_SETTINGS
}

# An encrypted user's two storage classes (docs/design-14-encrypted-storage.md), on a dataset of
# their own: what is kept when its claim goes, named as the user's namespace is, and what goes with it.
k8s_user_storage_class() { k8s_user_ns "$1"; }
k8s_user_session_class() { printf '%s-session' "$(k8s_user_ns "$1")"; }

# shellcheck disable=SC2034  # read by manifests.sh
K8S_TMP_DIR='{}'   # what the services' own /tmp is: the node's disk, or memory for encrypted storage

# k8s_settle_storage <namespace> [look]: before anything makes a claim for AIDC_K8S_USER, or says
# where one would go: an encrypted user's claims go to their own classes, whatever this machine's
# config names, so no machine and no server has to be told. The user is one when their disk is on
# their class. Returns 1, saying what to do, when it cannot be read or, unless only looking, when
# their storage is not open: a pod on it would wait and say nothing. Asked once in a command.
K8S_SETTLED=""
K8S_STORAGE_STALE=300   # seconds: the storage pod says each minute that what it said still holds
k8s_settle_storage() {
    local ns="$1" have
    [ "$K8S_SETTLED" != "$ns" ] || return 0
    have=$(k8s_get "$ns" pvc disk -o 'jsonpath={.spec.storageClassName}') \
        || { err "cannot read ${AIDC_K8S_USER}'s disk in ${ns}: the cluster did not answer: ${have}"; return 1; }
    [ "$have" = "$(k8s_user_storage_class "$AIDC_K8S_USER")" ] || { K8S_SETTLED="$ns"; return 0; }
    AIDC_K8S_STORAGE_CLASS="$have"
    AIDC_K8S_OWN_STORAGE=true
    # shellcheck disable=SC2034  # read by manifests.sh
    K8S_TMP_DIR='{medium: Memory}'
    AIDC_K8S_SESSION_STORAGE_CLASS=$(k8s_user_session_class "$AIDC_K8S_USER")
    export AIDC_K8S_STORAGE_CLASS AIDC_K8S_SESSION_STORAGE_CLASS AIDC_K8S_OWN_STORAGE
    [ "${2:-}" != look ] || return 0
    k8s_storage_open "$ns" && K8S_SETTLED="$ns"
}

# Said before a session's pod is stopped for its storage: the inner Docker is made anew with the pod.
# shellcheck disable=SC2034  # read by storage.sh and user-move.sh
K8S_INNER_DOCKER_GOES="The images and volumes of each session's own Docker are DELETED (a database kept in one: dump it to the repo folder or the session home first)."
# k8s_storage_open <namespace>: whether AIDC_K8S_USER's encrypted storage is open, by what the storage
# pod last said. Returns 1, saying what to do, when it is not or cannot be told.
k8s_storage_open() {
    local said key at
    said=$(k8s_get "$1" configmap storage-state -o 'jsonpath={.data.key} {.data.at}') \
        || { err "cannot read whether ${AIDC_K8S_USER}'s storage is open: the cluster did not answer: ${said}"; return 1; }
    at="${said#* }" key="${said%% *}"
    [[ "$at" =~ ^[0-9]+$ ]] || at=0
    if [ -n "$key" ] && [ $(($(date +%s) - at)) -gt "$K8S_STORAGE_STALE" ]; then
        err "cannot tell whether ${AIDC_K8S_USER}'s storage is open: the storage pod has said nothing for more than $((K8S_STORAGE_STALE / 60)) minutes. An admin looks at it (kubectl -n $(k8s_system_ns) get pods -l app=storage)"
        return 1
    fi
    case "$key" in
        open) ;;
        locked) err "${AIDC_K8S_USER}'s storage on the cluster is locked: aidc storage unlock${AIDC_ACT_AS_SWITCH:-}, then this again"; return 1 ;;
        *) err "${AIDC_K8S_USER}'s encrypted storage has no key yet: aidc storage setup --cluster${AIDC_ACT_AS_SWITCH:-}, then this again"; return 1 ;;
    esac
}

# k8s_stop_workloads <namespace> <annotation>, k8s_start_workloads <namespace> <annotation>: a user's
# sessions, git container and services all stopped, and started again as they were: how many of each
# ran is kept on them, in <annotation>. Stopping starts them again, and exits, when one cannot be
# stopped. Both can be run again.
_k8s_workloads() { k8s_kubectl -n "$1" get deployments,statefulsets -o json --request-timeout=20s; }
k8s_stop_workloads() {
    local ns="$1" ann="$2" all kind name n
    all=$(_k8s_workloads "$ns") || die "the cluster did not answer; nothing was stopped"
    while read -r kind name n; do
        [ -n "$kind" ] || continue
        k8s_kubectl -n "$ns" patch "$kind" "$name" --type=merge \
            -p "{\"metadata\":{\"annotations\":{\"${ann}\":\"${n}\"}},\"spec\":{\"replicas\":0}}" >/dev/null \
            || { k8s_start_workloads "$ns" "$ann"; die "could not stop ${name}; started again what was stopped"; }
    done <<<"$(printf '%s' "$all" | jq -r '.items[] | select((.spec.replicas // 1) > 0) | "\(.kind | ascii_downcase) \(.metadata.name) \(.spec.replicas // 1)"')"
    k8s_kubectl -n "$ns" wait --for=delete pod --all --timeout=120s >/dev/null 2>&1 || true
}
k8s_start_workloads() {
    local ns="$1" ann="$2" all kind name n rc=0
    all=$(_k8s_workloads "$ns") || { err "the cluster did not answer: run this again to start what was stopped"; return 1; }
    while read -r kind name n; do
        [ -n "$kind" ] || continue
        k8s_kubectl -n "$ns" patch "$kind" "$name" --type=merge \
            -p "{\"metadata\":{\"annotations\":{\"${ann}\":null}},\"spec\":{\"replicas\":${n}}}" >/dev/null || { err "could not start ${name}"; rc=1; }
    done <<<"$(printf '%s' "$all" | jq -r --arg a "$ann" '.items[] | select(.metadata.annotations[$a] // "" | test("^[0-9]+$")) | "\(.kind | ascii_downcase) \(.metadata.name) \(.metadata.annotations[$a])"')"
    return "$rc"
}

# k8s_settings_ready <namespace> <command>: before a command sends settings to the cluster (the MCP
# server's, the broker's, the git container's): they are the ones that belong there. Returns 1,
# saying what to run, for a user whose settings are kept on the cluster when this machine's would
# be sent, or for another user who keeps none (this machine's are not theirs).
k8s_settings_ready() {
    local out
    if [ -n "${AIDC_ACT_AS:-}" ]; then
        [ "${AIDC_K8S_SETTINGS:-none}" = none ] || return 0
        err "${AIDC_ACT_AS} keeps no settings on the cluster, so there are none for $2 to use: make them first with aidc config global edit --user ${AIDC_ACT_AS}"
        return 1
    fi
    out=$(k8s_get "$1" configmap "$K8S_SETTINGS_CM" -o name) \
        || { err "cannot tell whether ${AIDC_K8S_USER}'s settings are kept on the cluster: ${out} (nothing was changed)"; return 1; }
    [ -z "$out" ] || { err "${AIDC_K8S_USER}'s settings are kept on the cluster, for everyone who works as ${AIDC_K8S_USER}, and this machine's config has kubernetes.user: ${AIDC_K8S_USER}, so $2 would replace them with its own: set kubernetes.user to a name of your own (or remove it), then add --user ${AIDC_K8S_USER}"; return 1; }
}

# k8s_load_settings: the kubernetes block into AIDC_K8S_* variables, with defaults.
#   AIDC_K8S_CONFIGURED     "true" when the block exists
#   AIDC_K8S_CONTEXT        kubeconfig context ("" = kubectl's current context)
#   AIDC_K8S_KUBECONFIG     kubeconfig file ("" = KUBECONFIG or ~/.kube/config)
#   AIDC_K8S_PREFIX         prefix of every namespace aidc makes (default "aidc")
#   AIDC_K8S_USER           whose sessions these are (default: the login name)
#   AIDC_K8S_RUNTIME_CLASS  runtime class of session pods (default "sysbox-runc")
#   AIDC_K8S_STORAGE_CLASS  storage class of the user's disk (required: no default fits
#                           every cluster, and it must let several pods on a node share it)
#   AIDC_K8S_NODE_SELECTOR  JSON mapping added to session pods (default {})
#   AIDC_K8S_TOLERATIONS    JSON list added to session pods (default [])
#   AIDC_K8S_REGISTRY_PORT  the registry's port (default 5000)
#   AIDC_K8S_REGISTRY_PUSH  where the builder pushes (default the registry Service)
#   AIDC_K8S_USER_DISK_SIZE size of each user's disk (default 100Gi)
#   AIDC_K8S_SESSION_STORAGE_CLASS / _HOME_SIZE  each session's home volume, deleted with the
#                           session (default: storage_class, 50Gi)
#   AIDC_K8S_MCP_STATE_SIZE the user's MCP server's state claim (its store and access log; on the
#                           user's retained class; default 5Gi)
#   AIDC_K8S_SYNC_SIZE      Syncthing's claim (its identity and its index of the conversations;
#                           default 10Gi)
#   AIDC_K8S_TRANSCRIPTS_SIZE  the transcript mirror claim the MCP reads (manifests.sh,
#                           k8s_render_transcripts; on the session class; default 10Gi)
#   AIDC_K8S_CLAUDE_CONFIG_SIZE  the claim holding every session's Claude config dir, which the
#                           user's Claude account broker writes credentials into (manifests.sh,
#                           k8s_render_claude_config; on the session class; default 20Gi)
#   AIDC_K8S_GIT_STORE_SIZE the git container's private copies of GitHub repos (git-run claim,
#                           on the session class; default 10Gi)
#   AIDC_K8S_GIT_STORAGE_WARN  `aidc git status` warns when those copies and its bundles take
#                           more (git.storage_warn, as on Docker; else the 2.0 betas'
#                           kubernetes.git_storage_warn; default 1Gi). _KEY: the key it came from
#   AIDC_K8S_USER_TOKEN_TTL how long a kubeconfig `aidc user add|creds` issues is valid
#                           (default 720h; the API server may cap it)
#   AIDC_K8S_GIT_MODE       how the git container treats sessions' push and PR requests: ask
#                           (default: the user approves each) or rules (gitctl's rules decide);
#                           git.mode, as on Docker, else the 2.0 betas' kubernetes.git_mode.
#                           _KEY: the key it came from (what an error or aidc git status names)
#   AIDC_K8S_CPU_REQUEST / _MEMORY_REQUEST / _CPU_LIMIT / _MEMORY_LIMIT  session size (2 / 8Gi
#                           guaranteed, up to 16 / 32Gi: K8S-19)
#   AIDC_K8S_REGISTRY_STORAGE_CLASS / _SIZE  the registry's volume (default the user disk's
#                           class, 50Gi)
#   AIDC_K8S_REGISTRY_PULL  where the node pulls (default localhost:<port>, the registry's
#                           loopback host port: containerd pulls from localhost over plain HTTP
#                           with no node configuration)
#   AIDC_K8S_INGRESS_*      LAN pages (`aidc create --expose`, K8S-15; scripts/k8s/expose.sh):
#                           _DOMAIN the wildcard domain pages live under (no default: it is the
#                           user's, never aidc's), _CLASS the IngressClass, _TLS_SECRET a TLS
#                           Secret in the user's namespace or _CLUSTER_ISSUER a cert-manager
#                           ClusterIssuer (neither: the controller's default certificate),
#                           _CONTROLLER traefik | ingress-nginx | other (how a login is put in
#                           front; default from the IngressClass's spec.controller), _CONTROLLER_NS and _CONTROLLER_LABELS
#                           (JSON) the controller's pods, the only ones let in to an exposed port
# Returns 1, saying why on stderr, only when the settings of the user acted as cannot be read.
k8s_load_settings() {
    local cfg
    k8s_act_as || return 1
    cfg=$(_aidc_global_config_file)
    AIDC_K8S_CONFIGURED="false"
    if [ -n "$cfg" ] && [ "$(aidc_yq '.kubernetes | type' "$cfg" 2>/dev/null)" = "!!map" ]; then
        AIDC_K8S_CONFIGURED="true"
    fi
    AIDC_K8S_CONTEXT=$(_k8s_cfg '.kubernetes.context')
    AIDC_K8S_KUBECONFIG=$(_k8s_cfg '.kubernetes.kubeconfig')
    AIDC_K8S_KUBECONFIG=$(k8s_home_path "$AIDC_K8S_KUBECONFIG")
    AIDC_K8S_OWN_KUBECONFIG="$AIDC_K8S_KUBECONFIG" AIDC_K8S_OWN_CONTEXT="$AIDC_K8S_CONTEXT"
    k8s_admin_login || return 1
    AIDC_K8S_PREFIX=$(_k8s_cfg '.kubernetes.namespace_prefix')
    AIDC_K8S_PREFIX="${AIDC_K8S_PREFIX:-aidc}"
    AIDC_K8S_USER=$(_k8s_cfg '.kubernetes.user')
    AIDC_K8S_USER="${AIDC_K8S_USER:-$(id -un)}"
    AIDC_K8S_RUNTIME_CLASS=$(_k8s_cfg '.kubernetes.runtime_class')
    AIDC_K8S_RUNTIME_CLASS="${AIDC_K8S_RUNTIME_CLASS:-sysbox-runc}"
    AIDC_K8S_STORAGE_CLASS=$(_k8s_cfg '.kubernetes.storage_class')
    AIDC_K8S_NODE_SELECTOR=$(_k8s_cfg_json '.kubernetes.node_selector' '{}')
    AIDC_K8S_TOLERATIONS=$(_k8s_cfg_json '.kubernetes.tolerations' '[]')
    AIDC_K8S_REGISTRY_PORT=$(_k8s_cfg '.kubernetes.registry.port')
    AIDC_K8S_REGISTRY_PORT="${AIDC_K8S_REGISTRY_PORT:-5000}"
    AIDC_K8S_REGISTRY_PUSH=$(_k8s_cfg '.kubernetes.registry.push')
    AIDC_K8S_REGISTRY_PUSH="${AIDC_K8S_REGISTRY_PUSH:-registry.${AIDC_K8S_PREFIX}-system.svc.cluster.local:${AIDC_K8S_REGISTRY_PORT}}"
    AIDC_K8S_REGISTRY_STORAGE_CLASS=$(_k8s_cfg '.kubernetes.registry.storage_class')
    AIDC_K8S_REGISTRY_STORAGE_CLASS="${AIDC_K8S_REGISTRY_STORAGE_CLASS:-$AIDC_K8S_STORAGE_CLASS}"
    AIDC_K8S_REGISTRY_SIZE=$(_k8s_cfg '.kubernetes.registry.size')
    AIDC_K8S_REGISTRY_SIZE="${AIDC_K8S_REGISTRY_SIZE:-50Gi}"
    AIDC_K8S_USER_DISK_SIZE=$(_k8s_cfg '.kubernetes.user_disk_size')
    AIDC_K8S_USER_DISK_SIZE="${AIDC_K8S_USER_DISK_SIZE:-100Gi}"
    AIDC_K8S_SESSION_STORAGE_CLASS=$(_k8s_cfg '.kubernetes.session_storage_class')
    AIDC_K8S_SESSION_STORAGE_CLASS="${AIDC_K8S_SESSION_STORAGE_CLASS:-$AIDC_K8S_STORAGE_CLASS}"
    AIDC_K8S_HOME_SIZE=$(_k8s_cfg '.kubernetes.home_size'); AIDC_K8S_HOME_SIZE="${AIDC_K8S_HOME_SIZE:-50Gi}"
    AIDC_K8S_SCRATCH_SIZE=$(_k8s_cfg '.kubernetes.scratch_size'); AIDC_K8S_SCRATCH_SIZE="${AIDC_K8S_SCRATCH_SIZE:-100Gi}"
    AIDC_K8S_OWN_STORAGE="" K8S_SETTLED=""   # k8s_settle_storage says when the user's storage is their own
    AIDC_K8S_MCP_STATE_SIZE=$(_k8s_cfg '.kubernetes.mcp_state_size'); AIDC_K8S_MCP_STATE_SIZE="${AIDC_K8S_MCP_STATE_SIZE:-5Gi}"
    AIDC_K8S_SYNC_SIZE=$(_k8s_cfg '.kubernetes.sync_size'); AIDC_K8S_SYNC_SIZE="${AIDC_K8S_SYNC_SIZE:-10Gi}"
    AIDC_K8S_TRANSCRIPTS_SIZE=$(_k8s_cfg '.kubernetes.transcripts_size'); AIDC_K8S_TRANSCRIPTS_SIZE="${AIDC_K8S_TRANSCRIPTS_SIZE:-10Gi}"
    AIDC_K8S_CLAUDE_CONFIG_SIZE=$(_k8s_cfg '.kubernetes.claude_config_size'); AIDC_K8S_CLAUDE_CONFIG_SIZE="${AIDC_K8S_CLAUDE_CONFIG_SIZE:-20Gi}"
    AIDC_K8S_GIT_STORE_SIZE=$(_k8s_cfg '.kubernetes.git_store_size'); AIDC_K8S_GIT_STORE_SIZE="${AIDC_K8S_GIT_STORE_SIZE:-10Gi}"
    # The git settings are the top-level git: block's, on both backends; a config written for the
    # 2.0 betas has them as kubernetes.git_storage_warn and kubernetes.git_mode, still read when
    # the git: block does not set them.
    AIDC_K8S_GIT_STORAGE_WARN=$(_k8s_cfg '.git.storage_warn') AIDC_K8S_GIT_STORAGE_WARN_KEY=git.storage_warn
    if [ -z "$AIDC_K8S_GIT_STORAGE_WARN" ]; then
        AIDC_K8S_GIT_STORAGE_WARN=$(_k8s_cfg '.kubernetes.git_storage_warn')
        [ -z "$AIDC_K8S_GIT_STORAGE_WARN" ] || AIDC_K8S_GIT_STORAGE_WARN_KEY=kubernetes.git_storage_warn
    fi
    AIDC_K8S_GIT_STORAGE_WARN="${AIDC_K8S_GIT_STORAGE_WARN:-1Gi}"
    AIDC_K8S_GIT_MODE=$(_k8s_cfg '.git.mode') AIDC_K8S_GIT_MODE_KEY=git.mode
    if [ -z "$AIDC_K8S_GIT_MODE" ]; then
        AIDC_K8S_GIT_MODE=$(_k8s_cfg '.kubernetes.git_mode')
        [ -z "$AIDC_K8S_GIT_MODE" ] || AIDC_K8S_GIT_MODE_KEY=kubernetes.git_mode
    fi
    AIDC_K8S_GIT_MODE="${AIDC_K8S_GIT_MODE:-ask}"
    AIDC_K8S_GIT_ADMIN_MERGE=$(aidc_git_admin_merge) || AIDC_K8S_GIT_ADMIN_MERGE="!bad"
    AIDC_K8S_GIT_REPO_MODES=$(aidc_git_repo_modes) || AIDC_K8S_GIT_REPO_MODES="!bad"
    AIDC_K8S_GIT_ORCHESTRATOR=$(aidc_git_orchestrator) || AIDC_K8S_GIT_ORCHESTRATOR="!bad"
    AIDC_K8S_USER_TOKEN_TTL=$(_k8s_cfg '.kubernetes.user_token_ttl'); AIDC_K8S_USER_TOKEN_TTL="${AIDC_K8S_USER_TOKEN_TTL:-720h}"
    AIDC_K8S_CPU_REQUEST=$(_k8s_cfg '.kubernetes.cpu'); AIDC_K8S_CPU_REQUEST="${AIDC_K8S_CPU_REQUEST:-2}"
    AIDC_K8S_MEMORY_REQUEST=$(_k8s_cfg '.kubernetes.memory'); AIDC_K8S_MEMORY_REQUEST="${AIDC_K8S_MEMORY_REQUEST:-8Gi}"
    AIDC_K8S_CPU_LIMIT=$(_k8s_cfg '.kubernetes.cpu_limit'); AIDC_K8S_CPU_LIMIT="${AIDC_K8S_CPU_LIMIT:-16}"
    AIDC_K8S_MEMORY_LIMIT=$(_k8s_cfg '.kubernetes.memory_limit'); AIDC_K8S_MEMORY_LIMIT="${AIDC_K8S_MEMORY_LIMIT:-32Gi}"
    AIDC_K8S_REGISTRY_PULL=$(_k8s_cfg '.kubernetes.registry.pull')
    AIDC_K8S_REGISTRY_PULL="${AIDC_K8S_REGISTRY_PULL:-localhost:${AIDC_K8S_REGISTRY_PORT}}"
    AIDC_K8S_INGRESS_DOMAIN=$(_k8s_cfg '.kubernetes.ingress.domain')
    AIDC_K8S_INGRESS_CLASS=$(_k8s_cfg '.kubernetes.ingress.class')
    AIDC_K8S_INGRESS_TLS_SECRET=$(_k8s_cfg '.kubernetes.ingress.tls_secret')
    AIDC_K8S_INGRESS_CLUSTER_ISSUER=$(_k8s_cfg '.kubernetes.ingress.cluster_issuer')
    # The controller is never guessed from the class name: a class called "nginx" may be F5's
    # NGINX, which ignores ingress-nginx's login annotations. Unset, the IngressClass's own
    # spec.controller says which (k8s_ingress_controller_settle, when a page is made).
    AIDC_K8S_INGRESS_CONTROLLER=$(_k8s_cfg '.kubernetes.ingress.controller')
    AIDC_K8S_INGRESS_CONTROLLER_NS=$(_k8s_cfg '.kubernetes.ingress.controller_namespace')
    AIDC_K8S_INGRESS_CONTROLLER_LABELS=$(_k8s_cfg_json '.kubernetes.ingress.controller_labels' '')
    _k8s_ingress_controller_defaults
    export AIDC_K8S_CONFIGURED AIDC_K8S_CONTEXT AIDC_K8S_KUBECONFIG AIDC_K8S_PREFIX AIDC_K8S_USER \
        AIDC_K8S_RUNTIME_CLASS AIDC_K8S_STORAGE_CLASS AIDC_K8S_NODE_SELECTOR AIDC_K8S_TOLERATIONS \
        AIDC_K8S_REGISTRY_PORT AIDC_K8S_REGISTRY_PUSH AIDC_K8S_REGISTRY_PULL \
        AIDC_K8S_REGISTRY_STORAGE_CLASS AIDC_K8S_REGISTRY_SIZE AIDC_K8S_USER_DISK_SIZE \
        AIDC_K8S_SESSION_STORAGE_CLASS AIDC_K8S_HOME_SIZE AIDC_K8S_SCRATCH_SIZE AIDC_K8S_OWN_STORAGE AIDC_K8S_MCP_STATE_SIZE AIDC_K8S_SYNC_SIZE AIDC_K8S_TRANSCRIPTS_SIZE AIDC_K8S_CLAUDE_CONFIG_SIZE AIDC_K8S_GIT_STORE_SIZE AIDC_K8S_GIT_STORAGE_WARN AIDC_K8S_GIT_STORAGE_WARN_KEY AIDC_K8S_GIT_MODE AIDC_K8S_GIT_MODE_KEY AIDC_K8S_GIT_REPO_MODES AIDC_K8S_GIT_ADMIN_MERGE AIDC_K8S_GIT_ORCHESTRATOR AIDC_K8S_USER_TOKEN_TTL \
        AIDC_K8S_CPU_REQUEST AIDC_K8S_MEMORY_REQUEST \
        AIDC_K8S_CPU_LIMIT AIDC_K8S_MEMORY_LIMIT \
        AIDC_K8S_INGRESS_DOMAIN AIDC_K8S_INGRESS_CLASS AIDC_K8S_INGRESS_TLS_SECRET \
        AIDC_K8S_INGRESS_CLUSTER_ISSUER AIDC_K8S_INGRESS_CONTROLLER AIDC_K8S_INGRESS_CONTROLLER_NS \
        AIDC_K8S_INGRESS_CONTROLLER_LABELS
}

# _k8s_ingress_controller_defaults: where the controller's pods run, by its usual install (k3s
# puts Traefik in kube-system), unless the config names them.
_k8s_ingress_controller_defaults() {
    case "$AIDC_K8S_INGRESS_CONTROLLER" in
        traefik)
            AIDC_K8S_INGRESS_CONTROLLER_NS="${AIDC_K8S_INGRESS_CONTROLLER_NS:-kube-system}"
            AIDC_K8S_INGRESS_CONTROLLER_LABELS="${AIDC_K8S_INGRESS_CONTROLLER_LABELS:-{\"app.kubernetes.io/name\":\"traefik\"\}}" ;;
        ingress-nginx)
            AIDC_K8S_INGRESS_CONTROLLER_NS="${AIDC_K8S_INGRESS_CONTROLLER_NS:-ingress-nginx}"
            AIDC_K8S_INGRESS_CONTROLLER_LABELS="${AIDC_K8S_INGRESS_CONTROLLER_LABELS:-{\"app.kubernetes.io/name\":\"ingress-nginx\"\}}" ;;
    esac
}

# k8s_ingress_controller_settle: AIDC_K8S_INGRESS_CONTROLLER from the config, or else from the
# IngressClass's spec.controller, matched exactly: k8s.io/ingress-nginx is ingress-nginx,
# traefik.io/ingress-controller is Traefik, anything else (F5 NGINX's nginx.org/ingress-controller
# among them) is "other". Returns 1, saying why on stderr, for a controller value aidc does not
# know or an IngressClass it could not read.
k8s_ingress_controller_settle() {
    local c
    case "$AIDC_K8S_INGRESS_CONTROLLER" in
        traefik|ingress-nginx|other) _k8s_ingress_controller_defaults; return 0 ;;
        nginx) printf 'kubernetes.ingress.controller: nginx is ambiguous: say ingress-nginx (the Kubernetes project'"'"'s controller) or other (F5 NGINX and the rest)\n' >&2; return 1 ;;
        '') ;;
        *) printf 'kubernetes.ingress.controller %s: expected traefik, ingress-nginx or other\n' "'$AIDC_K8S_INGRESS_CONTROLLER'" >&2; return 1 ;;
    esac
    [ -n "$AIDC_K8S_INGRESS_CLASS" ] || return 0
    if ! c=$(k8s_kubectl get ingressclass "$AIDC_K8S_INGRESS_CLASS" -o jsonpath='{.spec.controller}' \
            --request-timeout=10s </dev/null 2>&1); then
        printf 'cannot read IngressClass %s to tell its controller (%s): set kubernetes.ingress.controller in your config\n' \
            "$AIDC_K8S_INGRESS_CLASS" "$(printf '%s' "$c" | tail -n1)" >&2
        return 1
    fi
    case "$c" in
        k8s.io/ingress-nginx) AIDC_K8S_INGRESS_CONTROLLER=ingress-nginx ;;
        traefik.io/ingress-controller) AIDC_K8S_INGRESS_CONTROLLER=traefik ;;
        *) AIDC_K8S_INGRESS_CONTROLLER=other ;;
    esac
    _k8s_ingress_controller_defaults
}

# The admin's login (K8S-32). A machine whose owner also looks after the cluster keeps two: its own in
# kubernetes.kubeconfig, for everything, and the cluster admin's in kubernetes.admin_kubeconfig (or a context
# of its own, kubernetes.admin_context), for what only an admin may do. A script that does such work calls
# k8s_as_admin before k8s_require; no other uses it (aidc k8s check asks what it may do). With neither set, as before: one login.
# AIDC_K8S_OWN_LOGIN holds a command to the machine's own login (a login renewing itself).
k8s_as_admin() { [ -n "${AIDC_K8S_OWN_LOGIN:-}" ] || AIDC_K8S_AS_ADMIN=1; }

# k8s_admin_login: for a script that asked for it, puts the admin's login in place of the machine's own, and says
# so once a command. K8S_ADMIN_LOGIN is its file, for any script: 1 when only its context is set, "" for none.
k8s_admin_login() {
    local kc ctx
    kc=$(_k8s_cfg '.kubernetes.admin_kubeconfig') ctx=$(_k8s_cfg '.kubernetes.admin_context')
    kc=$(k8s_home_path "$kc")
    K8S_ADMIN_LOGIN="${kc:-${ctx:+1}}"
    [ -n "${AIDC_K8S_AS_ADMIN:-}" ] && [ -n "$K8S_ADMIN_LOGIN" ] || return 0
    # Said here, by the setting's name: further on it reads as a cluster that is too old, or not set up.
    if [ -n "$kc" ] && [ ! -r "$kc" ]; then
        err "kubernetes.admin_kubeconfig names ${kc}, which is not there or cannot be read; nothing was done"; return 1
    fi
    AIDC_K8S_KUBECONFIG="${kc:-$AIDC_K8S_KUBECONFIG}" AIDC_K8S_CONTEXT="$ctx"
    if [ -n "$ctx" ] && ! k8s_kubectl config get-contexts -o name 2>/dev/null | grep -xF -- "$ctx" >/dev/null; then
        err "kubernetes.admin_context names ${ctx}, which is not in ${AIDC_K8S_KUBECONFIG:-your kubeconfig}; nothing was done"; return 1
    fi
    [ -z "${AIDC_K8S_ADMIN_SAID:-}" ] || return 0
    info "using the cluster admin's login (${kc:-context ${ctx}})"
    export AIDC_K8S_ADMIN_SAID=1
}

# k8s_kubectl <args...>: kubectl against the configured cluster. kubectl's own log lines
# ("E0101 08:38:31 51206 memcache.go:381] ...", one for each of its tries) are left out of what it
# says on stderr: its last line says the same in words. A command that streams or is typed into
# keeps its stderr as it comes.
k8s_kubectl() {
    local opts=() arg said rc=0
    [ -n "${AIDC_K8S_KUBECONFIG:-}" ] && opts+=(--kubeconfig "$AIDC_K8S_KUBECONFIG")
    [ -n "${AIDC_K8S_CONTEXT:-}" ] && opts+=(--context "$AIDC_K8S_CONTEXT")
    for arg in "$@"; do
        case "$arg" in
            --) break ;;
            exec|attach|logs|port-forward|cp|run|debug|proxy|wait|rollout|edit|-w|--watch|--watch=true)
                kubectl ${opts[@]+"${opts[@]}"} "$@"; return ;;
        esac
    done
    { said=$(kubectl ${opts[@]+"${opts[@]}"} "$@" 2>&1 >&3 3>&-) || rc=$?; } 3>&1
    [ -z "$said" ] || printf '%s\n' "$said" | k8s_plain_errors >&2
    return "$rc"
}

# k8s_plain_errors: kubectl's stderr without its log lines; the last one's own words when it said
# nothing else.
k8s_plain_errors() {
    awk '/^[EWIF][0-9][0-9][0-9][0-9] [0-9:.]+ +[0-9]+ [A-Za-z0-9_.-]+\.go:[0-9]+\] / { log_line = $0; next }
         { print; said = 1 }
         END { if (!said && log_line != "") { sub(/^[^]]*\] /, "", log_line); print log_line } }'
}

# k8s_has_vap: whether the cluster has ValidatingAdmissionPolicy (Kubernetes 1.30), which narrows
# what a user's credentials may do with a volume, an Ingress, a Service, a Secret or a Traefik
# Middleware (manifests.sh, k8s_render_user_shared).
k8s_has_vap() {
    # Asked up to three times: right after objects are made, one discovery answer can come back
    # incomplete, and a single stale reply must not stop a user's setup half way.
    local i
    for i in 1 2 3; do
        if k8s_kubectl api-resources --api-group=admissionregistration.k8s.io -o name 2>/dev/null \
                | grep '^validatingadmissionpolicies' >/dev/null; then
            return 0
        fi
        [ "$i" = 3 ] || sleep "${AIDC_K8S_DISCOVERY_RETRY_SLEEP:-2}"
    done
    return 1
}

# K8S_NO_VAP_WHY: why no user credentials are issued on a cluster without it (aidc user add and
# creds refuse with it; aidc k8s check reports it missing). RBAC grants a verb
# on a kind, not on what the object says: without the policies a user's Service could take
# another namespace's traffic (externalIPs, CVE-2020-8554) or open a node port or load balancer,
# an Ingress could serve another user's page names, a Middleware could make the ingress
# controller call any address, and a Secret could be a token that never expires.
# shellcheck disable=SC2034  # used by the scripts that source this
K8S_NO_VAP_WHY="this cluster has no ValidatingAdmissionPolicy (Kubernetes 1.30 or later): without it nothing holds a user's Services, Ingresses, login Middlewares, Secrets and volumes to their own namespace, so aidc issues no user credentials here; upgrade the cluster to Kubernetes 1.30 or later"

# k8s_valid_domain <name>: 0 when <name> is a domain name of lowercase DNS labels (two or more).
k8s_valid_domain() {
    printf '%s' "$1" | grep -E '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' >/dev/null
}

# Names. A namespace name is a DNS label: at most 63 characters of [a-z0-9-].
k8s_system_ns()  { printf '%s-system' "$AIDC_K8S_PREFIX"; }
k8s_user_ns()    { printf '%s-u-%s' "$AIDC_K8S_PREFIX" "${1:-$AIDC_K8S_USER}"; }

# k8s_valid_label <value>: 0 when <value> can be part of a namespace name.
k8s_valid_label() {
    printf '%s' "$1" | grep -E '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$' >/dev/null && [ "${#1}" -le 63 ]
}

# k8s_token_times <token>: "<issued> <ends> <whose>" (epoch seconds; 0 for a time it does not
# give) from what a service account's token says of itself, or return 1 for one that says no end.
k8s_token_times() {
    local p
    p=$(printf '%s' "$1" | cut -s -d. -f2 | tr '_-' '/+')
    case $(( ${#p} % 4 )) in 2) p="${p}==" ;; 3) p="${p}=" ;; esac
    printf '%s' "$p" | base64 -d 2>/dev/null \
        | jq -er 'select(.exp | type == "number") | "\(.iat // 0 | floor) \(.exp | floor) \(.sub // "-")"' 2>/dev/null
}

# k8s_when <epoch seconds>: that time in UTC, in words (GNU's date or macOS's).
k8s_when() { date -u -d "@$1" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || date -u -r "$1" '+%Y-%m-%d %H:%M UTC'; }

# k8s_login_file: the kubeconfig in use: aidc's setting, else kubectl's own choice.
k8s_login_file() {
    local f="${AIDC_K8S_KUBECONFIG:-${KUBECONFIG:-$HOME/.kube/config}}"
    printf '%s' "${f%%:*}"
}

# k8s_login_whose <kubeconfig> <context>: the name its token gives for whose it is; returns 1 for none.
k8s_login_whose() {
    local times
    times=$(k8s_token_times "$(AIDC_K8S_KUBECONFIG="$1" AIDC_K8S_CONTEXT="$2"; k8s_login_token)") || return 1
    printf '%s' "${times##* }"
}

# k8s_login_for <user>: the login this machine's everyday commands use for that user's area, as "<file>\t<whose>"
# (the token's own name for it), whatever login the command itself uses; returns 1 for none. Only one that
# aidc user creds can replace where it is: the user's or a person's of theirs, under the context name
# aidc gives it. The one reader of that question: what writes a login and what says how to mend one must agree.
k8s_login_for() {
    local ns f ctx whose
    ns=$(k8s_user_ns "$1")
    for f in own kept; do
        if [ "$f" = own ]; then
            [ "${AIDC_K8S_USER:-}" = "$1" ] || continue
            f="${AIDC_K8S_OWN_KUBECONFIG:-${KUBECONFIG:-$HOME/.kube/config}}" f="${f%%:*}" ctx="${AIDC_K8S_OWN_CONTEXT:-}"
            [ -f "$f" ] || continue
            ctx="${ctx:-$(aidc_yq '.["current-context"] // ""' "$f" 2>/dev/null)}"
        else
            f=$(k8s_user_kubeconfig "$1") ctx="$ns"
        fi
        [ -f "$f" ] && [ "$ctx" = "$ns" ] || continue
        whose=$(k8s_login_whose "$f" "$ctx") || continue
        case "$whose" in "system:serviceaccount:${ns}:aidc-user"|"system:serviceaccount:${ns}:aidc-user-"*) printf '%s\t%s' "$f" "$whose"; return 0 ;; esac
    done
    return 1
}

# k8s_login_token: the token the kubeconfig in use logs in with; nothing for any other kind of login.
k8s_login_token() {
    local f
    f=$(k8s_login_file)
    [ -f "$f" ] && [ -r "$f" ] || return 0
    CTX="${AIDC_K8S_CONTEXT:-}" aidc_yq '(strenv(CTX) | select(. != "")) // .["current-context"] as $c
        | (.contexts[] | select(.name == $c) | .context.user) as $u
        | .users[] | select(.name == $u) | .user.token // ""' "$f" 2>/dev/null || true
}

# k8s_login_renew <whose>: the command that issues this login again (aidc user creds), or nothing
# for a login aidc did not make. <whose> is the token's own name for it (K8S_USER_SA in
# manifests.sh, which not every command loads).
k8s_login_renew() {
    local rest person=""
    rest="${1#"system:serviceaccount:${AIDC_K8S_PREFIX:-aidc}-u-"}"
    [ "$rest" != "$1" ] || return 0
    case "${rest#*:}" in
        aidc-user) ;;
        aidc-user-*) person=" --for ${rest#*:aidc-user-}" ;;
        *) return 0 ;;
    esac
    printf 'aidc user creds %s%s' "${rest%%:*}" "$person"
}

# k8s_login_fix: what to run for a login that is missing, ended or refused, to stderr: always the one
# line, aidc login, which does what can be done from here and says the rest (scripts/login.py). Not for
# the cluster admin's own login: aidc did not make it, and cannot.
k8s_login_fix() {
    if [ -n "${AIDC_K8S_AS_ADMIN:-}" ] && [ -n "${K8S_ADMIN_LOGIN:-}" ]; then
        info "It is the cluster admin's: put a new kubeconfig there, from whoever gave you this one"
    else info "$(k8s_login_line)"; fi
}
k8s_login_line() { printf 'Log in again: aidc login %s%s' "${AIDC_CONNECTION:-cluster}" "${AIDC_USER_ASKED:+ --user ${AIDC_USER_ASKED}}"; }

# k8s_login_soon <issued> <ends> <now>: whether a login ends soon: in a week, or the last quarter of a
# shorter one.
k8s_login_soon() {
    local soon=604800
    if [ "$1" -gt 0 ] && [ $(( ($2 - $1) / 4 )) -lt "$soon" ]; then soon=$(( ($2 - $1) / 4 )); fi
    [ $(( $2 - $3 )) -lt "$soon" ]
}

# k8s_login_renew_self <issued> <ends> <whose>: the login in use issued again in its own file, for as
# long as it was made for; says so, or returns 1. Not one made for a week or less: whoever chose
# that meant it to end. Nor one aidc did not make, or whose context has another name than aidc
# gives it: aidc user creds would write beside it, and this one would still end.
k8s_login_renew_self() {
    local f name rest ctx times
    [ "$1" -gt 0 ] && [ $(( $2 - $1 )) -gt 604800 ] && [ -n "$(k8s_login_renew "$3")" ] || return 1
    f=$(k8s_login_file)
    rest="${3#"system:serviceaccount:"}" name="${3#"system:serviceaccount:${AIDC_K8S_PREFIX:-aidc}-u-"}"
    ctx="${AIDC_K8S_CONTEXT:-$(aidc_yq '.["current-context"] // ""' "$f" 2>/dev/null)}"
    [ "$ctx" = "${rest%%:*}" ] && [ -w "$f" ] || return 1
    # Asked first, briefly: a cluster that is away must not hold the command up.
    k8s_kubectl auth whoami --request-timeout=5s >/dev/null 2>&1 || return 1
    AIDC_K8S_LOGIN_QUIET=1 AIDC_K8S_OWN_LOGIN=1 bash "$AIDC_SCRIPTS/k8s/user-creds.sh" "${name%%:*}" --out "$f" --duration "$(( $2 - $1 ))s" \
        >/dev/null 2>&1 </dev/null || return 1
    times=$(k8s_token_times "$(k8s_login_token)") && [ -n "$times" ] || return 1
    times="${times#* }" times="${times%% *}"
    [ "$times" -gt "$2" ] || return 1
    info "renewed your login to $(k8s_conn): it now ends on $(k8s_when "$times")"
}

# k8s_login_ok: whether the login in use is still in date, read from its own file, with no call to
# the cluster. One that ended is said, with how to fix it (return 1): kubectl only says "the server
# has asked for the client to provide credentials". One that ends soon (a week, or the last
# quarter of a shorter one) is renewed (k8s_login_renew_self), or said when it cannot be: tried once a
# day, and not at all with AIDC_K8S_LOGIN_QUIET set. Any other kind of login passes. K8S_LOGIN_ENDED tells a caller of k8s_load_settings why that failed.
k8s_login_ok() {
    local token times from ends whose now said
    if [ -n "${AIDC_K8S_KUBECONFIG:-}" ] && [ ! -e "$AIDC_K8S_KUBECONFIG" ]; then
        err "you are not logged in to $(k8s_conn): there is no ${AIDC_K8S_KUBECONFIG}"
        k8s_login_fix
        K8S_LOGIN_ENDED=1
        return 1
    fi
    token=$(k8s_login_token)
    [ -n "$token" ] && times=$(k8s_token_times "$token") && [ -n "$times" ] || return 0
    read -r from ends whose <<<"$times"
    now=$(date +%s)
    if [ "$ends" -le "$now" ]; then
        err "your login to $(k8s_conn) ended on $(k8s_when "$ends") ($(k8s_login_file))"
        k8s_login_fix
        # shellcheck disable=SC2034  # session-where.sh reads it
        K8S_LOGIN_ENDED=1
        return 1
    fi
    k8s_login_soon "$from" "$ends" "$now" && [ -z "${AIDC_K8S_LOGIN_QUIET:-}" ] || return 0
    # Kept in a file: one aidc command is many processes, and each would say it again.
    said="${AIDC_CONNECTION_STATE:-${XDG_STATE_HOME:-${HOME}/.local/state}/aidc}/login-ends-said"
    if [ "$(cat "$said" 2>/dev/null)" != "$(date +%F) ${ends}" ]; then
        { mkdir -p "${said%/*}" && printf '%s %s\n' "$(date +%F)" "$ends" > "$said"; } 2>/dev/null || true
        if k8s_login_renew_self "$from" "$ends" "$whose"; then return 0; fi
        info "your login to $(k8s_conn) ends on $(k8s_when "$ends"). $(k8s_login_line)"
    fi
}

# k8s_login_refused <what kubectl said>: whether the cluster refused the login itself (revoked, say);
# when it did, says so and how to fix it, to stderr.
k8s_login_refused() {
    case "$1" in *"must be logged in"*|*"provide credentials"*|*Unauthorized*) ;; *) return 1 ;; esac
    err "$(k8s_conn) refused your login: it was revoked or replaced ($(k8s_login_file))"
    k8s_login_fix
}

# k8s_no_sessions_why <namespace> <what kubectl said>: why the sessions there could not be read, to
# stderr: a login the cluster refuses, or no answer, in kubectl's own last words.
k8s_no_sessions_why() {
    ! k8s_login_refused "$2" || return 0
    err "$(k8s_conn) did not answer; its sessions are unknown ($1)"
    [ -z "$2" ] || info "kubectl says: $(printf '%s\n' "$2" | tail -n 1)"
}

# k8s_require: the tools and settings every Kubernetes verb needs, and a login that is in date; prints
# what is missing to stderr and returns 1. A missing or ended login can be made there and then, when
# someone is at the terminal (lib/connections.sh), and the command goes on.
k8s_require() {
    _k8s_require && return 0
    [ -n "${K8S_LOGIN_ENDED:-}" ] && [ -z "${AIDC_K8S_LOGIN_QUIET:-}" ] || return 1
    [ -z "${AIDC_K8S_AS_ADMIN:-}" ] || [ -z "${K8S_ADMIN_LOGIN:-}" ] || return 1
    aidc_login_offer "${AIDC_CONNECTION:-cluster}" || return 1
    K8S_LOGIN_ENDED=""
    _k8s_require
}
_k8s_require() {
    local bad=0
    command -v kubectl >/dev/null 2>&1 || { err "kubectl not found on PATH"; bad=1; }
    _aidc_has_yq || { err "yq not found on PATH (the settings of a cluster are read with it)"; bad=1; }
    [ "$bad" = 0 ] || return 1
    k8s_load_settings || return 1
    if [ "$AIDC_K8S_CONFIGURED" != "true" ]; then
        err "no kubernetes block in $(_aidc_global_config_file || true) (see docs/guide/kubernetes.md)"
        return 1
    fi
    k8s_valid_label "$AIDC_K8S_PREFIX" || { err "kubernetes.namespace_prefix '${AIDC_K8S_PREFIX}' is not a DNS label"; bad=1; }
    k8s_valid_label "$AIDC_K8S_USER" || { err "kubernetes.user '${AIDC_K8S_USER}' is not a DNS label"; bad=1; }
    [ -n "$AIDC_K8S_STORAGE_CLASS" ] || { err "kubernetes.storage_class is not set"; bad=1; }
    aidc_git_mode_ok "$AIDC_K8S_GIT_MODE" || { err "${AIDC_K8S_GIT_MODE_KEY} '${AIDC_K8S_GIT_MODE}' is not ask, own-branch or rules"; bad=1; }
    [ "$AIDC_K8S_GIT_REPO_MODES" != "!bad" ] || { err "git.repo_modes: a map of owner/name to ask, own-branch or rules ($(aidc_git_repo_settings_file))"; bad=1; }
    [ "$AIDC_K8S_GIT_ADMIN_MERGE" != "!bad" ] || { err "git.admin_merge: a list of owner/name ($(aidc_git_repo_settings_file))"; bad=1; }
    [ "$AIDC_K8S_GIT_ORCHESTRATOR" != "!bad" ] || { err "git.orchestrator_approve: true or false"; bad=1; }
    if [ "$bad" != 0 ]; then
        [ -z "${AIDC_CONNECTION_DIR:-}" ] || info "the settings of ${AIDC_CONNECTION} are in ${AIDC_CONNECTION_DIR}/settings.yaml, with no kubernetes: before them"
        return 1
    fi
    k8s_login_ok
}

# Session size (K8S-19). Quantities are checked here, before anything is rendered: a manifest
# with a bad one is refused by the API server half way through a create.
# k8s_cpu_milli / k8s_memory_bytes <quantity>: millicores / bytes, or return 1 (lib/quantity.sh,
# the grammar Docker's create takes too, so a size means the same on both backends).
k8s_cpu_milli() { aidc_cpu_milli "$@"; }
k8s_memory_bytes() { aidc_memory_bytes "$@"; }
# k8s_check_size: AIDC_K8S_CPU_REQUEST / _MEMORY_REQUEST / _CPU_LIMIT / _MEMORY_LIMIT are
# quantities and each request is at most its limit; prints why to stderr and returns 1 when not.
k8s_check_size() {
    local rq lm what word req_var lim_var fn bad=0
    for what in CPU MEMORY; do
        req_var="AIDC_K8S_${what}_REQUEST" lim_var="AIDC_K8S_${what}_LIMIT" fn=k8s_cpu_milli word=cpu
        [ "$what" = MEMORY ] && fn=k8s_memory_bytes word=memory
        if ! rq=$("$fn" "${!req_var}"); then
            printf '[aidc] error: %s request %s is not a quantity (e.g. %s)\n' "$word" "${!req_var}" \
                "$([ "$what" = CPU ] && echo '2, 1.5 or 500m' || echo '8Gi or 512Mi')" >&2; bad=1; continue
        fi
        if ! lm=$("$fn" "${!lim_var}"); then
            printf '[aidc] error: %s limit %s is not a quantity\n' "$word" "${!lim_var}" >&2; bad=1; continue
        fi
        if awk -v a="$rq" -v b="$lm" 'BEGIN { exit !(a > b) }'; then
            printf '[aidc] error: the %s request (%s) is above its limit (%s)\n' "$word" "${!req_var}" "${!lim_var}" >&2; bad=1
        fi
    done
    [ "$bad" = 0 ]
}

# The images `aidc k8s build` pushed from this machine, by digest. The tags are aidc's version,
# so a build with --force pushes new content under a tag a running Deployment already names;
# only the digest tells the two apart. One line per name of the cluster and image:
#   <cluster name> <registry path:tag> <digest>
# in ${XDG_STATE_HOME:-~/.local/state}/aidc/k8s-images. aidc mcp start reads its image's line
# (mcp.sh). The registry is reachable from the cluster only, so start cannot ask it; the
# cluster is named by what the builder's kubeconfig and a user's can both say about it, without
# rights in it (k8s_cluster_ids): its API server URL, and the certificate authority it is
# trusted by. The two kubeconfigs may name different addresses for the same API server (a
# load balancer, a tunnel, 127.0.0.1), and then the CA still matches. A build made on another
# machine leaves no line here.
k8s_images_record_file() { printf '%s/aidc/k8s-images' "${XDG_STATE_HOME:-${HOME}/.local/state}"; }

# k8s_cluster_server: the API server URL of the configured kubeconfig context ("" when it
# cannot be read).
k8s_cluster_server() {
    k8s_kubectl config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null || true
}

# k8s_cluster_ca_id: "ca-sha256:<hex>", the SHA-256 of the configured context's cluster CA
# certificate (inline data, or the file it names: --flatten reads it in) with its whitespace
# taken out; "" when the kubeconfig names none (insecure-skip-tls-verify) or it cannot be read.
k8s_cluster_ca_id() {
    local data sum
    data=$(k8s_kubectl config view --minify --flatten \
        -o 'jsonpath={.clusters[0].cluster.certificate-authority-data}' 2>/dev/null) || return 0
    [ -n "$data" ] || return 0
    if command -v sha256sum >/dev/null 2>&1; then
        sum=$(printf '%s' "$data" | base64 -d 2>/dev/null | tr -d ' \t\r\n' | sha256sum | cut -c1-64)
    else
        sum=$(printf '%s' "$data" | base64 -d 2>/dev/null | tr -d ' \t\r\n' | shasum -a 256 | cut -c1-64)
    fi
    # The hash of nothing is no CA (data that does not decode).
    case "$sum" in ""|e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855) return 0 ;; esac
    printf 'ca-sha256:%s\n' "$sum"
}

# k8s_cluster_ids: the configured cluster's names, one a line: its API server URL, then its CA's
# (k8s_cluster_ca_id). Nothing when the kubeconfig says neither.
k8s_cluster_ids() {
    local server
    server=$(k8s_cluster_server)
    [ -z "$server" ] || printf '%s\n' "$server"
    k8s_cluster_ca_id
}

# k8s_image_digest <registry path:tag>: the digest recorded for it on this cluster, under any of
# the cluster's names (the newest line when several match), "" when none. The kubeconfig is read
# only when some cluster has a record of the image.
k8s_image_digest() {
    local f ids
    f=$(k8s_images_record_file)
    [ -f "$f" ] && awk -v t="$1" '$2 == t { found = 1 } END { exit !found }' "$f" || return 0
    ids=$(k8s_cluster_ids)
    [ -n "$ids" ] || return 0
    printf '%s\n' "$ids" | awk -v t="$1" 'NR == FNR { if ($1 != "") id[$1] = 1; next }
        ($1 in id) && $2 == t { d = $3 } END { if (d != "") print d }' - "$f"
}

# k8s_image_digest_set <cluster names> <registry path:tag> <digest>: records it under each name
# (one a line, k8s_cluster_ids), replacing that image's lines under them; an empty <digest>
# removes them. Returns 1, saying why on stderr, when the record cannot be written.
k8s_image_digest_set() {
    local f tmp
    f=$(k8s_images_record_file)
    [ -n "$1" ] || { printf '[aidc] error: no name of the cluster to record %s under\n' "$2" >&2; return 1; }
    mkdir -p "$(dirname "$f")" || { printf '[aidc] error: cannot make %s\n' "$(dirname "$f")" >&2; return 1; }
    tmp=$(mktemp "${f}.XXXXXX") || { printf '[aidc] error: cannot write %s\n' "$f" >&2; return 1; }
    { [ ! -f "$f" ] || printf '%s\n' "$1" | awk -v t="$2" 'NR == FNR { if ($1 != "") id[$1] = 1; next }
          !(($1 in id) && $2 == t)' - "$f"
      [ -z "$3" ] || printf '%s\n' "$1" | awk -v t="$2" -v d="$3" '$1 != "" { print $1, t, d }'; } > "$tmp" \
        && mv -f "$tmp" "$f" \
        || { rm -f "$tmp"; printf '[aidc] error: cannot write %s\n' "$f" >&2; return 1; }
}

# k8s_kubeconfig_api_ip: the API server's IPv4 address as this machine's kubeconfig reaches it
# ("" when it cannot tell): what this machine connects to, so the route to it is the one the
# cluster answers along (kubernetes.api_endpoints are the addresses pods use, not this machine).
k8s_kubeconfig_api_ip() {
    local server hostport host
    server=$(k8s_kubectl config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null) || return 0
    hostport="${server#*://}"; hostport="${hostport%%/*}"
    case "$hostport" in \[*|"") return 0 ;; *:*) host="${hostport%:*}" ;; *) host="$hostport" ;; esac
    aidc_egress_resolve "$host" 2>/dev/null || true
    return 0
}

# k8s_cluster_side_ip <ipv4>: the address the cluster reaches <ipv4> at, in K8S_CLUSTER_SIDE_IP
# (set, not printed: called in this shell, so K8S_CLUSTER_SIDE is the caller's). An address of
# this machine's own (a name resolved here to it) is replaced by the one this machine sends from
# to reach the API server: a machine on several networks resolves its own names to one the
# cluster may have no route to (found 2026-12-03: a machine's LAN address, the callback and a
# session's relay to it timing out). K8S_CLUSTER_SIDE says what happened: "" (not this machine's,
# or already the one), moved, or unread (this machine's, but the route could not be read; kept).
# The one rule for every address the cluster is sent to on this machine's word (the MCP server's
# callback, a session's egress relay).
k8s_cluster_side_ip() {
    local ip="$1" api_ip src=""
    K8S_CLUSTER_SIDE="" K8S_CLUSTER_SIDE_IP="$1"
    # This machine: one of its addresses, or loopback (a name in /etc/hosts for this machine, as
    # 127.0.1.1 is on Debian and Ubuntu, found live 2026-12-04).
    if case "$ip" in 127.*) true ;; *) false ;; esac || aidc_local_ipv4s | grep -xF "$ip" >/dev/null; then
        api_ip=$(k8s_kubeconfig_api_ip)
        [ -z "$api_ip" ] || src=$(aidc_route_src "$api_ip")
        if [ -z "$src" ]; then
            K8S_CLUSTER_SIDE=unread
        elif [ "$src" != "$ip" ] && aidc_egress_is_ipv4 "$src"; then
            # shellcheck disable=SC2034  # read by the caller (mcp.sh, session-egress.sh)
            case "$src" in 127.*) ;; *) K8S_CLUSTER_SIDE=moved K8S_CLUSTER_SIDE_IP="$src" ;; esac
        fi
    fi
    return 0
}

# k8s_is_cluster_user: true when this machine's kubeconfig is a cluster user's, which may not run
# pods in the system namespace (the registry and its builds are the admin's). An answer the
# cluster does not give is not "user": the caller goes on as the admin would, and that step says
# what fails. The one test of it (aidc k8s build, aidc images prune, aidc mcp start).
k8s_is_cluster_user() {
    [ "$(k8s_kubectl auth can-i create pods -n "$(k8s_system_ns)" 2>/dev/null)" = no ]
}

# k8s_get <namespace> <kubectl get args...>: the backend's one reader for a cluster object whose
# absence is an answer. Prints the answer and returns 0, with "" for an object that is not there
# (--ignore-not-found); when kubectl fails (the cluster did not answer, no rights, a timeout),
# prints kubectl's last stderr line instead and returns 2, so a failed read is never "not
# there". kubectl's stderr is kept apart from the answer: a warning on a read that worked must
# not read as a value. Use it as an assignment, so a caller's set -e or || sees the failure:
#   v=$(k8s_get "$ns" pvc disk -o jsonpath='{.status.phase}') || die "...: the cluster did not answer (${v})"
k8s_get() {
    local ns="$1" out errf rc=0
    shift
    errf=$(mktemp) || { printf 'cannot make a temporary file'; return 2; }
    out=$(k8s_kubectl -n "$ns" get "$@" --ignore-not-found --request-timeout=10s 2>"$errf" </dev/null) || rc=$?
    if [ "$rc" != 0 ]; then
        out=$(grep -v '^[[:space:]]*$' "$errf" | tail -n1)
        rm -f "$errf"
        printf '%s' "${out:-kubectl exited ${rc}}"
        return 2
    fi
    rm -f "$errf"
    printf '%s' "$out"
}

# The user's own one-replica Deployments (the MCP server, the Claude account broker, Syncthing)
# share these: their state, stop and logs.

# k8s_claim_use <namespace> <deployment> <container> <folder> <what> <warning>: a status line with how
# full the volume at <folder> is, and the warning from 80%. Nothing when it cannot be told.
k8s_claim_use() {
    local used
    used=$(k8s_kubectl -n "$1" exec "deployment/$2" -c "$3" -- df -P "$4" </dev/null 2>/dev/null) || return 0
    used=$(printf '%s\n' "$used" | awk 'NR == 2 { sub("%", "", $5); print $5 }')
    case "$used" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$used" -ge 80 ]; then printf '  %s: %s%% used (WARNING: %s)\n' "$5" "$used" "$6"
    else printf '  %s: %s%% used\n' "$5" "$used"; fi
}

# k8s_deployment_state <namespace> <name>: RUNNING, STARTING or NOT RUNNING (none, or scaled to
# nothing), from the Deployment; returns 2, saying why on stdout, when the cluster did not answer.
k8s_deployment_state() {
    local out
    out=$(k8s_get "$1" deployment "$2" -o 'jsonpath={.metadata.name}|{.spec.replicas}|{.status.readyReplicas}') \
        || { printf 'unknown (the cluster did not answer: %s)' "$out"; return 2; }
    case "$out" in
        ""|*"|0|"*) printf 'NOT RUNNING' ;;
        *"|"|*"|0") printf 'STARTING' ;;
        *) printf 'RUNNING' ;;
    esac
}

# k8s_deployment_stop <namespace> <app> [ingress]: its Deployment and NetworkPolicies (and its
# Ingress, when asked) removed, claims, Secrets and Services kept (and the server's way to a connection
# that is on, aidc/place: k8s_render_mcp_place), waiting for them to go.
k8s_deployment_stop() {
    if [ "${3:-}" = ingress ]; then
        k8s_kubectl -n "$1" delete deployment,networkpolicy,ingress -l "app=$2,!aidc/place" --wait=true >&2
    else
        k8s_kubectl -n "$1" delete deployment,networkpolicy -l "app=$2,!aidc/place" --wait=true >&2
    fi
}

# k8s_deployment_logs <namespace> <name> <container> [--follow|-f]: its log.
k8s_deployment_logs() {
    local follow=()
    case "${4:-}" in --follow|-f) follow=(-f) ;; "") ;; *) printf '[aidc] error: unknown flag: %s\n' "$4" >&2; return 2 ;; esac
    k8s_kubectl -n "$1" logs ${follow[@]+"${follow[@]}"} "deployment/$2" -c "$3"
}

# k8s_session_taint <namespace> <session>: "yes <flag json>", "no", or "unknown <why>", read
# from the session's policy sidecar. Only the flag file being absent is "no": a sidecar that
# cannot be asked is unknown, never clean.
k8s_session_taint() {
    local ns="$1" s="$2" proxy out
    proxy=$(k8s_get "$ns" pod -l "aidc/session=${s},app=proxy" -o name) \
        || { printf 'unknown (the cluster did not answer: %s)\n' "$proxy"; return 0; }
    proxy="${proxy%%$'\n'*}"
    [ -n "$proxy" ] || { printf 'unknown (no proxy pod)\n'; return 0; }
    if out=$(k8s_kubectl -n "$ns" exec "$proxy" -c policy -- \
            sh -c 'if [ -e /var/state/tainted ]; then printf "yes "; cat /var/state/tainted; else echo no; fi' \
            </dev/null 2>&1); then
        printf '%s\n' "$out"
    else
        printf 'unknown (the policy sidecar did not answer)\n'
    fi
}

# k8s_session_frozen <namespace> <session>: "yes <mark json>", "stalled <why json>" (the server
# tried and says what stops it), "no", or "unknown <why>": whether the user's MCP server froze the
# session (cut its egress; its marks are on the state claim, beside the taint flag). A sidecar
# that cannot be asked is unknown, never "not frozen".
k8s_session_frozen() {
    local ns="$1" s="$2" proxy out
    proxy=$(k8s_get "$ns" pod -l "aidc/session=${s},app=proxy" -o name) \
        || { printf 'unknown (the cluster did not answer: %s)\n' "$proxy"; return 0; }
    proxy="${proxy%%$'\n'*}"
    [ -n "$proxy" ] || { printf 'unknown (no proxy pod)\n'; return 0; }
    if out=$(k8s_kubectl -n "$ns" exec "$proxy" -c policy -- \
            sh -c 'if [ -e /var/state/frozen ]; then printf "yes "; cat /var/state/frozen; elif [ -e /var/state/freeze-trouble ]; then printf "stalled "; cat /var/state/freeze-trouble; else echo no; fi' \
            </dev/null 2>&1); then
        printf '%s\n' "$out"
    else
        printf 'unknown (the policy sidecar did not answer)\n'
    fi
}

# k8s_untainted <namespace> <session>: 0 when the session is clean; says why on stderr and returns
# 1 when it is tainted (it gets no new way out: SEC-06, a tainted session is never cleaned) or
# when its taint cannot be read (unknown is never clean).
k8s_untainted() {
    local t
    t=$(k8s_session_taint "$1" "$2")
    case "$t" in
        no) return 0 ;;
        yes*) printf '[aidc] error: %s is tainted: it gets no new way out (aidc kill %s, then aidc create)\n' "$2" "$2" >&2 ;;
        *) printf '[aidc] error: cannot tell whether %s is tainted: %s\n' "$2" "$t" >&2 ;;
    esac
    return 1
}

# k8s_session_lookup <namespace> <session>: prints "found", "absent" or "unknown <why>", and
# returns 0, 1 or 2 alike. A cluster that cannot be asked is never "no such session".
k8s_session_lookup() {
    local ns="$1" s="$2" out
    # The session's own workloads (dev, proxy; the git agent's): a relay of a half-removed
    # session is not the session.
    if ! out=$(k8s_kubectl -n "$ns" get deployment,statefulset -l "aidc/session=${s},app in (dev,proxy,git)" -o name \
            --request-timeout=10s 2>&1); then
        printf 'unknown (%s)\n' "$(printf '%s' "$out" | tail -n1)"
        return 2
    fi
    if [ -n "$out" ]; then printf 'found\n'; return 0; fi
    printf 'absent\n'
    return 1
}

# k8s_require_session <namespace> <session>: dies unless the session is there, saying which of
# "no such session" and "the cluster did not answer" it was.
k8s_require_session() {
    local where rc=0
    where=$(k8s_session_lookup "$1" "$2") || rc=$?
    case "$rc" in
        0) return 0 ;;
        1) die "no session '$2' in $1" ;;
        *) die "cannot tell whether session '$2' exists: the cluster did not answer: ${where#unknown }" ;;
    esac
}

# k8s_dev_pod_uid <namespace> <session>: the dev pod's uid now, "" when there is none; returns 2
# (kubectl's last line on stdout, as k8s_get) when the cluster did not answer. restart and
# upgrade stop then: an unknown old uid would let the old pod, still terminating with the ready
# marker in its log, pass for the new one.
k8s_dev_pod_uid() {
    k8s_get "$1" pod "${2}-dev-0" -o jsonpath='{.metadata.uid}'
}

# k8s_wait_dev_ready <namespace> <session> <old-uid> <seconds>: wait until the session's dev pod
# is a new one (its uid is not <old-uid>, and it is not being deleted) and has said it is ready
# (user-main's marker, AIDC_DEV_READY_MARKER, in its log: tmux and Claude are up). <old-uid> ""
# is a first start (create). A read that fails is "not yet". Returns 1 when it did not within
# <seconds>, saying where to look on stderr.
k8s_wait_dev_ready() {
    local ns="$1" s="$2" old="$3" end now uid gone
    end=$(( $(date +%s) + $4 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        if now=$(k8s_get "$ns" pod "${s}-dev-0" -o jsonpath='{.metadata.uid}|{.metadata.deletionTimestamp}'); then
            uid="${now%%|*}" gone="${now#*|}"
            [ "$gone" != "$now" ] || gone=""
            if [ -n "$uid" ] && [ "$uid" != "$old" ] && [ -z "$gone" ] \
                    && k8s_kubectl -n "$ns" logs "${s}-dev-0" -c dev --request-timeout=10s </dev/null 2>/dev/null \
                        | grep -F "$AIDC_DEV_READY_MARKER" >/dev/null; then
                return 0
            fi
        fi
        sleep 3
    done
    printf '[aidc] error: the dev pod of %s did not come back ready in %ss; see: kubectl -n %s describe pod %s-dev-0\n' \
        "$s" "$4" "$ns" "$s" >&2
    return 1
}

# k8s_git_pod <namespace>: the name of the user's git container pod (Running, not being
# deleted), and returns 0; prints "absent" and returns 1 when there is none; prints
# "unknown <why>" and returns 2 when the cluster cannot be asked. Never "absent" for a cluster
# that did not answer.
k8s_git_pod() {
    local ns="$1" out errf
    # stderr apart from the JSON: a kubectl warning on stdout's way would make it unreadable.
    errf=$(mktemp)
    if ! out=$(k8s_kubectl -n "$ns" get pod -l app=git --field-selector=status.phase=Running \
            -o json --request-timeout=10s 2>"$errf"); then
        printf 'unknown (%s)\n' "$(tail -n1 "$errf")"
        rm -f "$errf"
        return 2
    fi
    rm -f "$errf"
    # A pod being replaced (Recreate) is still Running until it is gone: skip it.
    out=$(printf '%s' "$out" | yq -p=json '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name' \
        2>/dev/null | grep -m1 . || true)
    if [ -n "$out" ]; then printf '%s\n' "$out"; return 0; fi
    printf 'absent\n'
    return 1
}

# k8s_github_slug <github-url|owner/name>: owner/name, from the forms a user copies from GitHub
# (https, ssh, git@, with or without .git); returns 1 when it is not a GitHub repo.
k8s_github_slug() {
    local slug="$1" name
    case "$slug" in
        https://github.com/*) slug="${slug#https://github.com/}" ;;
        git@github.com:*) slug="${slug#git@github.com:}" ;;
        ssh://git@github.com/*) slug="${slug#ssh://git@github.com/}" ;;
        *://*|*@*) return 1 ;;
    esac
    slug="${slug%/}"; slug="${slug%.git}"
    name="${slug#*/}"
    printf '%s' "$slug" | grep -E '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$' >/dev/null || return 1
    [ "$name" != . ] && [ "$name" != .. ] || return 1
    printf '%s\n' "$slug"
}

# k8s_repo_for <local working copy|owner/name|github-url>: "<owner/name> <path on the disk>", the
# repo a session works in (aidc create --repo, as on Docker). A local working copy is its GitHub
# origin, at the same path under the home directory as on this machine; owner/name or a URL is at
# /home/<user>/<name>, where aidc repo add puts it. Returns 1, saying why on stderr, otherwise.
k8s_repo_for() {
    local arg="$1" top origin slug path
    if [ -d "$arg" ]; then
        top=$(git -C "$arg" rev-parse --show-toplevel 2>/dev/null) \
            || { printf '[aidc] error: %s is not a git working copy\n' "$arg" >&2; return 1; }
        origin=$(git -C "$top" remote get-url origin 2>/dev/null) \
            || { printf '[aidc] error: %s has no origin remote: the cluster gets a repo from GitHub\n' "$top" >&2; return 1; }
        slug=$(k8s_github_slug "$origin") \
            || { printf '[aidc] error: %s comes from %s, not GitHub: the cluster gets a repo from GitHub\n' "$top" "$origin" >&2; return 1; }
        path=$(k8s_cluster_repo_path "$top") \
            || { printf '[aidc] error: %s is not under your home directory (%s): the clone goes at the same path under it on your disk\n' "$top" "$HOME" >&2; return 1; }
    else
        slug=$(k8s_github_slug "$arg") \
            || { printf '[aidc] error: %s is neither a local working copy nor a GitHub repo (owner/name or https://github.com/owner/name)\n' "$arg" >&2; return 1; }
        path="/home/${AIDC_K8S_USER}/${slug#*/}"
    fi
    printf '%s %s\n' "$slug" "$path"
}

# k8s_cluster_repo_path <path>: where <path> is on the user's disk. A path under this
# machine's home directory maps to /home/<user>/..., so a Mac's /Users/<name>/x and a Linux
# /home/<name>/x name the same repo and the same Claude history; /home/<user>/... is taken as
# it is. Returns 1 for anything else.
k8s_cluster_repo_path() {
    local p="$1" home="${HOME%/}"
    case "$p" in /*) ;; *) p="${PWD%/}/${p}" ;; esac
    case "$p" in
        "/home/${AIDC_K8S_USER}"|"/home/${AIDC_K8S_USER}/"*) printf '%s' "${p%/}" ;;
        "$home"|"$home/"*) printf '/home/%s%s' "$AIDC_K8S_USER" "${p#"$home"}" ;;
        *) return 1 ;;
    esac
}


# k8s_repo_path_ok <cluster-path>: a folder below /home/<user> named only with letters,
# digits, '.', '_' and '-', with no . or .. part: what gitctl clone accepts, and safe to put
# in a manifest.
k8s_repo_path_ok() {
    local p="$1" c parts
    case "$p" in "/home/${AIDC_K8S_USER}/"?*) ;; *) return 1 ;; esac
    printf '%s' "$p" | grep -E '^(/[A-Za-z0-9._-]+)+$' >/dev/null || return 1
    IFS=/ read -ra parts <<<"${p#/}"
    for c in "${parts[@]}"; do case "$c" in .|..) return 1 ;; esac; done
}

# The git container's agent user (gitctl/Dockerfile): it clones a new working copy, in a folder
# `aidc repo add` gives it, before the folder goes to the session user.
# shellcheck disable=SC2034  # read by manifests.sh
K8S_GIT_AGENT_UID=2000
# The request holder (gitctl/Dockerfile, gitreq): it owns the request folder and decides
# requests, in the git pod's own gitreq container, out of the agent's reach.
# shellcheck disable=SC2034  # read by manifests.sh
K8S_GIT_HOLDER_UID=2003

# The git agent's session name, reserved: the git container's Deployment carries it as its
# aidc/session label, so `aidc list|attach|logs|status` find it like any session. No session may
# take it (its objects would also collide with the git container's: git-home is the git
# container's home claim), and `aidc kill` refuses it: `aidc git start` manages it.
# shellcheck disable=SC2034  # read by manifests.sh and session-list.sh
K8S_GIT_SESSION="$AIDC_GIT_SESSION"
k8s_is_git_session() { aidc_is_git_session "$@"; }

# k8s_git_attach COMMAND...: COMMAND (lib/attach.sh) on the git agent's tmux (its Claude in
# window "claude", a shell beside it), as the git user: the container runs as that user, so `kubectl exec` reaches its tmux socket.
# `aidc attach git` comes here.
k8s_git_attach() {
    local ns pod rc=0
    ns=$(k8s_user_ns "$AIDC_K8S_USER")
    pod=$(k8s_git_pod "$ns") || rc=$?
    case "$rc" in
        0) ;;
        1) die "no running git container in ${ns}: run \`aidc git start\`" ;;
        *) die "cannot reach the git container: the cluster did not answer: ${pod#unknown }" ;;
    esac
    k8s_kubectl -n "$ns" exec -it "$pod" -c git -- env TERM="${TERM:-xterm-256color}" "$@"
}

# k8s_repo_state <namespace> <git-pod> <cluster-path>: what is at the path, asked of the git
# container: "repo <origin url>" (a git working copy), "folder" (a folder that is not empty),
# "empty" (missing or empty), or "unknown <why>" when the container cannot be asked. Never
# "empty" for a container that did not answer.
k8s_repo_state() {
    local ns="$1" pod="$2" p="$3" out
    # shellcheck disable=SC2016  # expanded by the container's shell
    out=$(k8s_kubectl -n "$ns" exec "$pod" -c git -- sh -c '
        if [ -d "$1/.git" ]; then echo "state=repo $(git config --file "$1/.git/config" --get remote.origin.url 2>/dev/null || echo "?")"
        elif [ -d "$1" ] && [ -n "$(ls -A "$1" 2>/dev/null)" ]; then echo "state=folder"
        else echo "state=empty"; fi' sh "$p" </dev/null 2>&1) || true
    case "$out" in
        *state=*) printf '%s\n' "${out##*state=}" ;;
        *) printf 'unknown (the git container did not answer: %s)\n' "$(printf '%s' "$out" | tail -n1)" ;;
    esac
}


# k8s_repo_dir_step <namespace> <cluster-path> <mode> <node-selector-json>: run the repo folder
# pod (manifests.sh, k8s_render_repo_dir; loaded here when the caller has not) in <mode> and wait for it,
# up to three minutes. Prints the pod's last line; returns 1, with why on stderr, when it
# failed or did not finish. The pod is deleted either way.
k8s_repo_dir_step() {
    local ns="$1" path="$2" mode="$3" sel="$4" name phase="" logs
    if [ -n "${AIDC_MCP_BACKEND:-}" ]; then k8s_repo_dir_step_mcp "$@"; return; fi
    name="repo-dir-${mode}-$(date -u +%Y%m%d%H%M%S)-$$"
    # shellcheck source=manifests.sh
    declare -F k8s_render_repo_dir >/dev/null || . "$AIDC_SCRIPTS/k8s/manifests.sh"
    if ! k8s_render_repo_dir "$name" "$path" "$mode" "$sel" | k8s_kubectl apply -f - >/dev/null; then
        printf '[aidc] error: could not start the folder step for %s\n' "$path" >&2
        return 1
    fi
    for _ in $(seq 90); do
        # A read that fails is "not finished yet" (the loop asks again); its last answer is kept.
        if phase=$(k8s_get "$ns" pod "$name" -o jsonpath='{.status.phase}'); then
            case "$phase" in Succeeded|Failed) break ;; esac
        else
            phase="unknown: the cluster did not answer (${phase})"
        fi
        sleep 2
    done
    logs=$(k8s_kubectl -n "$ns" logs "$name" 2>&1 || true)
    k8s_kubectl -n "$ns" delete pod "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    case "$phase" in
        Succeeded) printf '%s\n' "$logs" | tail -n1 ;;
        Failed) printf '[aidc] error: %s\n' "$(printf '%s' "$logs" | tail -n1)" >&2; return 1 ;;
        *) printf '[aidc] error: the folder step for %s did not finish (phase: %s)\n' "$path" "${phase:-unknown}" >&2; return 1 ;;
    esac
}

# k8s_repo_dir_step_mcp <the same arguments>: the same step from the user's MCP server, which may
# make Deployments and no bare pod (K8S_MCP_RULES): the same script in the same container, in a
# one-replica Deployment that then waits to be deleted, its result on a line of its own
# (manifests.sh, k8s_render_repo_step). One name, so one an interrupted run left goes first.
k8s_repo_dir_step_mcp() {
    local ns="$1" path="$2" mode="$3" sel="$4" name=repo-step id logs="" rc="" said why
    id="${mode}-$(date -u +%Y%m%d%H%M%S)-$$"
    # shellcheck source=manifests.sh
    declare -F k8s_render_repo_step >/dev/null || . "$AIDC_SCRIPTS/k8s/manifests.sh"
    k8s_kubectl -n "$ns" delete deployment "$name" --ignore-not-found --cascade=foreground --wait=true --timeout=60s >/dev/null 2>&1 || true
    # shellcheck disable=SC2064  # $ns and $name are this call's, fixed now
    trap "k8s_kubectl -n '$ns' delete deployment '$name' --ignore-not-found --wait=false >/dev/null 2>&1 || true; exit 130" INT TERM HUP
    if ! k8s_render_repo_step "$name" "$id" "$path" "$mode" "$sel" | k8s_kubectl apply -f - >/dev/null; then
        trap - INT TERM HUP
        printf '[aidc] error: could not start the folder step for %s\n' "$path" >&2
        return 1
    fi
    for _ in $(seq "${AIDC_K8S_REPO_STEP_TRIES:-90}"); do
        # No log yet, or no answer: not finished yet; what kubectl says of it is kept for the error.
        logs=$(k8s_kubectl -n "$ns" logs "deployment/${name}" --pod-running-timeout=1s 2>&1 || true)
        rc=$(printf '%s\n' "$logs" | sed -n "s/^repo-step ${id} exit=\([0-9][0-9]*\)\$/\1/p" | tail -n1)
        [ -z "$rc" ] || break
        sleep 2
    done
    trap - INT TERM HUP
    said=$(printf '%s\n' "$logs" | grep -v '^repo-step ' | tail -n1 || true)
    if [ -z "$rc" ]; then
        # Why no pod ran it: not scheduled, or refused (a quota, an admission rule).
        why=$(k8s_get "$ns" pod -l app=repo-step -o 'jsonpath={.items[*].status.conditions[?(@.status=="False")].message}' || true)
        [ -n "$why" ] || why=$(k8s_get "$ns" deployment "$name" -o 'jsonpath={.status.conditions[?(@.type=="ReplicaFailure")].message}' || true)
        said="${said:-nothing}${why:+; ${why}}"
    fi
    k8s_kubectl -n "$ns" delete deployment "$name" --ignore-not-found --wait=false >/dev/null 2>&1 \
        || printf '[aidc] WARNING: the folder step could not be removed: kubectl -n %s delete deployment %s\n' "$ns" "$name" >&2
    case "$rc" in
        0) printf '%s\n' "$said" ;;
        "") printf '[aidc] error: the folder step for %s did not finish (last: %s)\n' "$path" "$said" >&2; return 1 ;;
        *) printf '[aidc] error: %s\n' "$said" >&2; return 1 ;;
    esac
}

# k8s_images_check <namespace> <name> <node-selector-json> [roles]: whether a node sessions land on
# can pull the images (roles, default every image a session runs: K8S_SESSION_IMAGE_ROLES) under
# this version's tag, asked before a create applies anything, and before the MCP server, the
# Claude account broker or the git container is moved onto this version (a running one moved
# onto an image the registry lacks stops serving). Returns 1, saying which and why on stderr, when one cannot be
# pulled; 0 when each was pulled, and 0 with a note when the answer did not come within
# AIDC_K8S_IMAGE_CHECK_WAIT seconds (default 90: a node still pulling dev-base has found it).
# K8S_IMAGES_CHECK_RESULT is left as "ok" (every image pulled), "pending" (no answer in time) or
# "missing", for a caller that says more than whether to go on.
#
# Why the node is asked, not this machine's record of builds (k8s_image_digest) or the registry:
# the record holds only images built from this machine, so it knows nothing on a user's machine
# that is not the admin's, nor in the user's MCP server, which creates sessions too; and the
# registry takes connections from the builder pods only (its NetworkPolicy), with no rights for
# a user in its namespace. A pull by the node is exactly what the session's pods need, from where
# they need it, with rights every user and MCP server has. It is k8s_render_image_check's
# Deployment, deleted when the answer is in.
k8s_images_check() {
    local ns="$1" session="$2" sel="$3" roles="${4:-$K8S_SESSION_IMAGE_ROLES}" name out verdict="" missing pending wait_s i role
    # shellcheck disable=SC2034  # K8S_IMAGES_CHECK_RESULT is read by callers (k8s-build.sh)
    K8S_IMAGES_CHECK_RESULT=missing
    name="${session}-image-check"
    wait_s="${AIDC_K8S_IMAGE_CHECK_WAIT:-90}"
    # shellcheck source=manifests.sh
    declare -F k8s_render_image_check >/dev/null || . "$AIDC_SCRIPTS/k8s/manifests.sh"
    # A check an interrupted create left (perhaps of another version) must not answer for this
    # one: it goes first.
    k8s_kubectl -n "$ns" delete deployment "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true
    # Stopped while it waits (Ctrl-C, kill, a dropped connection), the check's Deployment goes with
    # it, whoever called it: never left in the namespace retrying a pull.
    # shellcheck disable=SC2064  # $ns and $name are this call's, fixed now
    trap "k8s_kubectl -n '$ns' delete deployment '$name' --ignore-not-found --wait=false >/dev/null 2>&1 || printf '[aidc] error: remove the image check by hand: kubectl -n %s delete deployment %s\\n' '$ns' '$name' >&2; exit 130" INT TERM HUP
    if ! k8s_render_image_check "$session" "$sel" "$roles" | k8s_kubectl apply -f - >/dev/null; then
        trap - INT TERM HUP
        printf "[aidc] error: could not start the check of aidc %s's images in %s\n" "$AIDC_VERSION_TAG" "$ns" >&2
        return 1
    fi
    printf "[aidc] checking the cluster can pull aidc %s's images\n" "$AIDC_VERSION_TAG" >&2
    i=0
    while [ "$i" -lt "$wait_s" ]; do
        # A read that fails is "no answer yet" (the loop asks again).
        if out=$(k8s_get "$ns" pod -l "aidc/session=${session},app=image-check" -o json) && [ -n "$out" ]; then
            verdict=$(printf '%s' "$out" | jq -r '.items[] | select(.metadata.deletionTimestamp == null)
                | .status.containerStatuses[]? | (.state.waiting.reason // "") as $r
                | if ($r | test("^(ErrImagePull|ImagePullBackOff|InvalidImageName|ErrImageNeverPull)$"))
                  then "missing \(.name) \((.state.waiting.message // $r) | gsub("[[:cntrl:]]"; " "))"
                  elif $r == "ContainerCreating" or $r == "" and .state.running == null and .state.terminated == null
                  then "pending \(.name)" else "ok \(.name)" end' 2>/dev/null) || verdict=""
            printf '%s\n' "$verdict" | grep '^missing ' >/dev/null && break
            pending=""
            for role in $roles; do
                printf '%s\n' "$verdict" | grep -x "ok ${role}" >/dev/null || pending="${pending:+${pending} }${role}"
            done
            [ -n "$pending" ] || break
        fi
        sleep 2
        i=$((i + 2))
    done
    trap - INT TERM HUP
    if ! out=$(k8s_kubectl -n "$ns" delete deployment "$name" --ignore-not-found --wait=false 2>&1 >/dev/null); then
        printf '[aidc] WARNING: the image check %s in %s could not be removed (%s): kubectl -n %s delete deployment %s\n' \
            "$name" "$ns" "$out" "$ns" "$name" >&2
    fi
    missing=$(printf '%s\n' "$verdict" | sed -n 's/^missing //p')
    if [ -n "$missing" ]; then
        printf '%s\n' "$missing" | while read -r role why; do
            printf '[aidc] error: the cluster cannot pull %s/aidc/%s:%s: %s\n' "$AIDC_K8S_REGISTRY_PULL" "$role" "$AIDC_VERSION_TAG" "$why" >&2
        done
        printf "[aidc] error: aidc %s's images are not in the cluster's registry: run aidc k8s build (an admin's step, after each aidc update); aidc k8s check says whether the registry runs\n" "$AIDC_VERSION_TAG" >&2
        return 1
    fi
    pending=""
    for role in $roles; do
        printf '%s\n' "$verdict" | grep -x "ok ${role}" >/dev/null || pending="${pending:+${pending} }${role}"
    done
    if [ -n "$pending" ]; then
        printf '[aidc] images: no answer within %ss for %s (a node still pulling, or none free to run the check); going on\n' "$wait_s" "$pending" >&2
        # shellcheck disable=SC2034  # read by callers
        K8S_IMAGES_CHECK_RESULT=pending
    else
        # shellcheck disable=SC2034  # read by callers
        K8S_IMAGES_CHECK_RESULT=ok
        printf "[aidc] images: aidc %s's are in the cluster's registry\n" "$AIDC_VERSION_TAG" >&2
    fi
    return 0
}

# The list of repos the user added: the ConfigMap git-repos in the user's namespace, key repos,
# one lower-case owner/name a line, written here only (aidc repo add|remove and git setup, with
# the user's kubectl; and aidc repo add run by the user's MCP server, for a repo mcp.repo_add lists). The git pod mounts it read-only at K8S_GIT_REPOS_FILE's folder; gitctl's
# gitrun copies, and gitcred acts on, only a repo on it. No pod in the namespace holds an API
# token (automountServiceAccountToken: false), so neither the git agent nor a session can
# change it.
K8S_GIT_REPOS_CM=git-repos
K8S_GIT_REPOS_FILE=/etc/aidc/git-repos/repos

# k8s_git_repos_read <namespace>: the list now, in K8S_GIT_REPOS, and the ConfigMap's
# resourceVersion in K8S_GIT_REPOS_RV (empty: there is none yet). Returns 1, saying why on
# stderr, when the cluster did not answer: never "no repos" then.
k8s_git_repos_read() {
    local out
    K8S_GIT_REPOS="" K8S_GIT_REPOS_RV=""
    if ! out=$(k8s_get "$1" configmap "$K8S_GIT_REPOS_CM" -o json); then
        printf '[aidc] error: cannot read the list of added repos in %s: the cluster did not answer (%s)\n' "$1" "$out" >&2
        return 1
    fi
    [ -n "$out" ] || return 0
    K8S_GIT_REPOS=$(printf '%s' "$out" | jq -r '.data.repos // ""') \
        && K8S_GIT_REPOS_RV=$(printf '%s' "$out" | jq -r '.metadata.resourceVersion // ""') \
        || { printf '[aidc] error: cannot read the list of added repos in %s\n' "$1" >&2; return 1; }
    [ -n "$K8S_GIT_REPOS_RV" ] || { printf '[aidc] error: the list of added repos in %s has no resourceVersion\n' "$1" >&2; return 1; }
}

# k8s_git_repos_write <namespace> <list>: the ConfigMap with <list>: created when there is none
# (K8S_GIT_REPOS_RV empty), else replaced at the resourceVersion just read, so a change made in
# between is refused (a conflict), never overwritten. The user's MCP server, which may patch and
# not replace (K8S_MCP_RULES), patches it: one that names a resourceVersion is held to it too.
k8s_git_repos_write() {
    local verb=create
    [ -z "$K8S_GIT_REPOS_RV" ] || verb=replace
    # shellcheck source=manifests.sh
    declare -F k8s_render_git_repos >/dev/null || . "$AIDC_SCRIPTS/k8s/manifests.sh"
    if [ -n "${AIDC_MCP_BACKEND:-}" ] && [ -n "$K8S_GIT_REPOS_RV" ]; then
        k8s_kubectl -n "$1" patch configmap "$K8S_GIT_REPOS_CM" --type merge \
            -p "$(k8s_render_git_repos "$1" "$2" "$K8S_GIT_REPOS_RV")" >/dev/null
        return
    fi
    k8s_render_git_repos "$1" "$2" "$K8S_GIT_REPOS_RV" | k8s_kubectl "$verb" -f - >/dev/null
}

# k8s_git_repos_change <namespace> add|remove <owner/name>: put the repo on the list or take it
# off (read, change, write; tried again on a conflict). Returns 1, saying why, when it could not.
k8s_git_repos_change() {
    local ns="$1" op="$2" slug new
    slug=$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')
    for _ in 1 2 3; do
        k8s_git_repos_read "$ns" || return 1
        if [ "$op" = add ]; then
            printf '%s\n' "$K8S_GIT_REPOS" | grep -xF -- "$slug" >/dev/null && [ -n "$K8S_GIT_REPOS_RV" ] && return 0
            new=$(printf '%s\n%s\n' "$K8S_GIT_REPOS" "$slug" | grep -v '^$' | sort -u)
        else
            printf '%s\n' "$K8S_GIT_REPOS" | grep -xF -- "$slug" >/dev/null || return 0
            new=$(printf '%s\n' "$K8S_GIT_REPOS" | grep -vxF -- "$slug" | grep -v '^$' || true)
        fi
        k8s_git_repos_write "$ns" "$new" && return 0
    done
    printf '[aidc] error: could not update the list of added repos in %s\n' "$ns" >&2
    return 1
}

# k8s_git_repos_wait <namespace> <git-pod> <owner/name>: wait until the git pod's mounted copy
# of the list has the repo (the kubelet brings a changed ConfigMap into a pod's volume within
# about a minute), up to AIDC_K8S_GIT_REPOS_WAIT seconds (default 180). Returns 1 when it
# never did.
k8s_git_repos_wait() {
    local ns="$1" pod="$2" slug end
    slug=$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')
    end=$(( $(date +%s) + ${AIDC_K8S_GIT_REPOS_WAIT:-180} ))
    while :; do
        k8s_kubectl -n "$ns" exec "$pod" -c git -- cat "$K8S_GIT_REPOS_FILE" </dev/null 2>/dev/null \
            | tr '[:upper:]' '[:lower:]' | grep -xF -- "$slug" >/dev/null && return 0
        [ "$(date +%s)" -lt "$end" ] || return 1
        sleep 3
    done
}

# The request folder on the user's disk: sessions' gh stand-in drops push and pull request
# requests in it for the git container (gitctl/git-requests.sh). The request holder's own.
k8s_git_requests_path() { printf '/home/%s/.aidc/git-requests' "$AIDC_K8S_USER"; }

# k8s_git_target: the git container's namespace and running pod, in GIT_NS and GIT_POD; dies
# saying which of "not set up" and "the cluster did not answer" it was.
k8s_git_target() {
    local rc=0
    GIT_NS=$(k8s_user_ns "$AIDC_K8S_USER")
    GIT_POD=$(k8s_git_pod "$GIT_NS") || rc=$?
    case "$rc" in
        0) ;;
        1) die "no running git container in ${GIT_NS}: run \`aidc git start\`" ;;
        *) die "cannot reach the git container: the cluster did not answer: ${GIT_POD#unknown }" ;;
    esac
}

# k8s_git_repo_arg <path>: the working copy's path on the user's disk (a path on this machine
# under its home maps there, as for aidc repo), or dies.
k8s_git_repo_arg() {
    local p
    p=$(k8s_cluster_repo_path "$1") \
        || die "the path must be under your home directory (${HOME}) or /home/${AIDC_K8S_USER}: got ${1}"
    k8s_repo_path_ok "$p" || die "${p}: not a repo folder below /home/${AIDC_K8S_USER}"
    printf '%s' "$p"
}

# k8s_git_exec <args...>: run in the git container (after k8s_git_target), with no stdin.
k8s_git_exec() { k8s_kubectl -n "$GIT_NS" exec "$GIT_POD" -c git -- "$@" </dev/null; }

# --- the backend interface of `aidc git` (scripts/git/git-*.sh) -----------------------------
# The same gb_* functions as scripts/docker/lib.sh's: each scripts/git/git-<verb>.sh is one
# script for both backends.

gb_require() { k8s_require || exit 1; }
gb_stop() { k8s_deployment_stop "$(k8s_user_ns "$AIDC_K8S_USER")" git; }
gb_target() { k8s_git_target; }
gb_exec() { k8s_git_exec "$@"; }
gb_exec_in() { k8s_kubectl -n "$GIT_NS" exec -i "$GIT_POD" -c git -- "$@"; }
gb_exec_tty() { k8s_kubectl -n "$GIT_NS" exec -it "$GIT_POD" -c git -- env TERM="${TERM:-xterm-256color}" "$@"; }
# gb_exec_req ARGS / gb_exec_req_in ARGS: run as the request holder, in the pod's gitreq
# container (kubectl exec cannot choose a user: a container of its own is how the user's machine
# reaches gitreq while nothing in the agent's container can).
gb_exec_req() { k8s_kubectl -n "$GIT_NS" exec "$GIT_POD" -c gitreq -- "$@" </dev/null; }
gb_exec_req_in() { k8s_kubectl -n "$GIT_NS" exec -i "$GIT_POD" -c gitreq -- "$@"; }
gb_repo_arg() { k8s_git_repo_arg "$1"; }
# The GitHub working copies on the user's disk (aidc repo list's first column).
gb_repos() { bash "$AIDC_SCRIPTS/k8s/repo-list.sh" | tail -n +2 | awk '{ print $1 }'; }
gb_repo_ok() { k8s_repo_path_ok "$1"; }
# shellcheck disable=SC2034  # GB_* are read by scripts/git/git-*.sh
gb_settings() {
    GB_REPO_MODES="$AIDC_K8S_GIT_REPO_MODES" GB_MODE="$AIDC_K8S_GIT_MODE" GB_MODE_KEY="$AIDC_K8S_GIT_MODE_KEY" GB_ORCHESTRATOR="$AIDC_K8S_GIT_ORCHESTRATOR"
    # shellcheck disable=SC2034  # read by scripts/git/git-status.sh
    GB_STORAGE_WARN="$AIDC_K8S_GIT_STORAGE_WARN" GB_STORAGE_KEY="$AIDC_K8S_GIT_STORAGE_WARN_KEY"
}
# gb_session_token NAME (after gb_target): the session's own git token, from its StatefulSet, or
# dies saying why.
gb_session_token() {
    local token
    k8s_require_session "$GIT_NS" "$1"
    token=$(k8s_kubectl -n "$GIT_NS" get statefulset "${1}-dev" \
        -o jsonpath='{.spec.template.spec.containers[?(@.name=="dev")].env[?(@.name=="AIDC_GIT_TOKEN")].value}') \
        || die "cannot read session '${1}': the cluster did not answer"
    printf '%s' "$token" | grep -E '^[0-9a-f]{64}$' >/dev/null \
        || die "session '${1}' was created before sessions had their own git mode: create it again (aidc kill ${1}; aidc create ${1})"
    printf '%s' "$token"
}
# gb_sessions (after gb_target): "<session> <token>" for every session in the user's namespace;
# returns 1 when the cluster did not answer (then nothing may be pruned).
gb_sessions() {
    local out
    out=$(k8s_kubectl -n "$GIT_NS" get statefulset -l aidc/session -o json --request-timeout=10s 2>/dev/null) || return 1
    printf '%s' "$out" | yq -p=json '.items[] | (.metadata.labels["aidc/session"] // "") + " " +
        ((.spec.template.spec.containers[] | select(.name == "dev") | .env[]? | select(.name == "AIDC_GIT_TOKEN") | .value) // "")' \
        2>/dev/null | grep -E '^[a-z0-9-]+ [0-9a-f]{64}$' || true
}
# shellcheck disable=SC2034  # read by scripts/git/git-status.sh
GB_STATUS_W=10
# shellcheck disable=SC2034  # GB_UP is read by scripts/git/git-status.sh
gb_status_head() {
    local ns pod rc=0 dep
    ns=$(k8s_user_ns "$AIDC_K8S_USER")
    GIT_NS="$ns" GB_UP=0
    printf 'git container: %s (namespace %s)\n' "$AIDC_K8S_USER" "$ns"
    pod=$(k8s_git_pod "$ns") || rc=$?
    case "$rc" in
        0) printf 'pod:      %s, running\n' "$pod"; GIT_POD="$pod" GB_UP=1 ;;
        1)
            # No running pod: say whether there is a git container at all.
            if dep=$(k8s_get "$ns" deployment git -o name); then
                if [ -n "$dep" ]; then printf 'pod:      not running (see: kubectl -n %s describe pod -l app=git)\n' "$ns"
                else printf 'pod:      not set up (run: aidc git start)\n'; fi
            else
                printf 'pod:      unknown (the cluster did not answer)\n'
            fi ;;
        *) printf 'pod:      %s\n' "$pod" ;;
    esac
}
gb_status_tail() {
    local have missing p
    if have=$(k8s_kubectl -n "$GIT_NS" get networkpolicy -o name --request-timeout=10s 2>/dev/null); then
        missing=""
        for p in default-deny git-egress; do
            printf '%s\n' "$have" | grep -x "networkpolicy.networking.k8s.io/${p}" >/dev/null || missing="${missing} ${p}"
        done
        if [ -z "$missing" ]; then
            printf 'egress:   enforced: NetworkPolicy, public addresses and Quad9 DNS only; no connections in\n'
        else
            printf 'egress:   NOT ENFORCED: NetworkPolicy missing:%s\n' "$missing"
        fi
    else
        printf 'egress:   unknown (the cluster did not answer)\n'
    fi
}
