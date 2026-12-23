#!/usr/bin/env bash
# Unit tests for require_encryption (SEC-10) in `aidc create` on Docker: a repo that asks for
# encrypted storage is refused before anything is made unless every place its content would go to is
# shown to be encrypted; who may ask, and that nobody can take another's asking back.
#
# Runs the whole create through the CLI. docker is a stub that answers as a host with the images
# built; findmnt says which made-up disk holds a path. HOME is a scratch folder.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/require-encryption-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
WS="$SCRATCH/home/code" P="$SCRATCH/home/code/proj"
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/home/.claude" "$P/.aidc" "$WS/other/.aidc"
for t in yq jq envsubst; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done
assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}

# docker stub: logs each call to $D_LOG and answers as a host where a session comes up.
cat > "$SCRATCH/bin/docker" <<'STUB_ENC_DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
a="$*"
case "$a" in
    "info --format {{.NCPU}}") echo "${D_NCPU:-32}"; exit 0 ;;
    info*) echo "/var/lib/docker|Ubuntu|[]"; exit 0 ;;
    "context inspect"*) echo unix:///var/run/docker.sock; exit 0 ;;
    "ps "*) exit 0 ;;
    "inspect aidc-"*"-dev"|"network inspect "*) exit 1 ;;
    "image inspect "*|"volume inspect "*) exit 0 ;;
    "inspect --format {{.State.Health.Status}} "*) echo healthy; exit 0 ;;
    "inspect aidc-demo-squid --format {{range .Config.Env}}{{println .}}{{end}}") echo AIDC_SQUID_SELF_RESOLVER=1; exit 0 ;;
    "logs "*) echo '[aidc-user-main] ready (tmux running, sleeping forever)'; exit 0 ;;
    "compose version"*) echo "Docker Compose version v2.40.0"; exit 0 ;;
    compose*" up "*|compose*" up")
        prev=""; for w in "$@"; do [ "$prev" = -f ] && cp "$w" "$D_COMPOSE"; prev="$w"; done; exit 0 ;;
esac
exit 0
STUB_ENC_DOCKER
cat > "$SCRATCH/bin/findmnt" <<'STUB_ENC_FINDMNT'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -T) p="$2"; shift 2 ;; -o) o="$2"; shift 2 ;; *) shift ;; esac; done
[ "$o" = FSTYPE ] && { echo ext4; exit 0; }
case "$p" in ${BARE:-/nothing}*) echo /dev/xbare ;; *) echo /dev/xcrypt ;; esac
STUB_ENC_FINDMNT
printf '#!/bin/sh\ncase "$1" in -r) echo 6.8 ;; *) echo Linux ;; esac\n' > "$SCRATCH/bin/uname"
printf '#!/bin/sh\nexit 1\n' > "$SCRATCH/bin/kubectl"
chmod +x "$SCRATCH/bin/"*
mkdir -p "$SCRATCH/sys/class/block/xbare" "$SCRATCH/sys/class/block/xcrypt/dm"
echo CRYPT-LUKS2-x > "$SCRATCH/sys/class/block/xcrypt/dm/uuid"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
export HOME="$SCRATCH/home" D_LOG="$SCRATCH/docker.log" D_COMPOSE="$SCRATCH/compose.yml"
export AIDC_SYSFS="$SCRATCH/sys" AIDC_PROC_SWAPS=/dev/null
unset DOCKER_HOST AIDC_HOST_HOME XDG_STATE_HOME XDG_CONFIG_HOME AIDC_SYNCTHING_CONFIG BARE
for t in docker findmnt kubectl uname; do
    [ "$(command -v "$t")" = "$SCRATCH/bin/$t" ] || { echo "refusing to run: $t is not the stub"; exit 1; }
done
G="$HOME/.config/aidc/config.yaml"
AUDIT="$HOME/aidc-audit"
# user [line]: the user's config. The scratchpad bridge makes a folder under the real /tmp when a
# create goes through, so it is off but in the one case that is refused for it.
user() { printf 'share_scratchpad: %s\n%s\n' "${PAD:-false}" "${1:-}" > "$G"; }
# create [args]: "made", or "refused" with nothing left behind, else what went wrong. OUT has the
# output (this runs in the calling shell).
create() {
    local rc=0
    rm -rf "$AUDIT" "$D_COMPOSE"; : > "$D_LOG"
    OUT=$(bash "$AIDC_ROOT/scripts/aidc" create demo --backend docker "$@" 2>&1) || rc=$?
    if [ "$rc" = 0 ] && [ -f "$D_COMPOSE" ]; then R=made
    elif [ "$rc" != 0 ] && [ ! -e "$AUDIT" ] && [ ! -e "$D_COMPOSE" ] && ! grep -E 'run|create|up' "$D_LOG" >/dev/null; then
        case "$OUT" in *"requires encrypted storage"*) R=refused ;; *) R="failed: $(printf '%s' "$OUT" | tail -2)" ;; esac
    else R="half made ($rc): $(printf '%s' "$OUT" | tail -2)"; fi
}
says() { case "$OUT" in *"$1"*) echo yes ;; *) echo "no: $OUT" ;; esac; }
asks() { printf '%s\n' "$2" > "$1/.aidc/config.yaml"; }
nobody() { user; rm -f "$P/.aidc/config.yaml" "$WS/other/.aidc/config.yaml"; }

echo "=== the repo asks ==="
nobody; export BARE="$HOME/.claude"
create --repo "$P"; assert_eq "nobody asks: a bare disk is no matter" made "$R"
asks "$P" 'require_encryption: true'
create --repo "$P"; assert_eq "Claude's folder on a bare disk: refused, nothing made" refused "$R"
assert_eq "...naming the place, the disk and who asked" yes "$(says "Claude's folder ($HOME/.claude): a plain disk")"
assert_eq "...and not the ones that are encrypted" no "$(case "$OUT" in *"the repo ("*) echo yes ;; *) echo no ;; esac)"
BARE=/nothing; create --repo "$P"; assert_eq "every place encrypted: made" made "$R"
BARE=/var/lib/docker; create --repo "$P"; assert_eq "Docker's storage counts" refused "$R"
BARE="$AUDIT"; create --repo "$P"; assert_eq "the audit folder counts before it exists" "refused" "$(BARE="$HOME"; create --repo "$P"; echo "$R")"
BARE=/tmp; PAD=true user; create --repo "$P"; assert_eq "/tmp counts" refused "$R"
user; create --repo "$P"; assert_eq "...unless the session does not use it" made "$R"
echo "=== every folder of this machine a session writes to is one of the places ==="
binds=$(yq -o=json '.services[].volumes // []' "$D_COMPOSE" | jq -r '.[] | if type == "string" then . else "\(.source):\(.target):\(if .read_only then "ro" else "rw" end)" end' \
    | grep '^/' | grep -vE ':ro(,|$)' | cut -d: -f1 | sort -u)
assert_eq "the compose file binds some (else this checks nothing)" yes "$([ "$(printf '%s\n' "$binds" | grep -c .)" -ge 4 ] && echo yes || echo "$binds")"
places=$(AIDC_SCRIPTS="$AIDC_ROOT/scripts"; . "$AIDC_ROOT/scripts/lib/encryption.sh"; aidc_enc_places "$P" "$AUDIT" "$P")
for b in $binds; do
    [ "$b" != /var/run/docker.sock ] || continue   # a socket holds nothing
    in=no
    while IFS='|' read -r _ p; do case "$b/" in "$p"/*) in=yes ;; esac; done <<< "$places"
    assert_eq "${b#"$SCRATCH"} is in one" yes "$in"
done
BARE="$HOME/.local/state/aidc-mcp"; create --repo "$P"; assert_eq "the MCP server's copies of conversations count" refused "$R"
mkdir -p "$SCRATCH/bare" "$HOME/.claude/projects"; ln -s "$SCRATCH/bare" "$HOME/.claude/projects/-some-repo"
BARE="$SCRATCH/bare"; create --repo "$P"; assert_eq "one repo's conversations linked to a bare disk count" refused "$R"
rm "$HOME/.claude/projects/-some-repo"
echo "=== who else can ask, and who can take it back ==="
BARE="$HOME/.claude"; nobody; user 'require_encryption: true'
create --repo "$P"; assert_eq "the user, for every repo" refused "$R"
asks "$P" 'require_encryption: false'
create --repo "$P"; assert_eq "...which a repo cannot turn off" refused "$R"
create --repo "$P" --trust-repo-config; assert_eq "...trusted or not" refused "$R"
nobody; user 'require_encryption: false'; asks "$P" 'require_encryption: true'
create --repo "$P"; assert_eq "nor the user what the repo asks" refused "$R"
nobody; asks "$WS/other" 'require_encryption: true'
create --repo "$P"; assert_eq "a repo beside it, not in the session, does not count" made "$R"
create --repo "$P" --workspace "$WS"; assert_eq "...in a workspace session it does" refused "$R"
nobody; asks "$P" 'require_encryption: true'; git init -q "$P"; mkdir -p "$P/sub"
create --repo "$P/sub"; assert_eq "from a folder inside the repo, the repo's config counts" refused "$R"
rm -rf "$P/.git"
echo "=== a slip in the setting does not switch it off ==="
for v in True yes '"true"' treu ''; do
    nobody; asks "$P" "require_encryption: $v"; create --repo "$P"
    assert_eq "require_encryption: $v" refused "$R"
done
nobody; asks "$P" 'require_encryption: true
ports: [unclosed'
create --repo "$P"; assert_eq "a file the parser cannot read" refused "$R"
nobody; asks "$P" '# require_encryption: true'; create --repo "$P"; assert_eq "a commented line asks nothing" made "$R"
export AIDC_NO_YQ=1
asks "$P" 'require_encryption: true # why'; create --repo "$P"; assert_eq "without yq: true" refused "$R"
asks "$P" 'require_encryption: false # why'; create --repo "$P"; assert_eq "...and false" made "$R"
unset AIDC_NO_YQ
echo "=== from the control plane's container ==="
asks "$P" 'require_encryption: true'; BARE=/nothing
export AIDC_HOST_HOME=/home/owner; create --repo "$P"; unset AIDC_HOST_HOME
assert_eq "refused, saying where to run it" yes "$(says 'run aidc create on the machine itself')"

echo
echo "require_encryption: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
