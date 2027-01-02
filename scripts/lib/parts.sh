#!/usr/bin/env bash
# What of aidc's runs, and on which version: read by `aidc status` (scripts/versions.sh) and `aidc
# upgrade --all` (scripts/upgrade-all.sh). Sourced. Each backend's list is parts_versions
# (docker/parts.sh, k8s/parts.sh).

# parts_merge: rows of the same thing (a session's containers) as one: behind when any is, else
# unknown when any is, else current. Parts first, then sessions, each by name.
parts_merge() {
    awk -F'|' '
        function rank(s) { return s == "behind" ? 3 : (s == "current" ? 1 : 2) }
        { k = $1 "|" $2; if (!(k in st) || rank($4) > rank(st[k])) { st[k] = $4; v[k] = $3 } }
        END { for (k in st) print k "|" v[k] "|" st[k] }' | sort
}

# parts_of <backend>: that backend's rows, in a process of its own (both backends' files define
# the same functions); returns 2, saying why on stdout, when it could not be asked.
parts_of() {
    (
        set +e
        case "$1" in
            docker) . "$AIDC_SCRIPTS/docker/parts.sh" ;;
            kubernetes) . "$AIDC_SCRIPTS/k8s/parts.sh"; export AIDC_K8S_LOGIN_QUIET=1
                { k8s_load_settings && k8s_login_ok; } 2>&1 || exit 2 ;;
        esac
        parts_versions
    )
}

# parts_backends: the backends to read, one a line: the one of the connection --on names, else this machine's
# Docker when it has it, and the cluster when one is configured.
parts_backends() {
    case "${AIDC_BACKEND_FLAG:-}" in
        docker) echo docker; return ;;
        kubernetes|k8s) echo kubernetes; return ;;
    esac
    ! command -v docker >/dev/null 2>&1 || echo docker
    ! bash "$AIDC_SCRIPTS/k8s/session-where.sh" --configured || echo kubernetes
}

# parts_note <backend>: what its list cannot show from here, a line, or nothing.
parts_note() {
    [ "$1" = kubernetes ] || return 0
    (
        set +e
        . "$AIDC_SCRIPTS/k8s/parts.sh"; export AIDC_K8S_LOGIN_QUIET=1; k8s_load_settings 2>/dev/null || exit 0
        parts_blind && printf "this machine has no record of building this version's cluster images: one built again under the same version does not show here (aidc upgrade <name> moves onto it)\n"
        exit 0
    )
}

# parts_where <backend>: its name in a table; parts_on: the switch that says it.
parts_on() { case "$1" in docker) printf -- '--on local' ;; *) printf -- '--on %s' "${AIDC_CONNECTION:-cluster}" ;; esac; }
parts_where() { case "$1" in docker) printf 'this machine' ;; *) printf '%s' "${AIDC_CONNECTION:-cluster}" ;; esac; }
