#!/bin/sh
# aidc-names: a session's names (NET-15, NET-13's cluster form), beside its squid. dnsmasq, run
# here and restarted when what it serves changes:
#
#   - squid's resolver, on 127.0.0.1 only (it shares squid's network namespace, so only squid
#     and the proxy's own containers reach it): each relayed name answered with its relay, every
#     other name passed on to AIDC_RESOLVER_UPSTREAM (Quad9, or the session's own resolvers). A
#     relayed name reaches its relay through squid too (owner ruling 2026-12-04: an HTTP client
#     that used the proxy settings got squid's refusal). --filter-AAAA: the session is IPv4, and
#     a relayed name's IPv6 address outside would bypass its relay.
#   - with AIDC_NAMES_SESSION=1 (Kubernetes), also the dev pod's only nameserver, on the pod's
#     own address: the same names and no upstream (--no-resolv, no server), so it refuses every
#     other name and a lookup cannot leave around squid. --except-interface turns off dnsmasq's
#     default of answering only its own subnet (queries come from the dev pod, through the
#     proxy's Service).
#
# What it serves, in AIDC_NAMES_DIR (aidc writes it: scripts/k8s/net.sh, scripts/lib/egress.sh):
#   hosts            "<ip> <name>..." (Kubernetes: each relay's Service, the --network Services);
#                    followed by inotify (--hostsdir), so a change is served within a second
#   relay/domains    "<ip> <domain>": a domain relay, the domain and every name under it
#   relay/targets    "<name> <container>" (Docker): a relayed name ("*.<domain>" for a domain
#                    relay), answered with the address Docker's DNS gives its relay container
# A domain or a target needs a dnsmasq option, read at start only, so dnsmasq is restarted when
# what they render to changes (checked every 2 s; a lookup in that moment is retried by its
# client). --hostsdir skips files whose name starts with a dot: writes go to one first.

set -u
d="${AIDC_NAMES_DIR:-/var/aidc/names}"
# Where its working files go (a test points it elsewhere).
t="${AIDC_NAMES_TMP:-/tmp}"
r="$d/relay"
srv=""
for u in ${AIDC_RESOLVER_UPSTREAM:-9.9.9.9 149.112.112.112}; do srv="$srv --server=$u"; done

# The options the domains and targets render to.
render() {
    if [ -s "$r/domains" ]; then
        awk 'NF == 2 { print "address=/" $2 "/" $1 }' "$r/domains"
    fi
    if [ -s "$r/targets" ]; then
        while read -r name ct; do
            [ -n "${ct:-}" ] || continue
            ip=$(nslookup "$ct" 127.0.0.11 2>/dev/null | awk '/^Address/ && $NF !~ /:53$/ { a = $NF } END { print a }')
            case "$ip" in ''|*[!0-9.]*) continue ;; esac
            case "$name" in
                '*.'*) printf 'address=/%s/%s\n' "${name#\*.}" "$ip" ;;
                *) printf 'host-record=%s,%s\n' "$name" "$ip" ;;
            esac
        done < "$r/targets"
    fi
}

mkdir -p "$r" 2>/dev/null || true
while :; do
    render > "$t/aidc-names.conf"
    a=""
    if [ "${AIDC_NAMES_SESSION:-0}" = 1 ]; then
        dnsmasq -k --no-resolv --no-hosts --no-poll --hostsdir="$d" --conf-file="$t/aidc-names.conf" \
            --bind-interfaces --except-interface=lo --pid-file="$t/aidc-names-session.pid" --log-facility=- &
        a=$!
    fi
    # shellcheck disable=SC2086  # one --server a word
    dnsmasq -k --no-resolv --no-hosts --no-poll --hostsdir="$d" --conf-file="$t/aidc-names.conf" \
        --bind-interfaces --interface=lo --listen-address=127.0.0.1 --filter-AAAA $srv \
        --pid-file="$t/aidc-names-resolver.pid" --log-facility=- &
    b=$!
    while :; do
        sleep 2
        kill -0 "$b" 2>/dev/null || break
        if [ -n "$a" ]; then kill -0 "$a" 2>/dev/null || break; fi
        render > "$t/aidc-names.next"
        cmp -s "$t/aidc-names.next" "$t/aidc-names.conf" || break
    done
    # shellcheck disable=SC2086  # $a is empty or one pid
    kill $a "$b" 2>/dev/null
    # shellcheck disable=SC2086
    wait $a "$b" 2>/dev/null
    sleep 1
done
