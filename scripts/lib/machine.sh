# shellcheck shell=bash
# This machine's own id: what a shared connection (docs/guide/connections.md) and the settings
# template of aidc sync name it by. Sourced. Defines no die/err: it reports its own failures.

# aidc_machine_id: made once, and kept in this machine's aidc config dir. A host name alone is no
# identity: machines can share one (WSL distributions on one PC, cloned VMs) and a Mac's can change
# with the network it joins.
aidc_machine_id() {
    local f="${HOME}/.config/aidc/machine-id" id=""
    [ ! -f "$f" ] || id=$(head -c 64 "$f" | tr -cd '0-9a-f')
    if [ "${#id}" != 32 ]; then
        id=$(od -An -N16 -tx1 /dev/urandom | tr -cd '0-9a-f')
        [ "${#id}" = 32 ] || { printf "[aidc] error: could not make this machine's id\n" >&2; return 1; }
        { mkdir -p "${HOME}/.config/aidc" && printf '%s\n' "$id" > "$f"; } \
            || { printf "[aidc] error: could not write %s (this machine's id)\n" "$f" >&2; return 1; }
    fi
    printf '%s' "$id"
}
