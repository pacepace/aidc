#!/usr/bin/env bash
# Unit test: the aidc-mcp image carries every command the CLI requires, and every file it reads.
#
# session_create runs the aidc CLI inside the aidc-mcp container. Anything the CLI
# calls require_cmd on must be installed there, or the tool fails at the door — which
# is what happened with envsubst: `aidc create` through the MCP died with "required
# commands missing: envsubst" in every released image. In the cluster the CLI is the copy in
# the image, so a file it reads from the rest of the tree must be there too: `aidc create`
# sourced a .devcontainer/ file the image did not have, and died there (issue 136).
#
# Static: reads the require_cmd lines and the paths out of scripts/, the apk list out of
# mcp/Dockerfile, and the staged build context. No Docker, so CI's no-daemon job runs it.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PASS=0
FAIL=0

# Commands whose alpine package is not named after them.
package_for() {
    case "$1" in
        envsubst) printf 'gettext' ;;
        docker)   printf 'docker-cli' ;;
        *)        printf '%s' "$1" ;;
    esac
}

# Only the subcommands the MCP itself runs (aidc create / list / kill / status / exec);
# `aidc update` requires brew and git, and nothing in the container runs it.
apk_list=$(awk '/^RUN apk add/{f=1} f{print} f && !/\\$/{exit}' "$AIDC_ROOT/mcp/Dockerfile")
mcp_scripts=""
for c in create list kill status exec; do
    [ -f "$AIDC_ROOT/scripts/cmd-${c}.sh" ] && mcp_scripts="${mcp_scripts} $AIDC_ROOT/scripts/cmd-${c}.sh"
done
# shellcheck disable=SC2086  # deliberate word splitting of the file list
required=$(grep -ho 'require_cmd [a-z0-9 _-]*' $mcp_scripts | sed 's/require_cmd //' | tr ' ' '\n' | sort -u)

echo "=== aidc-mcp image deps ==="

# `aidc create` and `aidc kill` drive the stack with `docker compose`, which is a
# separate alpine package from the docker CLI. Without it create dies at
# "unknown shorthand flag: 'p' in -p" after making the session's dirs.
case "$apk_list" in
    *docker-cli-compose*) echo "  PASS: docker compose is installed"; PASS=$((PASS + 1)) ;;
    *) echo "  FAIL: docker compose (apk docker-cli-compose) is NOT installed"; FAIL=$((FAIL + 1)) ;;
esac
for cmd in $required; do
    [ -n "$cmd" ] || continue
    pkg=$(package_for "$cmd")
    case "$apk_list" in
        *"$pkg"*) echo "  PASS: ${cmd} (apk ${pkg}) is installed"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: ${cmd} (apk ${pkg}) is NOT installed in mcp/Dockerfile"; FAIL=$((FAIL + 1)) ;;
    esac
done
# The per-user server in the cluster runs the Kubernetes backend's CLI (MCP-13 as amended):
# kubectl, and yq, which k8s_require insists on.
for pkg in kubectl yq-go; do
    case "$apk_list" in
        *"$pkg"*) echo "  PASS: ${pkg} is installed (the cluster server's CLI)"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: ${pkg} is NOT installed in mcp/Dockerfile"; FAIL=$((FAIL + 1)) ;;
    esac
done
# The server reaches the user's other machines over ssh, with a key it makes (aidc_mcp.places).
for pkg in openssh-client-default openssh-keygen; do
    case "$apk_list" in
        *"$pkg"*) echo "  PASS: ${pkg} is installed (aidc mcp connect)"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: ${pkg} is NOT installed in mcp/Dockerfile"; FAIL=$((FAIL + 1)) ;;
    esac
done
# A setting that is offered has what it needs in the image: mcp.otel_endpoint and mcp.metrics, and the mesh.
for extra in mesh otel prometheus; do
    if grep "uv sync .*--extra ${extra} " "$AIDC_ROOT/mcp/Dockerfile" >/dev/null && grep "^${extra} = \[" "$AIDC_ROOT/mcp/pyproject.toml" >/dev/null; then
        echo "  PASS: the extra ${extra} is installed"; PASS=$((PASS + 1))
    else
        echo "  FAIL: mcp/Dockerfile does not install the extra ${extra}"; FAIL=$((FAIL + 1))
    fi
done
# The CLI is baked in (nothing mounts it in the cluster), from a context staged with it.
if grep -qx 'COPY aidc/ /aidc/' "$AIDC_ROOT/mcp/Dockerfile"; then
    echo "  PASS: the image bakes the CLI in at /aidc"; PASS=$((PASS + 1))
else
    echo "  FAIL: mcp/Dockerfile does not COPY aidc/ /aidc/"; FAIL=$((FAIL + 1))
fi
# docker and kubectl first on PATH are stubs, or the test refuses to run (tests/unit/lib/stub-tools.sh).
SCRATCH="$AIDC_ROOT/tests/scratch/mcp-image-deps-$$"
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
staged=$(AIDC_ROOT="$AIDC_ROOT" bash -c '. "$1/scripts/lib/common.sh" && aidc_build_context aidc/mcp:t "$1/mcp" && printf "%s|%s" "$AIDC_BUILD_CONTEXT" "$AIDC_BUILD_STAGE"' _ "$AIDC_ROOT")
ctx=${staged%|*}; stage=${staged#*|}
check_staged() {
    if [ -n "$stage" ] && eval "$2"; then
        echo "  PASS: $1"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $1"; FAIL=$((FAIL + 1))
    fi
}
check_staged "the staged context holds the dispatcher and the k8s scripts, byte for byte" \
    'cmp -s "$ctx/aidc/scripts/aidc" "$AIDC_ROOT/scripts/aidc" && diff -rq "$ctx/aidc/scripts/k8s" "$AIDC_ROOT/scripts/k8s" >/dev/null'
check_staged "...the VERSION the dispatcher reads" 'cmp -s "$ctx/aidc/VERSION" "$AIDC_ROOT/VERSION"'
check_staged "...and every file mcp/Dockerfile copies, but no local virtualenv" \
    '[ -z "$(sed -n "s/^COPY \([^-][^ ]*\) .*/\1/p" "$AIDC_ROOT/mcp/Dockerfile" | while read -r f; do [ -e "$ctx/$f" ] || printf "%s " "$f"; done)" ] && [ ! -e "$ctx/.venv" ]'
# Every file the CLI names under its root ($AIDC_ROOT/x, $AIDC_SCRIPTS/../x), wherever it is in the
# tree. Left out: cmd-*.sh and docker/, which the server in the cluster does not run (its commands
# go to k8s/session-*.sh; the Docker server has the host's whole tree mounted over /aidc), and the
# images' build contexts (<tag>|${AIDC_ROOT}/x), which only a machine that builds them needs. A
# file missing here goes in AIDC_MCP_SHARED (common.sh).
# shellcheck disable=SC2016  # the scripts' own $AIDC_ROOT and $AIDC_SCRIPTS, as written there
named=$(find "$AIDC_ROOT/scripts" -type f ! -name 'cmd-*.sh' ! -path '*/docker/*' ! -path '*/hooks/*' ! -path '*/__pycache__/*' -exec cat {} + \
    | grep -vE '^[[:space:]]*#' | sed -E 's/\|\$\{AIDC_ROOT\}[^|"]*//g' \
    | grep -oE '(\$\{?AIDC_ROOT(:\?[^}]*)?\}?|\$\{?AIDC_SCRIPTS(:\?[^}]*)?\}?/\.\.)/[A-Za-z0-9_./-]+' \
    | sed -E 's/^\$\{?AIDC_(ROOT|SCRIPTS)(:\?[^}]*)?\}?\/(\.\.\/)?//' | sort -u)
# The dispatcher always reads VERSION: a search that misses it finds nothing else either.
case "$named" in
    *VERSION*) ;;
    *) echo "  FAIL: the search for the files the CLI names finds none (has it changed shape?)"; FAIL=$((FAIL + 1)) ;;
esac
for f in $named; do
    check_staged "the image has ${f}, which the CLI reads" "[ -e '${ctx}/aidc/${f}' ]"
done
[ -z "$stage" ] || rm -rf "$stage"
if [ "$PASS" -eq 0 ]; then
    echo "  FAIL: found no require_cmd lines to check — has the CLI changed shape?"
    FAIL=$((FAIL + 1))
fi

echo
echo "aidc-mcp image deps: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
