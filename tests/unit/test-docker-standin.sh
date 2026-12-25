#!/usr/bin/env bash
# docker in a session (.devcontainer/docker-standin.sh): image builds get the session's proxy
# settings, since a build step inherits none and nothing else gets it out; every other command
# reaches Docker's CLI as it was written. No Docker: the CLI is a stub that prints its arguments.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/docker-standin-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
eq() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi
}
# shellcheck disable=SC2016  # the stubs' own $ signs
{
    printf '#!/usr/bin/env bash\nfor a in "$@"; do printf "[%%s]" "$a"; done\nexit "${STUB_RC:-0}"\n' > "$SCRATCH/bin/real-docker"
    printf '#!/usr/bin/env bash\n[ "$2" = aidc-proxy ] && echo "172.30.0.2 STREAM aidc-proxy"\n' > "$SCRATCH/bin/getent"
}
chmod +x "$SCRATCH/bin/real-docker" "$SCRATCH/bin/getent"
P=http://10.1.2.3:3128
run() {
    env -u HTTP_PROXY -u HTTPS_PROXY -u NO_PROXY -u http_proxy -u https_proxy -u no_proxy \
        PATH="$SCRATCH/bin:$PATH" AIDC_DOCKER_CLI="$SCRATCH/bin/real-docker" \
        ${PROXY:+HTTPS_PROXY="$PROXY" http_proxy="$PROXY" NO_PROXY=localhost} \
        bash "$AIDC_ROOT/.devcontainer/docker-standin.sh" "$@"
}
PROXY=$P
B="[--build-arg][HTTPS_PROXY=$P][--build-arg][NO_PROXY=localhost][--build-arg][http_proxy=$P]"

echo "=== builds get the proxy settings that are set ==="
eq "docker build" "[build]${B}[-t][x y][.]" "$(run build -t "x y" .)"
eq "...after Docker's own options, one that takes a value included" "[-H][unix:///s][-D][build]${B}[.]" "$(run -H unix:///s -D build .)"
eq "...an option's value that is the word build is not the subcommand" "[--context][build][ps]" "$(run --context build ps)"
eq "docker image build" "[image][build]${B}[.]" "$(run image build .)"
eq "docker builder build" "[builder][build]${B}[.]" "$(run builder build .)"
eq "docker buildx build" "[buildx][--builder][b1][build]${B}[.]" "$(run buildx --builder b1 build .)"
eq "docker buildx b" "[buildx][b]${B}[.]" "$(run buildx b .)"
eq "docker compose build, after compose's options" "[compose][-f][a.yml][--profile][build][build]${B}[api]" "$(run compose -f a.yml --profile build build api)"
eq "...with nothing after it" "[build]${B}" "$(run build)"

echo "=== one the caller gives is left as given ==="
eq "as two words" "[build][--build-arg][NO_PROXY=localhost][--build-arg][http_proxy=$P][--build-arg][HTTPS_PROXY=http://mine][.]" "$(run build --build-arg HTTPS_PROXY=http://mine .)"
eq "as one word, or empty" "[build][--build-arg][NO_PROXY=localhost][--build-arg=HTTPS_PROXY=][--build-arg=http_proxy][.]" "$(run build --build-arg=HTTPS_PROXY= --build-arg=http_proxy .)"
eq "a longer name is another argument" "[build]${B}[--build-arg][HTTPS_PROXY_X=1][.]" "$(run build --build-arg HTTPS_PROXY_X=1 .)"

echo "=== everything else is Docker's own ==="
for c in "run --rm alpine build" "compose up --build" "compose run api build" "buildx bake" "buildx ls" "image ls" "ps" "--version"; do
    # shellcheck disable=SC2086  # the words of a command
    eq "docker $c" "$(printf '[%s]' $c)" "$(run $c)"
done
eq "docker alone" "" "$(run)"
eq "an empty argument stays one" "[run][][x]" "$(run run "" x)"
STUB_RC=17 run build . >/dev/null; eq "Docker's exit code comes back" 17 "$?"
PROXY=""; eq "no proxy set: a build as it was written" "[build][.]" "$(run build .)"

echo "=== a proxy known by name goes in by address (a build step has no DNS for it) ==="
PROXY=http://aidc-proxy:3128
eq "the Docker backend's aidc-proxy" "[build][--build-arg][HTTPS_PROXY=http://172.30.0.2:3128][--build-arg][NO_PROXY=localhost][--build-arg][http_proxy=http://172.30.0.2:3128][.]" "$(run build .)"
PROXY=http://unknown:3128
eq "a name nothing answers stays as it is" "[build][--build-arg][HTTPS_PROXY=http://unknown:3128][--build-arg][NO_PROXY=localhost][--build-arg][http_proxy=http://unknown:3128][.]" "$(run build . 2>/dev/null)"
err=$(run build . 2>&1 >/dev/null)
case "$err" in *"proxy (unknown) is not known"*) got=yes ;; *) got="$err" ;; esac
eq "...and says so" yes "$got"

echo "=== it is what a session runs ==="
df=$(cat "$AIDC_ROOT/.devcontainer/Dockerfile")
case "$df" in *"COPY docker-standin.sh     /usr/local/bin/docker"*) got=yes ;; *) got=no ;; esac
eq "installed as docker, before /usr/bin on the PATH" yes "$got"
eq "...and executable" 1 "$(grep -c '^RUN chmod 0755 .*/usr/local/bin/docker ' "$AIDC_ROOT/.devcontainer/Dockerfile")"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
