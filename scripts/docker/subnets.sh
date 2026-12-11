# shellcheck shell=bash
# The address ranges of the networks aidc makes on Docker (owner ruling 2026-12-11, "Every
# network aidc makes on Docker gets a fixed range"; docs/design-12-kubernetes.md, "The broker on
# Docker").
#
# A network made with no --subnet gets a range from Docker's address pools, and those include
# 192.168.0.0/16 in /20s: one can cover the machine's own LAN, and the host then sends that LAN's
# traffic into the bridge and loses its own devices (seen 2026-12-11: a 192.168.16.0/20 network
# covered a host's 192.168.23.0/24). So aidc never leaves a range to Docker. A session's two
# networks and the git agent's two each get a /24 of docker_network_pool (default 172.29.0.0/16);
# the broker's network has its own setting, claude_broker_subnet (scripts/docker/broker.sh). A
# range is free when no Docker network and no route of the machine Docker runs on (a LAN, a VPN)
# overlaps it. Those routes are read there, by a one-shot container on the host's network: the
# daemon may be another machine's, or Docker Desktop's VM, and this shell's own routes say nothing
# about it.
#
# Sourced by scripts/docker/broker.sh (and through it by aidc create and aidc git setup) and by
# aidc upgrade. Sources the shared libraries itself; its functions report their own failures (on
# stderr) and return non-zero, never die.

# shellcheck source=../lib/common.sh
. "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/lib/common.sh"
# shellcheck source=../lib/config.sh
. "$AIDC_SCRIPTS/lib/config.sh"

# The pool when docker_network_pool does not say. Inside 172.16.0.0/12, never 192.168.0.0/16 or
# 10.0.0.0/8 (where home and office networks and VPNs live), and high in it: a stock daemon hands
# out 172.17, 172.18, ... upward, so a network made before aidc's is unlikely to hold 172.29, and
# 172.31 is left alone (a cloud provider's default private range).
DK_NETWORK_POOL_DEFAULT=172.29.0.0/16
# The broker network's subnet when claude_broker_subnet does not say (scripts/docker/broker.sh makes
# that network; dk_pick_subnets keeps every other network off it, made or not, so both read it here).
DK_BROKER_SUBNET_DEFAULT=172.29.254.0/24
# The label a network moved by aidc carries: the identity the network it replaced had (its id, or
# that one's own label). aidc's MCP server knows a session by it (mcp backend.instance_argv), so
# a session whose network moved is still the same session there.
DK_INSTANCE_LABEL=aidc.instance

# _dk_cidr_int <a.b.c.d/n>: "<first> <last>" as integers, the range the network covers (host bits
# ignored); returns 1 for anything else: an IPv6 network, an octet over 255 or with a leading zero.
_dk_cidr_int() {
    local ip=${1%/*} n=${1##*/} a b c d o
    case "$1" in */*) ;; *) return 1 ;; esac
    case "$n" in ''|*[!0-9]*|0?*) return 1 ;; esac
    [ "$n" -le 32 ] || return 1
    IFS=. read -r a b c d <<<"$ip"
    for o in "$a" "$b" "$c" "$d"; do
        case "$o" in ''|*[!0-9]*|0?*) return 1 ;; esac
        [ "$o" -le 255 ] || return 1
    done
    [ "$ip" = "$a.$b.$c.$d" ] || return 1
    local base=$(( (a << 24) | (b << 16) | (c << 8) | d )) size=$(( 1 << (32 - n) ))
    base=$(( base & ~(size - 1) & 0xFFFFFFFF ))
    printf '%s %s' "$base" "$(( base + size - 1 ))"
}

# _dk_int_ip <integer>: the dotted IPv4 address.
_dk_int_ip() { printf '%d.%d.%d.%d' $(( $1 >> 24 & 255 )) $(( $1 >> 16 & 255 )) $(( $1 >> 8 & 255 )) $(( $1 & 255 )); }

# dk_cidr_setting <key> <default> <shortest> <longest>: the setting <key> of the user's own config
# (never a repo's: these are the machine's networks), or <default>; an IPv4 network's own address
# with a prefix from /<shortest> to /<longest>. Returns 1, saying why, for anything else.
dk_cidr_setting() {
    local key="$1" v r n
    v=$(_aidc_yaml_scalar "$(_aidc_global_config_file)" "$key")
    [ -n "$v" ] || v=$2
    n=${v##*/}
    if ! r=$(_dk_cidr_int "$v") || [ "$n" -lt "$3" ] || [ "$n" -gt "$4" ]; then
        err "${key}: ${v} is not an IPv4 network in CIDR form, a /${3} to a /${4} (e.g. ${2})"
        return 1
    fi
    if [ "$(_dk_int_ip "${r% *}")/${n}" != "$v" ]; then
        err "${key}: ${v} is not a network's own address; did you mean $(_dk_int_ip "${r% *}")/${n}?"
        return 1
    fi
    printf '%s' "$v"
}

# dk_network_pool: docker_network_pool, the range aidc's session and git networks take /24s from.
dk_network_pool() { dk_cidr_setting docker_network_pool "$DK_NETWORK_POOL_DEFAULT" 8 24; }

# dk_broker_subnet: the broker network's subnet, claude_broker_subnet from the user's own config
# or the default (a /8 to a /30). Returns 1, saying why, when the setting is not one.
dk_broker_subnet() { dk_cidr_setting claude_broker_subnet "$DK_BROKER_SUBNET_DEFAULT" 8 30; }

# dk_subnet_within <cidr> <pool>: 0 when the network <cidr> lies inside <pool>.
dk_subnet_within() {
    local a b
    a=$(_dk_cidr_int "$1") && b=$(_dk_cidr_int "$2") || return 1
    [ "${a% *}" -ge "${b% *}" ] && [ "${a#* }" -le "${b#* }" ]
}

# dk_network_subnets <network>: its IPv4 and IPv6 subnets, space-separated (empty for none);
# returns 1 when there is no such network or docker did not answer.
dk_network_subnets() {
    local out
    out=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$1" 2>/dev/null) || return 1
    # shellcheck disable=SC2086  # the subnets as words, blanks dropped
    out=$(printf '%s ' $out)
    printf '%s' "${out% }"
}

# dk_network_ipv4 <network>: its IPv4 subnets only, space-separated (an IPv6 one, which a dual-stack
# daemon adds, is not aidc's to place); returns 1 when there is no such network.
dk_network_ipv4() {
    local all s out=""
    all=$(dk_network_subnets "$1") || return 1
    for s in $all; do _dk_cidr_int "$s" >/dev/null && out="${out:+${out} }${s}"; done
    printf '%s' "$out"
}

# dk_network_off_pool <network> <pool>: 0 when the network is there and an IPv4 subnet of it lies
# outside <pool> (made on a range Docker picked): the one rule for moving a session's or the git
# container's network. 1 otherwise: in the pool, not there, or showing no IPv4 range (nothing to
# go on, and a move takes the session down).
dk_network_off_pool() {
    local have s
    have=$(dk_network_ipv4 "$1") || return 1
    for s in $have; do dk_subnet_within "$s" "$2" || return 0; done
    return 1
}

# dk_network_identity <network>: what aidc's MCP server knows the session by: the network's
# aidc.instance label when it has one (a network aidc moved), else its id. Returns 1 when there
# is no such network.
dk_network_identity() {
    docker network inspect -f "{{with index .Labels \"${DK_INSTANCE_LABEL}\"}}{{.}}{{else}}{{.Id}}{{end}}" "$1" 2>/dev/null
}

# _dk_net_ranges [<network> ...]: "<first> <last> the Docker network <name> (<subnet>)" for each
# IPv4 subnet of every Docker network but those named.
_dk_net_ranges() {
    local name s r skip
    docker network ls --format '{{.Name}}' 2>/dev/null | while IFS= read -r name; do
        [ -n "$name" ] || continue
        for skip in "$@"; do [ "$name" != "$skip" ] || continue 2; done
        for s in $(dk_network_subnets "$name" || true); do
            r=$(_dk_cidr_int "$s") || continue
            printf '%s the Docker network %s (%s)\n' "$r" "$name" "$s"
        done
    done
    return 0
}

# _dk_route_ranges <image>: "<first> <last> the route <net> on <interface>" for each route of the
# machine Docker runs on, read there by a one-shot container from <image> (any image with cat) on
# the host's network. Docker's own bridges are left out (_dk_net_ranges names them), as is a
# default route, which covers everything. Returns 2, printing nothing, when they could not be read.
_dk_route_ranges() {
    local table iface dst mask rest d m first bits x
    table=$(docker run --rm --network host --cap-drop ALL --security-opt no-new-privileges \
        --entrypoint cat "$1" /proc/net/route 2>/dev/null) || return 2
    while read -r iface dst _ _ _ _ _ mask rest; do
        case "$iface" in Iface|''|docker*|br-*|veth*) continue ;; esac
        case "$dst$mask" in *[!0-9A-Fa-f]*) continue ;; esac
        [ "${#dst}" = 8 ] && [ "${#mask}" = 8 ] || continue
        # /proc/net/route holds each address little-endian.
        d=$(( 16#$dst )) m=$(( 16#$mask ))
        d=$(( (d & 255) << 24 | (d >> 8 & 255) << 16 | (d >> 16 & 255) << 8 | (d >> 24 & 255) ))
        m=$(( (m & 255) << 24 | (m >> 8 & 255) << 16 | (m >> 16 & 255) << 8 | (m >> 24 & 255) ))
        [ "$m" != 0 ] || continue
        first=$(( d & m )) bits=0 x=$m
        while [ "$x" != 0 ]; do bits=$(( bits + (x & 1) )); x=$(( x >> 1 )); done
        printf '%s %s the route %s/%s on %s\n' "$first" "$(( first | (~m & 0xFFFFFFFF) ))" \
            "$(_dk_int_ip "$first")" "$bits" "$iface"
    done <<<"$table"
    return 0
}

# dk_taken_ranges <image> [<network> ...]: the ranges in use, as _dk_net_ranges and
# _dk_route_ranges print them (the networks named are left out: those about to be moved).
# Routes that could not be read are said (info), and the ranges are Docker's networks alone.
dk_taken_ranges() {
    local image="$1" routes rc=0
    shift
    _dk_net_ranges "$@"
    routes=$(_dk_route_ranges "$image") || rc=$?
    if [ "$rc" = 2 ]; then
        info "could not read the routes of the machine Docker runs on; ranges are checked against Docker's networks only"
    fi
    [ -z "$routes" ] || printf '%s\n' "$routes"
}

# dk_overlaps <cidr>: of the ranges on stdin (dk_taken_ranges' lines), what each one that
# overlaps <cidr> is, one per line.
dk_overlaps() {
    local want lo hi first last what
    want=$(_dk_cidr_int "$1") || return 0
    lo=${want% *} hi=${want#* }
    while read -r first last what; do
        [ -n "$what" ] || continue
        [ "$first" -le "$hi" ] && [ "$last" -ge "$lo" ] && printf '%s\n' "$what"
    done
    return 0
}

# dk_pick_subnets <count> <image> [<network> ...]: <count> free /24s of docker_network_pool, one
# per line: none overlaps a Docker network (but those named, which are about to be moved), a route
# of the machine Docker runs on, or claude_broker_subnet (the broker's, made or not). The search
# starts at a random /24 and wraps, so two sessions made at once rarely pick the same one (Docker
# refuses the second if they do). Returns 1, saying why, when the setting is wrong or the pool
# has too few left.
dk_pick_subnets() {
    local count="$1" image="$2" pool taken broker r lo n c start i k got=0 cand picked=""
    shift 2
    pool=$(dk_network_pool) || return 1
    taken=$(dk_taken_ranges "$image" "$@")
    if broker=$(dk_broker_subnet 2>/dev/null) \
            && r=$(_dk_cidr_int "$broker"); then
        taken=$(printf '%s\n%s claude_broker_subnet (%s)\n' "$taken" "$r" "$broker")
    fi
    r=$(_dk_cidr_int "$pool"); lo=${r% *}; n=${pool##*/}
    c=$(( 1 << (24 - n) ))
    start=$(( ((RANDOM << 15) | RANDOM) % c ))
    for (( i = 0; i < c && got < count; i++ )); do
        k=$(( (start + i) % c ))
        cand="$(_dk_int_ip $(( lo + (k << 8) )))/24"
        [ -z "$(printf '%s\n%s' "$taken" "$picked" | dk_overlaps "$cand")" ] || continue
        printf '%s\n' "$cand"
        r=$(_dk_cidr_int "$cand")
        picked=$(printf '%s\n%s picked (%s)' "$picked" "$r" "$cand")
        got=$(( got + 1 ))
    done
    if [ "$got" -lt "$count" ]; then
        err "docker_network_pool ${pool} has no free /24 left for ${count} network(s) (Docker's networks and this machine's routes hold the rest); set docker_network_pool in your aidc config to a larger or another free range"
        return 1
    fi
}
