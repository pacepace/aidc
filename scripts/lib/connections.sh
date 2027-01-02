# shellcheck shell=bash
# Connections: the named places sessions run (docs/guide/connections.md). Sourced.
#
#   local     Docker on this machine. Always there, never added.
#   cluster   the cluster of the config's `kubernetes:` block, when it has one.
#   <name>    one made with `aidc connection add`: a file for each in ~/.config/aidc/synced/, read
#             by scripts/connections.py (only when there is one): another cluster, another machine, or
#             tmux with no container, here or there.
#
# Each is reached in one of these ways: local (Docker here), cluster, tmux (here: scripts/tmux/), or ssh
# (another machine, whose own aidc runs the command: scripts/remote.py). Another machine's entry read on
# that machine is local, or tmux.
#
# aidc_on is the one place that knows what a connection's type means: everything else names a
# connection and a command. What it sets for the command it runs:
#   AIDC_CONNECTION         the connection's name
#   AIDC_BACKEND_FLAG       how the scripts call its type: docker, kubernetes or tmux (ssh: no script of ours)
#   AIDC_CONNECTION_CONFIG  for an added cluster: the user's config with that cluster's settings as
#                           its `kubernetes:` block, which is what the cluster's scripts read
#   AIDC_CONNECTION_DIR     for an added cluster: the folder of what this machine keeps for it
#   AIDC_CONNECTION_STATE   ...and of what its commands keep between runs
#   AIDC_ACT_AS             the aidc user of that cluster it acts as (lib/act-as.sh)
# AIDC_USER_ASKED is the --user typed, if any: the dispatcher sets it first. AIDC_HERE is set on a machine
# that another one asks over ssh (`aidc --here local=mac ...`): the one connection there is then, and its name.
#
# Defines no die/err: it reports its own failures (test-lib-self-contained.sh).

# shellcheck source=act-as.sh
declare -F aidc_act_as_own_only >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/act-as.sh"

_aidc_conn_say() { printf '[aidc] error: %s\n' "$*" >&2; }

# _aidc_conn_py <args>: the connection list's own code.
_aidc_conn_py() {
    command -v python3 >/dev/null 2>&1 || { _aidc_conn_say "python3 is needed for the connections you added, and is not on your PATH"; return 1; }
    python3 -B "$(dirname "${BASH_SOURCE[0]}")/../connections.py" "$@"
}

# _aidc_conn_added: whether any connection was added (the common case is none, and needs no Python).
_aidc_conn_added() {
    local f
    for f in "${HOME}/.config/aidc/synced/connection-"*.yaml; do [ -f "$f" ] && return 0; done
    return 1
}

# _aidc_conn_block: whether the config has a `kubernetes:` block. A cluster's own MCP server is on that
# cluster whatever its config says.
_aidc_conn_block() {
    local cfg
    [ "${AIDC_MCP_BACKEND:-}" != kubernetes ] || return 0
    cfg=$(AIDC_CONFIG_FILE="" AIDC_CONNECTION_CONFIG="" _aidc_global_config_file)
    [ -n "$cfg" ] && grep '^kubernetes:' "$cfg" >/dev/null 2>&1
}

# aidc_connections: every connection, one "<name> <how it is reached> [<type>]" a line, those built in first.
aidc_connections() {
    [ -z "${AIDC_HERE:-}" ] || { echo "${AIDC_HERE#*=} ${AIDC_HERE%%=*}"; return 0; }
    echo "local local"
    ! _aidc_conn_block || echo "cluster cluster"
    ! _aidc_conn_added || _aidc_conn_py names
}

# aidc_connection_type <name>: how it is reached; returns 1, saying what there is, for a name that is none.
aidc_connection_type() {
    local all t
    all=$(aidc_connections) || return 1
    t=$(printf '%s\n' "$all" | awk -v n="$1" '$1 == n { print $2; exit }')
    if [ -z "$t" ]; then
        _aidc_conn_say "there is no connection named '$1'; yours are: $(printf '%s\n' "$all" | awk '{ printf "%s%s", s, $1; s = ", " }') (aidc connection add makes one)"
        return 1
    fi
    printf '%s' "$t"
}

# aidc_clusters: the names of the connections that are clusters.
aidc_clusters() { aidc_connections | awk '$2 == "cluster" { print $1 }'; }

# aidc_default_connection: where a command goes that is told nothing: the config's `connection:`,
# else local. Returns 1, saying what to run, for a config that still has the `backend:` of before.
aidc_default_connection() {
    local cfg="${HOME}/.config/aidc/config.yaml" name="" old
    if [ -f "$cfg" ]; then
        name=$(sed -n 's/^connection:[[:space:]]*["'"'"']\{0,1\}\([A-Za-z0-9_.-]*\).*/\1/p' "$cfg" 2>/dev/null | head -n1)
        old=$(sed -n 's/^backend:[[:space:]]*["'"'"']\{0,1\}\([a-z0-9]*\).*/\1/p' "$cfg" 2>/dev/null | head -n1)
        if [ -z "$name" ] && [ -n "$old" ]; then
            case "$old" in docker) name=local ;; kubernetes|k8s) name=cluster ;; *) name="<name>" ;; esac
            _aidc_conn_say "\`backend: ${old}\` in ${cfg} is not read any more. Run: aidc connection use ${name}   (it writes \`connection: ${name}\` in its place)"
            return 1
        fi
        case "$name" in
            ""|local|cluster) ;;
            *) if [ "$(aidc_connections | awk -v n="$name" '$1 == n { print $3; exit }')" = tmux ]; then
                   _aidc_conn_say "${name} has no container, so it is never the default: say --on ${name} each time, and run aidc connection use local"
                   return 1
               fi ;;
        esac
    fi
    printf '%s' "${name:-local}"
}

# aidc_side_cluster: the cluster to name, or whose settings to show, when one stands for all: the default
# when it is one, else the first. Nothing when there is none.
aidc_side_cluster() {
    local all def
    all=$(aidc_clusters) || return 1
    [ -n "$all" ] || return 0
    def=$(aidc_default_connection 2>/dev/null) || def=""
    printf '%s\n' "$all" | grep -xF -- "$def" >/dev/null || def="${all%%$'\n'*}"
    printf '%s' "$def"
}

# aidc_the_cluster: the cluster a command means that only makes sense on one: the only one, or the
# default. Nothing when there is none. Returns 1, saying so, when it could be several.
aidc_the_cluster() {
    local all def
    all=$(aidc_clusters) || return 1
    case "$all" in
        *$'\n'*)
            def=$(aidc_default_connection 2>/dev/null) || def=""
            if ! printf '%s\n' "$all" | grep -xF -- "$def" >/dev/null; then
                _aidc_conn_say "you have several clusters: say which with one of$(printf ' --on %s' $all)"
                return 1
            fi
            all="$def" ;;
    esac
    printf '%s' "$all"
}

# aidc_connection_env <connection> [<command> [args]]: sets, for what runs next, what the header
# lists. Returns 1, saying why, for a connection that cannot be used.
aidc_connection_env() {
    local conn="$1" type act
    shift
    type=$(aidc_connection_type "$conn") || return 1
    unset AIDC_CONFIG_FILE AIDC_K8S_SETTINGS AIDC_ACT_AS AIDC_CONNECTION_CONFIG AIDC_CONNECTION_DIR AIDC_CONNECTION_STATE
    AIDC_CONNECTION="$conn"
    case "$type" in
        local)
            # Docker has no users.
            [ -z "${AIDC_USER_ASKED:-}" ] \
                || { _aidc_conn_say "--user names an aidc user of a cluster; Docker on this machine has no users: drop one of --user and --on ${conn}"; return 1; }
            AIDC_BACKEND_FLAG=docker ;;
        tmux)
            [ -z "${AIDC_USER_ASKED:-}" ] \
                || { _aidc_conn_say "--user names an aidc user of a cluster; ${conn} has no users: drop one of --user and --on ${conn}"; return 1; }
            AIDC_BACKEND_FLAG=tmux ;;
        ssh)
            [ -z "${AIDC_USER_ASKED:-}" ] \
                || { _aidc_conn_say "--user names an aidc user of a cluster; ${conn} is a machine and has none: drop one of --user and --on ${conn}"; return 1; }
            AIDC_BACKEND_FLAG=ssh ;;
        cluster)
            AIDC_BACKEND_FLAG=kubernetes
            # `cluster` keeps its things where the one cluster always did.
            if [ "$conn" != cluster ]; then
                AIDC_CONNECTION_DIR="${HOME}/.config/aidc/connections/${conn}"
                AIDC_CONNECTION_STATE="${XDG_STATE_HOME:-${HOME}/.local/state}/aidc/connections/${conn}"
                export AIDC_CONNECTION_DIR AIDC_CONNECTION_STATE
            fi
            if [ "$conn" != cluster ] || ! _aidc_conn_block; then
                AIDC_CONNECTION_CONFIG=$(_aidc_conn_py config "$conn") || return 1
                export AIDC_CONNECTION_CONFIG
            fi
            act="${AIDC_USER_ASKED:-}"
            if [ -z "$act" ] && ! aidc_act_as_own_only "$@"; then act=$(aidc_kept_user); fi
            if [ -n "$act" ]; then
                aidc_act_as_valid "$act" \
                    || { _aidc_conn_say "'${act}' is not the name of an aidc user (lowercase letters, digits and dashes)$([ -n "${AIDC_USER_ASKED:-}" ] || printf ': aidc user use <name> sets another')"; return 1; }
                if [ "$act" != "$(aidc_own_user)" ]; then AIDC_ACT_AS="$act"; export AIDC_ACT_AS; fi
            fi ;;
        *) _aidc_conn_py config "$conn" >/dev/null; return 1 ;;   # it says why
    esac
    export AIDC_CONNECTION AIDC_BACKEND_FLAG
    _AIDC_CONN_SET="$conn"
}

# aidc_on <connection> <command> [args]: runs an aidc command on that connection, in a process of its
# own; aidc_on_exec does in place of this one. A command that serves both types is cmd-<command>.sh; one about sessions is that on Docker and
# k8s/session-<command>.sh on a cluster. `+<script>` is a question asked of every type alike:
# docker/<script>.sh or k8s/<script>.sh. Another machine gets the command as it is, for its own aidc.
# With no container all of them are scripts/tmux/sessions.py's.
aidc_on() { ( aidc_on_exec "$@" ); }
aidc_on_exec() {
    local conn="$1" cmd="$2" dir="${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}" script
    shift 2
    [ "${_AIDC_CONN_SET:-}" = "$conn" ] || aidc_connection_env "$conn" "$cmd" "$@" || exit 2
    if [ "$AIDC_BACKEND_FLAG" = ssh ]; then _aidc_conn_py over "$conn" "$cmd" "$@"; exit; fi
    script="${dir}/cmd-${cmd}.sh"
    case "${AIDC_BACKEND_FLAG}/${cmd}" in
        tmux/attach) exec bash "${dir}/tmux/attach.sh" "$@" ;;
        tmux/update|tmux/login|tmux/connection|tmux/messages) ;;   # about that machine, not its sessions
        tmux/*)
            case "$cmd" in +*) ;; *) [ -f "$script" ] || exit 127 ;; esac
            command -v python3 >/dev/null 2>&1 || { _aidc_conn_say "python3 is needed for sessions with no container, and is not on your PATH"; exit 1; }
            exec python3 -B "${dir}/tmux/sessions.py" "$cmd" "$@" ;;
        docker/+*) script="${dir}/docker/${cmd#+}.sh" ;;
        kubernetes/+*) script="${dir}/k8s/${cmd#+}.sh" ;;
        kubernetes/git|kubernetes/repo|kubernetes/audit|kubernetes/mcp|kubernetes/claude|kubernetes/sync|kubernetes/images|kubernetes/config|kubernetes/claude-token|kubernetes/rebuild|kubernetes/update|kubernetes/storage|kubernetes/user|kubernetes/k8s|kubernetes/connection|kubernetes/login|kubernetes/send|kubernetes/messages) ;;
        docker/user) _aidc_conn_say "aidc user manages users of a cluster; Docker has no users: drop --on ${conn}"; exit 2 ;;
        docker/k8s) _aidc_conn_say "aidc k8s sets up and checks a cluster; it has nothing to do on Docker: drop --on ${conn}"; exit 2 ;;
        kubernetes/*)
            [ -f "$script" ] || exit 127
            script="${dir}/k8s/session-${cmd}.sh"
            [ -f "$script" ] || { _aidc_conn_say "aidc ${cmd} is not available on a cluster"; exit 2; } ;;
    esac
    [ -f "$script" ] || exit 127
    exec bash "$script" "$@"
}

# aidc_places: the connections a command about every place asks, one a line: each once (this machine's
# Docker is `local` only when it has no name of its own), and none this machine has no program for.
aidc_places() {
    local all kube="" here="" dir
    dir="$(dirname "${BASH_SOURCE[0]}")/.."
    all=$(aidc_connections) || return
    case "$all" in *" cluster"*) ! bash "$dir/k8s/usable.sh" || kube=1 ;; esac
    ! bash "$dir/docker/usable.sh" || here=1
    printf '%s\n' "$all" | awk -v kube="$kube" -v here="$here" '
        { name[NR] = $1; how[NR] = $2; if ($1 != "local" && $2 == "local") named = 1 }
        END {
            for (i = 1; i <= NR; i++) {
                if (how[i] == "cluster" && !kube) continue
                if (how[i] == "local" && (!here || (name[i] == "local" && named))) continue
                print name[i]; n++
            }
            if (!n) print "local"
        }'
}

# _aidc_everywhere <args>: scripts/everywhere.py, which asks several at once.
_aidc_everywhere() {
    command -v python3 >/dev/null 2>&1 || { _aidc_conn_say "python3 is needed to ask several connections at once, and is not on your PATH (--on <name> asks one)"; return 2; }
    python3 -B "$(dirname "${BASH_SOURCE[0]}")/../everywhere.py" "$@"
}

# aidc_ask_places [--quiet] [--not-local] <seconds> <+question> [args]: asks the connection this command is on, else every
# one at once, each with that long to answer (--not-local: but this machine's Docker). Each line of an answer is
# "<connection><tab><line>"; one that gave none is "<connection><tab>!<tab><why>", and returns 1.
aidc_ask_places() {
    local quiet="" but="" limit names
    while :; do case "$1" in --quiet) quiet=--quiet; shift ;; --not-local) but=1; shift ;; *) break ;; esac; done
    limit="$1"; shift
    names="${AIDC_CONNECTION:-}"
    if [ -z "$names" ]; then
        case "${AIDC_BACKEND_FLAG:-}" in docker) names=local ;; kubernetes) names=cluster ;; *) names=$(aidc_places) || return 1 ;; esac
    fi
    [ -z "$but" ] || names=$(aidc_connections | awk -v names=" $(printf '%s' "$names" | tr '\n' ' ') " '$2 != "local" && index(names, " " $1 " ") { print $1 }')
    [ -n "$names" ] || return 0
    case "$names" in *$'\n'*) _aidc_everywhere ask ${quiet:+"$quiet"} "$limit" "$(printf '%s' "$names" | tr '\n' ',')" "$@"; return ;; esac
    # One is asked directly, with this terminal: it needs no Python, and can offer to log in itself.
    local out rc=0 why="see above" errf=""
    if [ -n "$quiet" ]; then
        errf=$(mktemp) || return 1
        out=$(aidc_on "$names" "$@" 2>"$errf") || rc=$?
        why=$(awk '/^\[aidc\] error: /{ on = 1 } on && sub(/^\[aidc\] (error: )?/, "") { printf "%s%s", s, $0; s = ". " }' "$errf")
        why="${why:-$(tail -n 1 "$errf")}"
        rm -f "$errf"
    else
        out=$(aidc_on "$names" "$@") || rc=$?
    fi
    if [ "$rc" != 0 ]; then printf '%s\t!\t%s\n' "$names" "${why:-it did not say why}"; return 1; fi
    [ -z "$out" ] || printf '%s\n' "$out" | awk -v n="$names" '{ print n "\t" $0 }'
}

# aidc_find_session <name>: the connection session <name> is on. Every place is asked at once. One that did
# not answer is said, so a session there is never silently looked for elsewhere alone. A name on two is
# never picked for the user: refused, naming both. When none has it, this machine (it says "no such session"
# itself). The git agent (the reserved name git), which each connection may run, is the default's when it runs
# there, else a cluster's.
aidc_find_session() {
    local places
    places=$(aidc_places) || return 1
    case "$places" in *$'\n'*) ;; *) printf '%s' "$places"; return 0 ;; esac
    _aidc_everywhere find "$1" "$(aidc_default_connection 2>/dev/null || echo local)" "$(printf '%s' "$places" | tr '\n' ',')" "$(aidc_clusters | tr '\n' ',')"
}

# aidc_login_offer <connection>: a login is missing, and that was said: asks whoever is at the terminal
# whether to log in now, and does. Returns 1 for no, and when nobody is there to ask (a script).
aidc_login_offer() {
    local answer
    [ -t 0 ] && [ -t 2 ] || return 1
    printf '[aidc] log in now? [Y/n] ' >&2
    read -r answer || return 1
    case "$answer" in ""|[Yy]*) ;; *) return 1 ;; esac
    bash "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/aidc" login "$1" --cluster ${AIDC_USER_ASKED:+--user "$AIDC_USER_ASKED"} >&2
}

# aidc_connection_words <name>: a connection as a sentence starts with it.
aidc_connection_words() { case "$1" in local) printf 'this machine' ;; cluster) printf 'the cluster' ;; *) printf '%s' "$1" ;; esac; }
# aidc_place_label <name>: a connection in a table. aidc_place_in <name>: where something is, in a sentence.
aidc_place_label() { case "$1" in local) printf 'this machine' ;; *) printf '%s' "$1" ;; esac; }
aidc_place_in() { case "$1" in local) printf 'on this machine' ;; cluster) printf 'in the cluster' ;; *) printf 'on %s' "$1" ;; esac; }
