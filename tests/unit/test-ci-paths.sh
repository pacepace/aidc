#!/usr/bin/env bash
# Unit test: CI's path filter (.github/workflows/ci.yml, `paths:` under push and pull_request)
# skips only files nothing CI runs reads. A change to skipped files alone runs no CI, so a file a
# test reads must not be skipped: one that is lets a PR changing only it merge green with that
# test broken. Each skipped file's name is looked for in everything CI runs or builds from (the
# tests, lint, release scripts, the CLI, image builds, the workflows): by name, not path, because
# a test can build the path in pieces (mcp/tests/test_tools.py: parents[2] / "docs" / ...).
# Also holds the two triggers' lists equal, and the filter to what it is meant to do.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

cd "$AIDC_ROOT" || exit 1
command -v python3 >/dev/null || { echo "FAIL: python3 is needed to read the filter"; exit 1; }

# filter.py: the two triggers' `paths:` lists, and GitHub's reading of them: every pattern in
# order, the last one matching a file decides (a plain one takes it, a '!' one drops it).
FILTER="$(mktemp)"
trap 'rm -f "$FILTER"' EXIT
cat > "$FILTER" <<'FILTER_PY_CIPATHS_r2'
import re, subprocess, sys

def lists(path):
    out, trig, cur = {}, None, None
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^  (push|pull_request):\s*$", line)
        if m:
            trig, cur = m.group(1), None
            continue
        if re.match(r"^\S", line):
            trig = cur = None
            continue
        if trig and re.match(r"^    paths:\s*$", line):
            cur = out.setdefault(trig, [])
            continue
        if cur is not None:
            m = re.match(r"^      - '([^']*)'\s*$", line)
            if m:
                cur.append(m.group(1))
            elif not re.match(r"^\s*(#.*)?$", line):
                cur = None
    return out

def regex(pat):
    i, r = 0, ""
    while i < len(pat):
        if pat.startswith("**/", i):
            r += "(?:.*/)?"; i += 3
        elif pat.startswith("**", i):
            r += ".*"; i += 2
        elif pat[i] == "*":
            r += "[^/]*"; i += 1
        elif pat[i] == "?":
            r += "[^/]"; i += 1
        else:
            r += re.escape(pat[i]); i += 1
    return re.compile(r + r"\Z")

def runs(pats, f):
    keep = False
    for p in pats:
        neg = p.startswith("!")
        if regex(p[1:] if neg else p).match(f):
            keep = not neg
    return keep

ls = lists(sys.argv[2])
if sys.argv[1] == "lists":
    for t in ("push", "pull_request"):
        print(t, "\x1f".join(ls.get(t, [])))
elif sys.argv[1] == "skipped":
    files = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split()
    for f in files:
        if not runs(ls.get("pull_request", []), f):
            print(f)
elif sys.argv[1] == "named":
    # named <ci.yml> <reader>...: each skipped file that a reader names in its code, as
    # "<file>\t<reader>". Comments do not count, nor Python docstrings: a design doc cited there is
    # read by nobody. By name, not path (a test can build the path in pieces); a generic name
    # (README.md, .gitkeep) only by its path.
    import ast
    files = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split()
    skipped = [f for f in files if not runs(ls.get("pull_request", []), f)]
    def needle(f):
        # a generic name (README.md, .gitkeep) only by its path, after a '/' at the top level
        # (a test that makes a README.md of its own names some other one)
        n = f.rsplit("/", 1)[-1]
        if n not in ("README.md", ".gitkeep"):
            return n
        return f if "/" in f else "/" + f
    def code_text(reader):
        try:
            src = open(reader, encoding="utf-8").read()
        except (OSError, UnicodeDecodeError):
            return ""
        if reader.endswith(".py"):
            try:
                tree = ast.parse(src)
            except SyntaxError:
                return src
            docs = set()
            for node in ast.walk(tree):
                body = getattr(node, "body", None)
                if isinstance(body, list) and body and isinstance(body[0], ast.Expr) \
                        and isinstance(getattr(body[0], "value", None), ast.Constant) \
                        and isinstance(body[0].value.value, str):
                    docs.add(id(body[0].value))
            return "\n".join(n.value for n in ast.walk(tree)
                             if isinstance(n, ast.Constant) and isinstance(n.value, str)
                             and id(n) not in docs)
        # shell, Makefile: what is before a '#' that starts a comment, on lines that do not
        # print text (echo, printf: a name in a message is read by nobody)
        out = []
        for line in src.splitlines():
            code = re.sub(r"(^|\s)#.*$", "", line)
            if re.match(r"^\s*(echo|printf|info|warn|err|die)\b", code):
                continue
            out.append(code)
        return "\n".join(out)
    texts = {r: code_text(r) for r in sys.argv[3:]}
    for f in skipped:
        for r, t in texts.items():
            if needle(f) in t:
                print(f + "\t" + r)
elif sys.argv[1] == "runs":
    for f in sys.argv[3:]:
        print(f, "runs" if runs(ls.get("pull_request", []), f) else "skipped")
FILTER_PY_CIPATHS_r2

echo "=== the filter ==="
push=$(python3 "$FILTER" lists .github/workflows/ci.yml | sed -n 's/^push //p')
pr=$(python3 "$FILTER" lists .github/workflows/ci.yml | sed -n 's/^pull_request //p')
if [ -n "$pr" ]; then pass "pull_request has a paths list"; else fail "no paths list under pull_request"; fi
if [ "$push" = "$pr" ]; then pass "push's list is pull_request's"; else fail "push and pull_request filter differently"; fi
# What it is meant to do: docs alone skip, code and the doc a test reads run.
want="README.md skipped
docs/design-14-encrypted-storage.md skipped
CHANGELOG.md skipped
.prawduct/changes/x.md skipped
docs/design-10-turn-state-and-sending.md runs
CLAUDE.md runs
gitctl/CLAUDE.md runs
scripts/aidc runs
.github/workflows/ci.yml runs
mcp/src/aidc_mcp/server.py runs"
mapfile -t probe < <(printf '%s\n' "$want" | cut -d' ' -f1)
got=$(python3 "$FILTER" runs .github/workflows/ci.yml "${probe[@]}")
if [ "$got" = "$want" ]; then pass "docs alone are skipped; code, CLAUDE.md and a doc a test reads run"
else fail "the filter reads otherwise:"; diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") | sed 's/^/      /'; fi

echo "=== no skipped file is read by anything CI runs ==="
# What reads files in CI: the shell unit tests, the MCP tests, the release scripts lint runs and
# the Makefile. Not the CLI, the workflows or CODEOWNERS: they print a doc's name (help text, a
# notice) and read none. A script a test runs that opened a doc would not be seen here.
readers=$(git ls-files tests/unit mcp/tests release Makefile | grep -v '^tests/unit/test-ci-paths\.sh$' \
    | grep -vE '\.md$')
skipped=$(python3 "$FILTER" skipped .github/workflows/ci.yml)
if [ -n "$skipped" ]; then pass "the filter skips some files ($(printf '%s\n' "$skipped" | wc -l))"
else fail "the filter skips nothing"; fi
# shellcheck disable=SC2086
hits=$(python3 "$FILTER" named .github/workflows/ci.yml $readers)
if [ -z "$hits" ]; then pass "no skipped file is named by a test, the release scripts or the Makefile"
else fail "skipped files that something CI runs names (add each back to ci.yml as a plain line):"; printf '%s\n' "$hits" | sed 's/^/      /'; fi

echo
echo "ci paths: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
