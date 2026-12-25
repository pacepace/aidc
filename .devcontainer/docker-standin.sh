#!/usr/bin/env bash
# docker in an aidc session: Docker's own CLI, with the session's proxy settings given to image
# builds. A session reaches the internet through its proxy alone, and a build step inherits none of
# its environment, so a plain `docker build` could not install a package: names did not even resolve.
#
# Only builds. The other way to do this, `proxies` in ~/.docker/config.json, also puts the settings
# into every container that runs, and containers that call each other by name would then ask the
# proxy for each other.
#
#   docker build, docker image build, docker builder build, docker buildx build (or b),
#   docker compose build
#
# each get --build-arg for HTTP_PROXY, HTTPS_PROXY, NO_PROXY and the lower-case three. Docker keeps
# these six out of the image, its history and the build cache's key. One the caller gives is left as
# given. Every other command goes to Docker's CLI untouched, `docker compose up --build` and
# `docker buildx bake` included: they take no --build-arg.
set -u

REAL="${AIDC_DOCKER_CLI:-/usr/bin/docker}"
args=("$@")
n=$#
i=0

# skip_options <option that takes a value>...: moves i past the options that stand before a
# subcommand.
skip_options() {
    local o
    while [ "$i" -lt "$n" ]; do
        case "${args[$i]}" in
            -?*)
                for o in "$@"; do [ "${args[$i]}" = "$o" ] && { i=$((i + 1)); break; }; done
                i=$((i + 1)) ;;
            *) return 0 ;;
        esac
    done
}
word() { [ "$i" -lt "$n" ] && printf '%s' "${args[$i]}"; }

is_build() {
    skip_options -c --context -H --host --config -l --log-level --tlscacert --tlscert --tlskey
    case "$(word)" in
        build) return 0 ;;
        image|builder) i=$((i + 1)); [ "$(word)" = build ] ;;
        buildx) i=$((i + 1)); skip_options --builder; case "$(word)" in build|b) return 0 ;; esac; return 1 ;;
        compose)
            i=$((i + 1))
            skip_options -f --file -p --project-name --profile --env-file --project-directory --ansi --parallel --progress
            [ "$(word)" = build ] ;;
        *) return 1 ;;
    esac
}

# given <name>: the caller's own --build-arg for it.
given() {
    local a prev=""
    for a in "${args[@]}"; do
        case "$a" in "--build-arg=$1"|"--build-arg=$1="*) return 0 ;; esac
        [ "$prev" = --build-arg ] && case "$a" in "$1"|"$1="*) return 0 ;; esac
        prev="$a"
    done
    return 1
}

# reachable <url>: the proxy by its address. On Docker the session knows it by a name that only its
# own network's DNS answers, which a build step cannot ask; on a cluster it is an address already.
reachable() {
    local url="$1" host ip
    host="${url#*://}"; host="${host##*@}"; host="${host%%[:/]*}"
    case "$host" in ""|*[!0-9.]*) ;; *) printf '%s' "$url"; return ;; esac
    ip=$([ -n "$host" ] && getent ahostsv4 "$host" 2>/dev/null | awk 'NR == 1 {print $1}')
    if [ -n "$ip" ]; then url="${url/"$host"/$ip}"
    else echo "aidc: the address of the session's proxy (${host}) is not known, so this build may not reach the internet" >&2; fi
    printf '%s' "$url"
}

if [ "$n" -gt 0 ] && is_build; then
    extra=()
    for v in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy; do
        val="${!v:-}"
        [ -n "$val" ] || continue
        given "$v" && continue
        case "$v" in NO_PROXY|no_proxy) ;; *) val=$(reachable "$val") ;; esac
        extra+=(--build-arg "$v=$val")
    done
    # Right after the subcommand: what the caller wrote after it keeps its order.
    [ "${#extra[@]}" -eq 0 ] || set -- "${args[@]:0:i+1}" "${extra[@]}" "${args[@]:i+1}"
fi
exec "$REAL" "$@"
