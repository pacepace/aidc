# shellcheck shell=bash
# The storage pod's world, for the tests of storage/zfs-keys.sh and scripts/k8s/storage.sh: a zfs and
# a curl stub in <folder>/bin that keep datasets in <folder>/pool and the cluster's objects in
# <folder>/api. The tests put <folder>/bin first on PATH and export T=<folder>.

# zfs_stubs <folder>
zfs_stubs() {
    mkdir -p "$1/bin" "$1/pool" "$1/api" "$1/sa" "$1/keys"
    echo token-of-the-pod > "$1/sa/token"; : > "$1/sa/ca.crt"
# A dataset is a folder with its key, whether it is loaded, and whether something uses it.
cat > "$1/bin/zfs" <<'STUB'
#!/usr/bin/env bash
echo "zfs $*" >> "$T/argv"
[ ! -e "$T/zfs-broken" ] || { echo "internal error" >&2; exit 1; }
verb="$1"; ds="${*: -1}"; d="$T/pool/${ds//\//_}"
gone() { echo "cannot open '$ds': dataset does not exist" >&2; exit 1; }
case "$verb" in
    get) [ -d "$d" ] || gone
        if [ ! -e "$d/key" ]; then printf -- '-\n-\n'; elif [ -e "$d/loaded" ]; then printf '%s\navailable\n' "$ds"; else printf '%s\nunavailable\n' "$ds"; fi ;;
    create) read -r a; read -r b; [ "$a" = "$b" ] && [ ${#a} = 64 ] || exit 1; mkdir "$d" && echo "$a" > "$d/key" && : > "$d/loaded" ;;
    load-key) read -r a; [ ! -e "$T/load-fails" ] || { echo "cannot open '$ds': pool I/O is currently suspended" >&2; exit 1; }
        [ ! -e "$T/load-hangs" ] || exec sleep 20
        [ "$a" = "$(cat "$d/key")" ] || { echo "Key load error: Incorrect key provided" >&2; exit 1; }
        case " $* " in *" -n "*) ;; *) : > "$d/loaded" ;; esac ;;
    unload-key) [ ! -e "$d/busy" ] || { echo "'$ds' is busy" >&2; exit 1; }; rm "$d/loaded" ;;
    destroy) ls -d "$d"_* >/dev/null 2>&1 && { echo "cannot destroy '$ds': filesystem has children" >&2; exit 1; }; rm -r "$d" ;;
    change-key) read -r a; read -r b; [ -e "$d/loaded" ] && [ "$a" = "$b" ] || exit 1; echo "$a" > "$d/key" ;;
    *) exit 1 ;;
esac
STUB
# The API: an object is a file named by its path.
cat > "$1/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$T/argv"
grep -qx 'Authorization: Bearer token-of-the-pod' || { printf 'who\n401'; exit 0; }
all="$*" m="" body="" url="${*: -1}"
while [ $# -gt 0 ]; do case "$1" in -X) m="$2"; shift ;; --data-binary) body="${2#@}"; shift ;; esac; shift; done
p="${url#https://kubernetes.default.svc}"; q="${p#*\?}"; p="${p%%\?*}"; f="$T/api/${p//\//_}"
[ ! -e "$T/api-refuses" ] || ! grep -q "$(cat "$T/api-refuses")" <<<"$m $p" || { printf 'no\n403'; exit 0; }
case "$m $p" in
    "GET /api/v1/namespaces") [ "$q" = "labelSelector=aidc%2Frole%3Duser%2Caidc%2Fencrypted" ] || { printf 'x\n400'; exit 0; }
        jq -Rn '{items: [inputs | {metadata: {name: .}}]}' < "$T/namespaces"; printf '\n200' ;;
    GET*) if [ -e "$f" ]; then cat "$f"; printf '\n200'; else printf 'none\n404'; fi ;;
    DELETE*) if [ -e "$f" ]; then rm "$f"; printf '{}\n200'; else printf 'none\n404'; fi ;;
    PATCH*) case "$all" in *merge-patch*) [ -e "$f" ] || { printf 'none\n404'; exit 0; }
            jq -s '.[0] * .[1]' "$f" "$body" > "$f.new" && mv "$f.new" "$f"; printf '{}\n200'; exit 0 ;; esac
        jq 'if .stringData then .data = (.stringData | map_values(@base64)) | del(.stringData) else . end' "$body" > "$f.new" && mv "$f.new" "$f"; printf '{}\n200' ;;
esac
STUB
chmod +x "$1/bin/"*
}
