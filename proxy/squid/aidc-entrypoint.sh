#!/bin/sh
# aidc squid entrypoint wrapper.
#
# If AIDC_DNS_SERVERS is set (space-separated IP list from `aidc create
# --dns ...` or the dns_servers config list), rewrite the dns_nameservers
# line in squid.conf before starting squid. This lets per-session DNS
# override (e.g. ZeroTier-managed DNS for sessions that need to resolve
# overlay-network names) apply to the PROXIED traffic path -- squid does
# its own resolution; the dev container's `dns:` setting only covers
# direct lookups.
#
# /etc/squid is a per-session named volume (initialized from this image's
# files on first use), so the rewrite is scoped to this session and does
# not affect the image or other sessions.
#
# Default (AIDC_DNS_SERVERS empty/unset): squid.conf keeps its baked-in
# Quad9 pair. NET-03's threat-intel DNS layer stays intact unless a
# session explicitly overrides.

set -eu

# Config squid is actually started from. Overridden below when the config has to
# be derived (a DNS override, the aidc-mcp deny rule); the Dockerfile's CMD no
# longer carries `-f` so that this single variable is the only thing that decides
# it. The AIDC_SQUID_* overrides exist for tests/unit/test-squid-entrypoint.sh.
CONF="${AIDC_SQUID_CONF:-/etc/squid/squid.conf}"
DERIVED="${AIDC_SQUID_DERIVED:-/tmp/aidc-squid.conf}"
SQUID_ENTRYPOINT="${AIDC_SQUID_ENTRYPOINT:-/usr/local/bin/entrypoint.sh}"

# Everything derived is written to $DERIVED, never in place: under the 7.x Rock
# squid runs as UID 584792 while /etc/squid is root-owned, so an in-place edit
# fails and squid would start from the UNMODIFIED config, reporting healthy.
#
# The Rock ships no coreutils beyond cat (no cp, mv, cut, head, sed, wc): use
# only sh builtins, cat, grep, awk and perl here. The unit test runs this script
# with exactly those on PATH.
derive_from_conf() {
    if [ "$CONF" != "$DERIVED" ]; then
        cat "$CONF" > "$DERIVED" || {
            echo "[aidc-squid] FATAL: could not copy ${CONF} to ${DERIVED}" >&2
            exit 1
        }
        CONF="$DERIVED"
    fi
}

if [ -n "${AIDC_DNS_SERVERS:-}" ]; then
    # IMPORTANT: we do NOT write the override list into dns_nameservers.
    # Squid's internal resolver only fails over to the next server on
    # TIMEOUT -- a server answering REFUSED (e.g. a split-horizon dnsmasq
    # that serves its own domains to everyone but refuses public-name
    # recursion from this source) is treated as a definitive answer and
    # kills the lookup. With such a server first in dns_nameservers, every
    # public name dies on the fast REFUSED.
    #
    # Docker's embedded DNS (127.0.0.11) DOES fail over on REFUSED. So for
    # override sessions, we REMOVE the dns_nameservers directive entirely;
    # squid then falls back to resolv.conf, which inside the container
    # points at 127.0.0.11. The compose template gives the squid service
    # the same dns: list as the dev container, so the embedded DNS forwards
    # to the override servers with correct failover semantics.
    echo "[aidc-squid] DNS override active (${AIDC_DNS_SERVERS}); removing dns_nameservers so squid resolves via Docker embedded DNS (failover-correct)" >&2

    # Derive to a writable path instead of editing in place. Under the 7.x Rock
    # squid runs as UID 584792 while /etc/squid (and the named volume that
    # inherits its ownership) is root-owned, so an in-place edit there fails
    # with "Cannot make temp name: Permission denied" -- and squid then starts
    # happily from the UNMODIFIED config, reporting healthy while resolving via
    # the wrong nameservers. That silent-success mode is the thing to avoid, so
    # everything below is written to fail loudly instead.
    #
    # ACL file references inside squid.conf are absolute (/etc/squid/*.txt), and
    # the blocklist helper is given its file by absolute path, so both still
    # resolve from the derived copy.
    derive_from_conf
    perl -i -ne 'print unless /^dns_nameservers /' "$DERIVED" || {
        echo "[aidc-squid] FATAL: could not derive DNS-override config from ${CONF}" >&2
        exit 1
    }
    # Verify the edit actually took. Without this the failure above is invisible
    # and the session silently runs on the baked-in Quad9 pair.
    if grep -q '^dns_nameservers ' "$DERIVED"; then
        echo "[aidc-squid] FATAL: dns_nameservers still present in ${DERIVED} after rewrite" >&2
        exit 1
    fi
    # Non-empty sanity check: a truncated config would let squid fall back to
    # defaults, i.e. an open proxy with no blocklist.
    if [ ! -s "$DERIVED" ]; then
        echo "[aidc-squid] FATAL: derived config ${DERIVED} is empty" >&2
        exit 1
    fi
fi

# aidc-mcp (MCP-12). AIDC_MCP_DENY is "addr:port" from the host's mcp config. The
# session's squid otherwise allows every destination for local sources, so a dev
# container could reach aidc-mcp and only its bearer token would stop a request.
# Deny that port ahead of `http_access allow localnet`: on that address, or on
# every destination when aidc-mcp is bound to all interfaces.
if [ -n "${AIDC_MCP_DENY:-}" ]; then
    mcp_addr="${AIDC_MCP_DENY%:*}"
    mcp_port="${AIDC_MCP_DENY##*:}"
    case "$mcp_port" in
        ''|*[!0-9]*) echo "[aidc-squid] FATAL: bad AIDC_MCP_DENY port in '${AIDC_MCP_DENY}'" >&2; exit 1 ;;
    esac
    case "$mcp_addr" in
        ''|*[!0-9a-fA-F:.]*) echo "[aidc-squid] FATAL: bad AIDC_MCP_DENY address in '${AIDC_MCP_DENY}'" >&2; exit 1 ;;
    esac
    derive_from_conf
    rules="acl aidc_mcp_port port ${mcp_port}"
    case "$mcp_addr" in
        0.0.0.0|::) rules="${rules}
http_access deny aidc_mcp_port" ;;
        *) rules="${rules}
acl aidc_mcp_dst dst ${mcp_addr}
http_access deny aidc_mcp_dst aidc_mcp_port" ;;
    esac
    AIDC_MCP_RULES="$rules" perl -i -pe 'if (/^http_access allow localnet/ && !$done) { print "$ENV{AIDC_MCP_RULES}\n"; $done = 1 }' "$DERIVED" || {
        echo "[aidc-squid] FATAL: could not add the aidc-mcp deny rule to ${DERIVED}" >&2
        exit 1
    }
    # Verify it landed BEFORE the allow: a rule after `allow localnet` never matches.
    deny_line=$(awk '/^http_access deny aidc_mcp/ { print NR; exit }' "$DERIVED")
    allow_line=$(awk '/^http_access allow localnet/ { print NR; exit }' "$DERIVED")
    if [ -z "$deny_line" ] || [ -z "$allow_line" ] || [ "$deny_line" -ge "$allow_line" ]; then
        echo "[aidc-squid] FATAL: aidc-mcp deny rule missing or after 'allow localnet' in ${DERIVED}" >&2
        exit 1
    fi
    echo "[aidc-squid] denying aidc-mcp at ${AIDC_MCP_DENY} to this session (MCP-12)" >&2
fi

# The session's own resolver (AIDC_SQUID_RESOLVER=<ipv4>): a resolver beside squid that answers
# the session's relayed names with their relays' addresses and passes every other name on to the
# resolvers squid would otherwise use (Quad9, or the ones the session was given). squid asks it
# alone, so a relayed name reaches its relay, never the address the name has outside.
if [ -n "${AIDC_SQUID_RESOLVER:-}" ]; then
    case "$AIDC_SQUID_RESOLVER" in
        *[!0-9.]*|'') echo "[aidc-squid] FATAL: bad AIDC_SQUID_RESOLVER '${AIDC_SQUID_RESOLVER}' (an IPv4 address)" >&2; exit 1 ;;
    esac
    derive_from_conf
    perl -i -ne 'print unless /^dns_nameservers /' "$DERIVED" || {
        echo "[aidc-squid] FATAL: could not set the resolver in ${DERIVED}" >&2
        exit 1
    }
    # A failed lookup is remembered 5 s, not squid's minute: the resolver restarts within a
    # second when a domain relay changes, and a lookup that met that second must not fail on.
    AIDC_RESOLVER_LINE="dns_nameservers ${AIDC_SQUID_RESOLVER}
negative_dns_ttl 5 seconds" perl -i -pe 'if (/^# ACL definitions/ && !$done) { print "$ENV{AIDC_RESOLVER_LINE}\n\n"; $done = 1 }' "$DERIVED" || {
        echo "[aidc-squid] FATAL: could not set the resolver in ${DERIVED}" >&2
        exit 1
    }
    if [ "$(grep -c '^dns_nameservers ' "$DERIVED")" != 1 ] || ! grep -qx "dns_nameservers ${AIDC_SQUID_RESOLVER}" "$DERIVED"; then
        echo "[aidc-squid] FATAL: the resolver line is not the one dns_nameservers in ${DERIVED}" >&2
        exit 1
    fi
    echo "[aidc-squid] resolving through the session's resolver at ${AIDC_SQUID_RESOLVER}" >&2
fi

# The session's relays (AIDC_SQUID_RELAYS=<file>, NET-15): a name the session relays with
# `aidc egress add` is let through, ahead of the public-only rule below, which would refuse its
# private address. It reaches the relay (the resolver above answers it so), which goes only to
# the one address and port it was made for. The list is read by a helper that follows the file
# as it changes, so a relay added or removed is live; answers are cached for 5 seconds.
if [ -n "${AIDC_SQUID_RELAYS:-}" ]; then
    if [ -z "${AIDC_SQUID_RESOLVER:-}" ]; then
        echo "[aidc-squid] FATAL: AIDC_SQUID_RELAYS needs AIDC_SQUID_RESOLVER: without it a relayed name would resolve to its address outside, not its relay" >&2
        exit 1
    fi
    case "$AIDC_SQUID_RELAYS" in
        /*) : ;;
        *) echo "[aidc-squid] FATAL: AIDC_SQUID_RELAYS must be an absolute path, got '${AIDC_SQUID_RELAYS}'" >&2; exit 1 ;;
    esac
    derive_from_conf
    rules="external_acl_type aidc_relays ttl=5 negative_ttl=5 children-max=1 children-startup=1 concurrency=100 %DST /usr/local/bin/aidc-relay-helper ${AIDC_SQUID_RELAYS}
acl aidc_relayed external aidc_relays
http_access allow aidc_relayed"
    AIDC_RELAY_RULES="$rules" perl -i -pe 'if (/^http_access allow localnet/ && !$done) { print "$ENV{AIDC_RELAY_RULES}\n"; $done = 1 }' "$DERIVED" || {
        echo "[aidc-squid] FATAL: could not add the relay rule to ${DERIVED}" >&2
        exit 1
    }
    relay_line=$(awk '/^http_access allow aidc_relayed/ { print NR; exit }' "$DERIVED")
    allow_line=$(awk '/^http_access allow localnet/ { print NR; exit }' "$DERIVED")
    if [ -z "$relay_line" ] || [ -z "$allow_line" ] || [ "$relay_line" -ge "$allow_line" ]; then
        echo "[aidc-squid] FATAL: relay rule missing or after 'allow localnet' in ${DERIVED}" >&2
        exit 1
    fi
    echo "[aidc-squid] the session's relayed names go to their relays (${AIDC_SQUID_RELAYS})" >&2
fi

# Public addresses only (AIDC_PUBLIC_ONLY=1): the git container's proxy (aidc git start on
# Docker) and every Kubernetes session's proxy, the same intent as the NetworkPolicy of the git
# pod and of a session's proxy pod. The git container sits on an internal network with this
# proxy as its only way out; denying every private, loopback,
# link-local, shared and multicast destination keeps a GitHub login held there from being
# walked to the host, the LAN or another container. squid resolves the name it is asked for and
# checks every address it gets (dst), so a public name pointing at a private address is refused.
# IPv4-mapped IPv6 (::ffff:a.b.c.d) needs no range of its own: squid holds every IPv4 address in
# that form, so the IPv4 ranges match it (and ::ffff:0:0/96 would refuse every IPv4 address:
# checked live). The IPv6 forms that carry an IPv4 address to a translator are refused whole:
# NAT64 (64:ff9b::/96, 64:ff9b:1::/48) and 6to4 (2002::/16); the git proxy's network is IPv4.
# It resolves through Quad9 only, as squid.conf's dns_nameservers says (the git pod's
# NetworkPolicy intent): never the host's or Docker's resolvers, which may answer internal
# names, so AIDC_DNS_SERVERS (which drops that line) is refused here. The one exception is a
# Kubernetes session whose user named their own resolvers (aidc create --dns): its proxy sets
# AIDC_DNS_USER_CHOSEN=1 with them. The address check above still applies to every answer, so a
# resolver that answers internal names gets those names refused, never reached.
if [ "${AIDC_PUBLIC_ONLY:-}" = 1 ]; then
    if [ -n "${AIDC_DNS_SERVERS:-}" ] && [ "${AIDC_DNS_USER_CHOSEN:-}" != 1 ]; then
        echo "[aidc-squid] FATAL: the public-only proxy resolves through Quad9 only; AIDC_DNS_SERVERS is not taken" >&2
        exit 1
    fi
    derive_from_conf
    # The session's resolver passes every name it does not answer itself on to Quad9 (or the
    # user's own), so it stands in for the Quad9 line.
    if [ -z "${AIDC_DNS_SERVERS:-}" ] && [ -z "${AIDC_SQUID_RESOLVER:-}" ] && ! grep -qx 'dns_nameservers 9\.9\.9\.9 149\.112\.112\.112' "$DERIVED"; then
        echo "[aidc-squid] FATAL: the public-only proxy needs 'dns_nameservers 9.9.9.9 149.112.112.112' in ${CONF}" >&2
        exit 1
    fi
    rules="acl aidc_not_public dst 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4 ::1 fc00::/7 fe80::/10 64:ff9b::/96 64:ff9b:1::/48 2002::/16
http_access deny aidc_not_public"
    AIDC_PUBLIC_RULES="$rules" perl -i -pe 'if (/^http_access allow localnet/ && !$done) { print "$ENV{AIDC_PUBLIC_RULES}\n"; $done = 1 }' "$DERIVED" || {
        echo "[aidc-squid] FATAL: could not add the public-only rule to ${DERIVED}" >&2
        exit 1
    }
    deny_line=$(awk '/^http_access deny aidc_not_public/ { print NR; exit }' "$DERIVED")
    allow_line=$(awk '/^http_access allow localnet/ { print NR; exit }' "$DERIVED")
    if [ -z "$deny_line" ] || [ -z "$allow_line" ] || [ "$deny_line" -ge "$allow_line" ]; then
        echo "[aidc-squid] FATAL: public-only rule missing or after 'allow localnet' in ${DERIVED}" >&2
        exit 1
    fi
    echo "[aidc-squid] public addresses only: private, loopback, link-local and shared destinations are refused" >&2
fi

# The resolver in this container (AIDC_SQUID_SELF_RESOLVER=1, Docker): aidc-squid-resolver on
# 127.0.0.1:53, started before squid and started again whenever it exits, so it lives and dies
# with squid (on Kubernetes the names container of the same pod serves instead). It needs the
# resolver above (AIDC_SQUID_RESOLVER) to be 127.0.0.1.
if [ "${AIDC_SQUID_SELF_RESOLVER:-}" = 1 ]; then
    if [ "${AIDC_SQUID_RESOLVER:-}" != 127.0.0.1 ]; then
        echo "[aidc-squid] FATAL: AIDC_SQUID_SELF_RESOLVER needs AIDC_SQUID_RESOLVER=127.0.0.1, got '${AIDC_SQUID_RESOLVER:-}'" >&2
        exit 1
    fi
    RESOLVER_BIN="${AIDC_SQUID_RESOLVER_BIN:-/usr/local/bin/aidc-squid-resolver}"
    # (perl for the pause: the image has no sleep)
    ( while :; do perl "$RESOLVER_BIN"; echo "[aidc-squid] the resolver exited; starting it again" >&2; perl -e "sleep 1"; done ) &
    echo "[aidc-squid] resolving through this container's resolver (${RESOLVER_BIN})" >&2
fi

# A squid that was killed, or lost with the machine, leaves its PID file in the container, naming
# the PID the next one gets too (1): squid then says it is already running, at every restart.
PID_FILE="${AIDC_SQUID_PID:-/run/squid.pid}"
if [ -e "$PID_FILE" ]; then
    perl -e 'unlink $ARGV[0] or die "$!\n"' "$PID_FILE" \
        || { echo "[aidc-squid] FATAL: could not remove ${PID_FILE}, left by an earlier squid" >&2; exit 1; }
fi

# Chain to the base image's entrypoint, passing the effective config path.
#
# NB: the 7.x Rock's own ENTRYPOINT is `pebble enter`, which we deliberately
# replace -- aidc supervises the container with compose (restart policy +
# healthcheck), so pebble's service management is redundant. entrypoint.sh is
# still shipped in the Rock and is what pebble itself would invoke: it tails the
# squid logs to stdout, pre-creates cache dirs, then execs squid. Calling it by
# absolute path since our PATH assumptions shouldn't depend on the base's.
#
# `-f` is supplied here rather than in CMD so the DNS-override branch can steer
# it; CMD carries only the run-mode flags.
exec "$SQUID_ENTRYPOINT" -f "$CONF" "$@"
