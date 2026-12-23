#!/usr/bin/env bash
# A repo's own .aidc/config.yaml cannot add to the compose file `aidc create` makes (SEC-11).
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
# `info --format {{.NCPU}}` answers $D_NCPU (32 unless a test says). No session exists, every image and volume does, squid is healthy and the dev container ready.
cat > "$SCRATCH/bin/docker" <<'STUB_C01_DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$D_LOG"
a="$*"
case "$a" in
    "info --format {{.NCPU}}") echo "${D_NCPU:-32}"; exit 0 ;;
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
    (cd "$HOME/code/proj" && "$AIDC_ROOT/scripts/aidc" create demo "$@" 2>&1 </dev/null)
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

echo
echo "create config values: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
