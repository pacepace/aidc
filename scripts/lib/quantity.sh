# shellcheck shell=bash
# CPU and memory sizes as `aidc create` takes them on both backends (--cpu, --memory,
# --cpu-limit, --memory-limit): Kubernetes' quantity grammar, so a size means the same on Docker
# as in the cluster. Checked before anything is made: a bad size is a message, not a half-made
# session (the API server refuses a manifest with one; compose refuses the file).
#
# Self-contained: only printf, grep, sed and awk.

# aidc_cpu_milli <quantity>: the CPU quantity in millicores ("2", "1.5", "500m"), or returns 1.
aidc_cpu_milli() {
    case "$1" in
        *m) printf '%s' "${1%m}" | grep -Ex '[1-9][0-9]{0,6}' >/dev/null || return 1; printf '%s' "${1%m}" ;;
        *) printf '%s' "$1" | grep -Ex '[0-9]{1,4}(\.[0-9]{1,3})?' >/dev/null || return 1
           awk -v q="$1" 'BEGIN { m = int(q * 1000 + 0.5); if (m < 1) exit 1; print m }' ;;
    esac
}

# aidc_memory_bytes <quantity>: the memory quantity in bytes ("8Gi", "512Mi", "8G", "512k",
# "1073741824"), or returns 1. Kubernetes' quantity grammar: binary suffixes Ki Mi Gi Ti Pi Ei,
# decimal k M G T P E (lower-case k: "512K" is not a quantity, and the API server would refuse it
# partway through a create). Left out on purpose: the milli suffix m (0.5 bytes, always a typo
# for Mi in a memory size) and exponents (8e9).
aidc_memory_bytes() {
    local n u
    printf '%s' "$1" | grep -Ex '[0-9]{1,13}(\.[0-9]{1,3})?(Ki|Mi|Gi|Ti|Pi|Ei|k|M|G|T|P|E)?' >/dev/null || return 1
    n=$(printf '%s' "$1" | sed -E 's/([KMGTPE]i|[kMGTPE])$//') u="${1#"$n"}"
    awk -v n="$n" -v u="$u" 'BEGIN {
        f["Ki"] = 1024; f["Mi"] = 1024^2; f["Gi"] = 1024^3; f["Ti"] = 1024^4; f["Pi"] = 1024^5; f["Ei"] = 1024^6
        f["k"] = 1e3; f["M"] = 1e6; f["G"] = 1e9; f["T"] = 1e12; f["P"] = 1e15; f["E"] = 1e18; f[""] = 1
        b = n * f[u]; if (b < 1) exit 1; printf "%.0f\n", b }'
}
