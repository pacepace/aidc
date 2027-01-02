# shellcheck shell=bash
# Which aidc user of the cluster a command acts as (CLI-32): `--user <name>` for one command, else
# the one kept by `aidc user use <name>`, else the config's kubernetes.user, else the login name.
#
# A connection's command settles it once (lib/connections.sh) and exports AIDC_ACT_AS, set only when it is not this machine's
# own user; scripts/k8s/lib.sh (k8s_act_as) then uses that user's credentials and settings. Docker
# has no users, so nothing on Docker reads it.
# shellcheck source=config.sh
declare -F _aidc_global_config_file >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/config.sh"

aidc_act_as_file() { printf '%s/user' "${AIDC_CONNECTION_DIR:-${HOME}/.config/aidc}"; }   # one a connection

# aidc_own_user: this machine's own user, as k8s_load_settings reads it.
aidc_own_user() {
    local cfg u=""
    cfg=$(_aidc_global_config_file)
    if [ -n "$cfg" ]; then
        if _aidc_has_yq; then u=$(aidc_yq '.kubernetes.user' "$cfg" 2>/dev/null) || u=""; fi
        [ "$u" != null ] || u=""
        [ -n "$u" ] || u=$(_aidc_yaml_nested "$cfg" kubernetes user)
    fi
    printf '%s' "${u:-$(id -un)}"
}

# aidc_kept_user: the user `aidc user use` kept, or nothing.
aidc_kept_user() {
    local f
    f=$(aidc_act_as_file)
    [ ! -f "$f" ] || head -n1 "$f" | tr -d '[:space:]'
}

# aidc_act_as_valid <name>: a DNS label, as aidc user add takes it.
aidc_act_as_valid() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }

# aidc_act_as_own_only <command> [args]: whether the command is about this machine, or the cluster as its
# admin sees it, and never about one user's area: a kept user does not touch it.
aidc_act_as_own_only() {
    # A user's encrypted storage on the cluster is theirs; the rest of storage is this machine's.
    if [ "${1:-}" = storage ]; then
        case "${2:-}" in unlock|lock|keys) return 1 ;; esac
        case " $* " in *" --cluster "*) return 1 ;; esac
    fi
    case "${1:-}" in help|connection|login|user|k8s|rebuild|update|images|sync|storage|claude-token) return 0 ;; esac
    return 1
}
