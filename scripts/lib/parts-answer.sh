# shellcheck shell=bash
# What a connection answers about what of aidc's runs there, and what it does when asked to move it:
# docker/versions.sh and k8s/versions.sh, each with its own parts.sh sourced first, which
# supplies parts_versions, parts_images_ready, part_taint, part_roll and session_roll, and where it has
# them parts_blind and parts_settings_ready. Sourced.
#
#   list                  aidc|<version of aidc there>
#                         run|part or session|<name>|<version>|<state>   (parts_versions)
#                         note|<what the list cannot show>
#   taint                 <name>|yes, no or unknown <why>, for each session that is behind
#   ready <kind:name>...  whether these can be moved (images, settings); says what is missing when not
#   roll <kind> <name>    moves one

parts_answer() {
    local what="${1:-}" rows name rc
    shift || true
    case "$what" in
        list)
            rc=0
            rows=$(parts_versions) || rc=$?
            [ "$rc" = 0 ] || { printf '[aidc] error: %s\n' "$rows" >&2; return 1; }
            printf 'aidc|%s\n' "$AIDC_VERSION_TAG"
            [ -n "$rows" ] || return 0
            printf '%s\n' "$rows" | sed 's/^/run|/'
            if declare -F parts_blind >/dev/null && parts_blind; then
                echo "note|this machine has no record of building this version's cluster images: one built again under the same version does not show here (aidc upgrade <name> moves onto it)"
            fi ;;
        taint) for name in $(parts_versions | awk -F'|' '$1 == "session" && $4 == "behind" { print $2 }'); do printf '%s|%s\n' "$name" "$(part_taint "$name" || echo unknown)"; done ;;
        ready)
            ! declare -F parts_settings_ready >/dev/null || parts_settings_ready "$@" || return 1
            parts_images_ready "$@" || { printf '[aidc] error: build the images first (aidc rebuild --on %s)\n' "${AIDC_CONNECTION:-local}" >&2; return 1; } ;;
        roll) case "$1" in part) part_roll "$2" ;; session) session_roll "$2" ;; *) return 2 ;; esac ;;
        *) return 2 ;;
    esac
}
