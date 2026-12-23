#!/usr/bin/env bash
# Unit tests for the machine's encrypted folder on Docker (scripts/docker/storage.sh): sessions'
# volumes in it, and mounts that fail while it is locked where the short form would have Docker
# make the folder in the clear.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored); docker is a stub first
# on PATH, and the tests refuse to run without it.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"; AIDC_SCRIPTS="$AIDC_ROOT/scripts"; export AIDC_ROOT AIDC_SCRIPTS
SCRATCH="$AIDC_ROOT/tests/scratch/storage-docker-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
BIN="$SCRATCH/bin"; export HOME="$SCRATCH/home" D_LOG="$SCRATCH/docker.log"
E="$HOME/crypt/aidc"
mkdir -p "$BIN" "$HOME/.config/aidc" "$HOME/crypt"
assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}
cat > "$BIN/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
case "$1" in info) echo "${D_OS:-Ubuntu}" ;; esac
STUB
printf '#!/bin/sh\necho "${UNAME_S:-Linux}"\n' > "$BIN/uname"
chmod +x "$BIN/docker" "$BIN/uname"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$BIN"
[ "$(command -v docker)" = "$BIN/docker" ] || { echo "refusing to run: docker is not the stub"; exit 1; }
unset AIDC_HOST_HOME AIDC_MCP_MOUNTS AIDC_MCP_STATE_HOST AIDC_STORAGE_VOLUMES DOCKER_HOST
# shellcheck source=../../scripts/docker/storage.sh
. "$AIDC_SCRIPTS/docker/storage.sh"
# shellcheck source=../../scripts/lib/claude-state.sh
. "$AIDC_SCRIPTS/lib/claude-state.sh"
# What the disks are is test-storage-check.sh's to prove; here it is given.
aidc_enc_path() { echo "yes a test disk"; }
aidc_enc_docker() { echo "${D_ENC:-no a plain disk}"; }
on() { printf 'storage:\n  encrypted_dir: %s\n' "${1:-~/crypt/aidc}" > "$HOME/.config/aidc/config.yaml"; }
off() { echo 'profile: multi' > "$HOME/.config/aidc/config.yaml"; }
yes_no() { if "$@"; then echo yes; else echo no; fi; }
F="$SCRATCH/c.yaml"
compose() { cat > "$F" <<'YAML'
volumes:
  dev-home:
    name: aidc-s1-dev-home
  # shared
  pyenv-versions:
    name: aidc-pyenv-versions
    external: true
services:
  dev:
    image: x
    volumes:
      - /home/u/repo:/home/u/repo:rw
      - dev-home:/home/vscode:rw   # a comment
      - /home/u/audit:/var/aidc/audit:ro     # one that yq would move into the next entry
      - {type: volume, source: pyenv-versions, target: /z}
      - /tmp/claude-1000/r:/tmp/claude-1000/r:rw
      - /var/run/docker.sock:/var/run/docker.sock
  squid:
    image: y
YAML
}
get() { aidc_yq "$1" "$F"; }

echo "=== without the setting nothing changes ==="
off; compose; cp "$F" "$F.was"
aidc_storage_strict_binds "$F" && aidc_storage_session_volumes "$F" s1
assert_eq "the compose file is untouched" "" "$(diff "$F.was" "$F")"
aidc_volume_create aidc.git=volume aidc-git-home
assert_eq "a shared volume is made as before" "volume create --label aidc.git=volume aidc-git-home" "$(tail -n1 "$D_LOG")"
aidc_bind /a /b ro; assert_eq "a mount is the short form" "-v /a:/b:ro" "${AIDC_BIND[*]}"

echo "=== mounts, with it ==="
on; mkdir -p "$E"; : > "$E/.aidc-storage"; compose
aidc_storage_strict_binds "$F"; assert_eq "the file is rewritten" 0 $?
assert_eq "a folder of the machine is never made" "bind /home/u/repo /home/u/repo false false" \
    "$(get '.services.dev.volumes[0] | .type + " " + .source + " " + .target + " " + (.read_only|tostring) + " " + (.bind.create_host_path|tostring)')"
assert_eq "read-only stays read-only" "/home/u/audit true false" "$(get '.services.dev.volumes[2] | .source + " " + (.read_only|tostring) + " " + (.bind.create_host_path|tostring)')"
assert_eq "a volume is left" "dev-home:/home/vscode:rw" "$(get '.services.dev.volumes[1]')"
assert_eq "...in either form, after a comment too" pyenv-versions "$(get '.services.dev.volumes[3].source')"
assert_eq "/tmp and the socket are left: a restart empties them" "/tmp/claude-1000/r:/tmp/claude-1000/r:rw /var/run/docker.sock:/var/run/docker.sock" \
    "$(get '.services.dev.volumes[4], .services.dev.volumes[5]' | paste -sd' ' -)"
cp "$F" "$F.was"; aidc_storage_strict_binds "$F"
assert_eq "again changes nothing (each upgrade runs it)" "" "$(diff "$F.was" "$F")"
aidc_bind /a /b ro; assert_eq "docker run's form, read-only" "--mount type=bind,src=/a,dst=/b,readonly" "${AIDC_BIND[*]}"
aidc_bind /a /b rw; assert_eq "...and not" "--mount type=bind,src=/a,dst=/b" "${AIDC_BIND[*]}"
assert_eq "none of the MCP server's mounts is the short form" 0 "$(AIDC_MCP_SESSION_CREATE=true mcp_mount_args | grep -c '^-v$')"
assert_eq "a folder inside the home comes with it" 0 "$(AIDC_MCP_SESSION_CREATE=true aidc_mcp_mount_pairs | grep -cF "$E|")"
on /mnt/enc/aidc
assert_eq "one outside it is mounted for session_create" 1 "$(AIDC_MCP_SESSION_CREATE=true aidc_mcp_mount_pairs | grep -c '^/mnt/enc/aidc|/mnt/enc/aidc$')"
assert_eq "...and not without" 0 "$(AIDC_MCP_SESSION_CREATE=false aidc_mcp_mount_pairs | grep -c /mnt/enc)"

echo "=== volumes ==="
on; compose; aidc_storage_session_volumes "$F" s1
assert_eq "a session's volume is a folder in it" "local none bind $E/docker/s1/dev-home" \
    "$(get '.volumes.dev-home | .driver + " " + .driver_opts.type + " " + .driver_opts.o + " " + .driver_opts.device')"
assert_eq "...which is there" yes "$(yes_no test -d "$E/docker/s1/dev-home")"
assert_eq "one shared by sessions is not the session's to place" null "$(get '.volumes.pyenv-versions.driver_opts')"
assert_eq "what went to the container's own layer has volumes too" "inner-docker:/var/lib/docker:rw tmp:/tmp:rw var-tmp:/var/tmp:rw" \
    "$(get '.services.dev.volumes[-3:] | .[]' | paste -sd' ' -)"
assert_eq "...in the folder, named for the session" "aidc-s1-tmp $E/docker/s1/tmp" "$(get '.volumes.tmp | .name + " " + .driver_opts.device')"
aidc_volume_create aidc.git=volume aidc-git-home
assert_eq "a shared volume is a folder in it" "volume create --label aidc.git=volume --driver local -o type=none -o o=bind -o device=$E/docker/_shared/aidc-git-home aidc-git-home" "$(tail -n1 "$D_LOG")"
for c in "D_ENC=yes_LUKS" "D_OS=Docker_Desktop" "D_OS=OrbStack" "UNAME_S=Darwin" "AIDC_STORAGE_VOLUMES=no"; do
    v="${c#*=}"
    assert_eq "volumes stay Docker's with ${c}" no "$(export "${c%%=*}=${v//_/ }"; yes_no _aidc_storage_takes_volumes)"
done
assert_eq "in the aidc-mcp container, what the start found" yes "$(AIDC_STORAGE_VOLUMES=yes D_ENC='yes x' yes_no _aidc_storage_takes_volumes)"
: > "$D_LOG"; aidc_storage_session_forget s1 2>/dev/null
assert_eq "a killed session's files are removed, and only its own" 1 "$(grep -c -- "--mount type=bind,src=$E/docker/s1,dst=/to " "$D_LOG")"
assert_eq "...none of them left behind unsaid (the stub removes nothing)" yes "$(case "$(aidc_storage_session_forget s1 2>&1)" in *"could not remove"*) echo yes ;; esac)"
compose; assert_eq "a new session never inherits what could not be removed" 1 "$(aidc_storage_session_volumes "$F" s1 >/dev/null 2>&1; echo $?)"
rm -rf "$E/docker/s1"; mkdir -p "$E/docker/s1"; aidc_storage_session_forget s1; assert_eq "an emptied one goes" no "$(yes_no test -d "$E/docker/s1")"
: > "$D_LOG"; aidc_storage_session_forget ""; aidc_storage_session_forget never
assert_eq "no name, or none there: nothing is run" "" "$(cat "$D_LOG")"
rm "$E/.aidc-storage"; : > "$D_LOG"
aidc_volume_create aidc.git=volume v2 2>/dev/null
assert_eq "locked: no shared volume is made" "1 0" "$? $(grep -c 'volume create' "$D_LOG")"
: > "$E/.aidc-storage"

echo "=== the status line of a linked ~/.claude ==="
mkdir -p "$E/claude"; echo x > "$E/claude/statusline-command.sh"
plan() { aidc_statusline_scripts "$SCRATCH/settings.json" "$HOME"; }
# shellcheck disable=SC2016  # literal, as settings.json has it
echo '{"statusLine":{"type":"command","command":"bash $HOME/.claude/statusline-command.sh"}}' > "$SCRATCH/settings.json"
ln -s "$E/claude" "$HOME/.claude"
assert_eq "linked into the folder: bridged" "bridge statusline-command.sh" "$(plan)"
mkdir -p "$SCRATCH/other"; echo x > "$SCRATCH/other/statusline-command.sh"; rm "$HOME/.claude"; ln -s "$SCRATCH/other" "$HOME/.claude"
assert_eq "linked anywhere else: not" "skip statusline-command.sh" "$(plan)"
rm "$HOME/.claude"; ln -s "$E/claude" "$HOME/.claude"; off
assert_eq "without the setting no link is" "skip statusline-command.sh" "$(plan)"

echo
echo "storage docker: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
