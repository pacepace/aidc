#!/usr/bin/env bash
# Unit tests for install.sh's two lookups: the latest release's tag (latest_tag) and the sha256
# the tap publishes for a tag (published_sha256). Both read a download through filters, under
# `set -euo pipefail` as the installer runs: a filter that stops at its first match closes the
# pipe while curl is still writing, and the install fails though the answer was read; a filter
# that fails on no match stops the installer at a formula it should pass over.
#
# curl is a PATH stub (no network). The functions are taken from install.sh itself.
#
# Hygiene: scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/install-lookups-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin"

assert_eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc (want '$want', got '$got')"; FAIL=$((FAIL + 1))
    fi
}

# The curl stub. The latest release: the tag first, then, after a pause, a long body, as GitHub
# sends a release with its notes (a writer still writing when the tag has been read; it dies of
# SIGPIPE, as curl fails, when its reader has gone). A formula: the file $CURL_MAIN or $CURL_VER
# names, or a failure when it names none.
cat > "$SCRATCH/bin/curl" <<'STUB_CURL_q4'
#!/bin/sh
case "$*" in
    *releases/latest*)
        printf '{\n  "tag_name": "v9.9.9",\n'
        sleep 0.3
        i=0
        while [ "$i" -lt 2000 ]; do
            printf '  "line_%s": "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",\n' "$i" || exit 23
            i=$((i + 1))
        done
        printf '  "tag_name": "v0.0.1"\n}\n' ;;
    */Formula/aidc.rb) [ -n "${CURL_MAIN:-}" ] && cat "$CURL_MAIN" ;;
    */Formula/aidc@*.rb) [ -n "${CURL_VER:-}" ] && cat "$CURL_VER" ;;
    *) exit 22 ;;
esac
STUB_CURL_q4
chmod +x "$SCRATCH/bin/curl"
[ "$(PATH="$SCRATCH/bin:$PATH" command -v curl)" = "$SCRATCH/bin/curl" ] || { echo "FAIL: curl is not the test's stub; refusing to run"; exit 1; }

FNS=$(awk '/^(latest_tag|published_sha256)\(\) \{/ { on = 1 } on { print } on && /^}/ { on = 0 }' "$AIDC_ROOT/install.sh")
case "$FNS" in *"latest_tag()"*"published_sha256()"*) ;; *) echo "FAIL: install.sh's lookups not found"; exit 1 ;; esac

# lookup <function> [args]: runs it as the installer does; prints "<rc>|<output>".
lookup() {
    local out rc=0
    out=$(PATH="$SCRATCH/bin:$PATH" FNS="$FNS" bash -c '
        set -euo pipefail
        REPO=o/r TAP_RAW=https://tap.example/Formula
        eval "$FNS"
        "$@"' _ "$@" 2>&1) || rc=$?
    printf '%s|%s' "$rc" "$out"
}

sha_a=$(printf 'a%.0s' $(seq 64)) sha_b=$(printf 'b%.0s' $(seq 64))
formula() { # tag sha
    printf 'class Aidc < Formula\n  url "https://github.com/o/r/archive/refs/tags/%s.tar.gz"\n  sha256 "%s"\n  resource "x" do\n    sha256 "%s"\n  end\nend\n' "$1" "$2" "$sha_b"
}

echo "== the latest release's tag"
assert_eq "the first tag of a long answer still being written is read, and the lookup succeeds" "0|v9.9.9" "$(lookup latest_tag)"

echo "== the sha256 the tap publishes for a tag"
formula v9.9.9 "$sha_a" > "$SCRATCH/main.rb"
assert_eq "the formula pinning the tag: its own sha256, the first one" "0|$sha_a" "$(CURL_MAIN="$SCRATCH/main.rb" lookup published_sha256 v9.9.9)"
formula v9.9.8 "$sha_b" > "$SCRATCH/other.rb"
formula v9.9.9 "$sha_a" > "$SCRATCH/ver.rb"
assert_eq "a formula pinning another tag is passed over for the versioned one" "0|$sha_a" \
    "$(CURL_MAIN="$SCRATCH/other.rb" CURL_VER="$SCRATCH/ver.rb" lookup published_sha256 v9.9.9)"
printf 'class Aidc < Formula\n  desc "no download here"\nend\n' > "$SCRATCH/bare.rb"
assert_eq "a formula with no download line is passed over too, not the end of the install" "0|$sha_a" \
    "$(CURL_MAIN="$SCRATCH/bare.rb" CURL_VER="$SCRATCH/ver.rb" lookup published_sha256 v9.9.9)"
assert_eq "no formula pins the tag: nothing, and the caller decides" "" \
    "$(r=$(CURL_MAIN="$SCRATCH/other.rb" lookup published_sha256 v9.9.9); printf '%s' "${r#*|}")"

echo
echo "install-lookups: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
