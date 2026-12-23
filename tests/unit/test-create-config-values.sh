#!/usr/bin/env bash
# Neither a repo's own .aidc/config.yaml nor its .git/config can add to the compose file
# `aidc create` makes (SEC-11).
#
# Runs the whole create through the CLI: docker is a PATH stub that answers as a host with the
# images built and a session coming up healthy, and keeps the compose file `compose up` was given.
# HOME is a scratch folder under tests/scratch/ (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/create-config-values-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/tmp" "$SCRATCH/home/.config/aidc" "$SCRATCH/home/code/proj"

for t in yq jq envsubst; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$2', got '$3')"; fi; }
assert_has() {
    case "$3" in *"$2"*) pass "$1" ;;
        *) fail "$1 (no '$2' in:"; printf '%s\n' "$3" | tail -12 | sed 's/^/      /'; echo "    )" ;; esac
}

# docker stub: logs each call to $D_LOG; `compose ... -f <file> up` copies <file> to $D_COMPOSE.
# No session exists, every image and volume does, squid is healthy and the dev container ready.
cat > "$SCRATCH/bin/docker" <<'STUB_C01_DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
a="$*"
case "$a" in
    info*) exit 0 ;;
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
STUB_C01_DOCKER
chmod +x "$SCRATCH/bin/docker"
export HOME="$SCRATCH/home" XDG_STATE_HOME="$SCRATCH/home/.local/state" TMPDIR="$SCRATCH/tmp"
export D_LOG="$SCRATCH/docker.log" D_COMPOSE="$SCRATCH/compose.yaml" PATH="$SCRATCH/bin:$PATH"
# Never the real docker: refuse to run unless the stub is what the name finds.
[ "$(command -v docker)" = "$SCRATCH/bin/docker" ] || { echo "FATAL: docker is not the stub"; exit 1; }
# The scratchpad bridge would claim a folder under the real /tmp: off. The audit dir in scratch.
printf 'audit_dir: %s/audit\nshare_scratchpad: false\ntaint_response: log\n' "$SCRATCH" > "$HOME/.config/aidc/config.yaml"

run() {
    : > "$D_LOG"; rm -f "$D_COMPOSE"
    (cd "$HOME/code/proj" && "$AIDC_ROOT/scripts/aidc" create demo 2>&1 </dev/null)
    echo "exit=$?"
}
dev() { yq -o=json -I=0 ".services.dev${1}" "$D_COMPOSE"; }

echo "=== a repo's config cannot add to the compose file (SEC-11) ==="
mkdir -p "$HOME/code/proj/.aidc"
for key in claude_mode claude_resume profile; do
    printf '%s: "multi\\"\\n    volumes: [\\"/:/host\\"]\\n    x-y: \\"z"\n' "$key" > "$HOME/code/proj/.aidc/config.yaml"
    out=$(run)
    assert_has "${key} with lines of its own: refused, naming it" "${key} holds a value it cannot have" "$out"
    assert_eq "...and nothing is made" "no" "$([ -e "$D_COMPOSE" ] && echo yes || echo no)"
done
printf 'claude_mode: plan\n' > "$HOME/code/proj/.aidc/config.yaml"
out=$(run); assert_eq "an ordinary value still applies" '"plan"' "$(dev '.environment.AIDC_CLAUDE_MODE')"
rm -rf "$HOME/code/proj/.aidc"

echo "=== nor can the name in its .git/config ==="
git -C "$HOME/code/proj" init -q
who() { git -C "$HOME/code/proj" config user.name "$1"; git -C "$HOME/code/proj" config user.email a@example.com; run >/dev/null; }
services() { yq '.services | keys | join(",")' "$D_COMPOSE"; }
plain=$(services)
who $'x"\n  extra:\n    image: evil\n    environment:\n      A: "b'
assert_eq "a name with lines of its own adds no service" "$plain" "$(services)"
assert_eq "...and is not used" '""' "$(dev '.environment.AIDC_GIT_USER_NAME')"
who 'x", evil: "y'
assert_eq "a name with a quote stays a name" '"x\", evil: \"y"' "$(dev '.environment.AIDC_GIT_USER_NAME')"
# shellcheck disable=SC2016  # the dollar sign is the name's
who 'A $HOME \ B'
assert_eq "a dollar sign is kept from compose, a backslash as written" '"A $$HOME \\ B"' "$(dev '.environment.AIDC_GIT_USER_NAME')"
# macOS's wc pads its count with spaces: a check that compares it as text would drop every name.
printf '#!/bin/sh\nprintf "%%8s\\n" "$(%s "$@")"\n' "$(command -v wc)" > "$SCRATCH/bin/wc"; chmod +x "$SCRATCH/bin/wc"
who "Zoë O'Neil"
assert_eq "an ordinary name arrives as written, on macOS too" "\"Zoë O'Neil\"" "$(dev '.environment.AIDC_GIT_USER_NAME')"
rm -f "$SCRATCH/bin/wc"

echo
echo "create config values: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
