#!/usr/bin/env bash
# Unit tests for the dispatcher's refusal while the encrypted folder is locked (scripts/aidc,
# storage_gate; CLI-30). Every command there is goes through it, so a new one that writes is
# refused until it is named as one that does not.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored), HOME included; docker
# and kubectl are stubs first on PATH, and only commands expected to be refused are run whole.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"; AIDC_SCRIPTS="$AIDC_ROOT/scripts"; export AIDC_ROOT AIDC_SCRIPTS
SCRATCH="$AIDC_ROOT/tests/scratch/storage-gate-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
export HOME="$SCRATCH/home" D_LOG="$SCRATCH/docker.log"; mkdir -p "$SCRATCH/bin" "$HOME/.config/aidc"; : > "$D_LOG"
assert_eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}
# shellcheck disable=SC2016  # the stub's own variables
printf '#!/bin/sh\necho "$*" >> "$D_LOG"\nexit 1\n' > "$SCRATCH/bin/docker"; chmod +x "$SCRATCH/bin/docker"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
unset AIDC_HOST_HOME AIDC_STORAGE_VOLUMES AIDC_BACKEND_FLAG KUBECONFIG
CFG="$HOME/.config/aidc/config.yaml"
printf 'storage:\n  encrypted_dir: ~/crypt/aidc\n' > "$CFG"   # never made: what a locked one looks like
# shellcheck source=../../scripts/lib/git-common.sh
. "$AIDC_SCRIPTS/lib/git-common.sh"
eval "$(sed -n '/^storage_gate() {/,/^}/p' "$AIDC_SCRIPTS/aidc")"
gate() { if storage_gate "$@" >/dev/null 2>&1; then echo runs; else echo refused; fi; }

echo "=== every command there is ==="
free=""
for f in "$AIDC_SCRIPTS"/cmd-*.sh; do
    c=$(basename "$f" .sh); c=${c#cmd-}
    [ "$(gate docker "$c" x)" = refused ] || free="${free:+$free }$c"
done
assert_eq "only these run while it is locked, whatever they are asked" \
    "attach claude-token config connection help images k8s list login logs messages rebuild status storage sync update user" "$free"
for c in "git start" "git login" "repo add /x" "repo remove x" "claude broker start" "claude account add x" "claude account use x" "egress add s h:1" \
         "audit trim" "mcp start" "messages join s" "create r" "kill s" "restart s" "upgrade s" "refresh s"; do
    # shellcheck disable=SC2086  # words
    assert_eq "aidc ${c}: refused" refused "$(gate docker $c)"
done
for c in "git status" "git stop" "git requests" "repo list" "claude account list" "claude broker stop" "egress ls s" "audit list" "mcp stop" "mcp status" "kill --help" "nosuch"; do
    # shellcheck disable=SC2086  # words
    assert_eq "aidc ${c}: runs" runs "$(gate docker $c)"
done
assert_eq "on the cluster nothing is written here" "runs runs" "$(gate kubernetes git start) $(gate kubernetes kill s)"

echo "=== the command line itself ==="
for c in "git start" "repo add ." "claude broker start" "kill s" "upgrade git" "upgrade --all" "audit trim"; do
    : > "$D_LOG"
    # shellcheck disable=SC2086  # words
    out=$(bash "$AIDC_SCRIPTS/aidc" $c --on local 2>&1 </dev/null); rc=$?
    assert_eq "aidc ${c}: refused, saying why" "1 yes" "$rc $(case "$out" in *"your encrypted folder is not there"*) echo yes ;; *) echo "$out" ;; esac)"
    assert_eq "...having asked nothing of Docker that changes anything" "" "$(grep -vE '^(info|ps|version|inspect|container inspect|image inspect|volume (ls|inspect)|network (ls|inspect)|context)' "$D_LOG")"
done
echo 'profile: multi' > "$CFG"
assert_eq "without the setting nothing is refused" "runs runs" "$(gate docker create r) $(gate docker git start)"

echo
echo "storage gate: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
