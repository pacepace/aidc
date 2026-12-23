#!/usr/bin/env bash
# Unit test for .devcontainer/claude-plugins.sh: the plugins a session's or the repo's settings
# enable are installed before its Claude starts. Without it a repo's governance plugin was enabled
# in a cluster session, never installed, and nothing said so (2026-12-22).
#
# No network: `claude` is a stub that logs its arguments and writes the registry files as the real
# one does (measured with 2.1.356). Scratch lives under tests/scratch/ (gitignored).
set -uo pipefail
AIDC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/claude-plugins-unit-$$"
PASS=0 FAIL=0
trap 'chmod -R u+w "$SCRATCH" 2>/dev/null; rm -rf "$SCRATCH"' EXIT
check() { # <what> <expected> <actual>
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1))
    else echo "  FAIL: $1"; echo "        expected: $2"; echo "        actual:   $3"; FAIL=$((FAIL + 1)); fi
}
has() { case "$2" in *"$1"*) echo yes ;; *) echo "no: $2" ;; esac; }
# shellcheck source=../../.devcontainer/claude-plugins.sh
. "$AIDC_ROOT/.devcontainer/claude-plugins.sh"

CFG="$SCRATCH/cfg" REPO="$SCRATCH/repo" LOG="$SCRATCH/log" STUB="$SCRATCH/claude"
export CFG LOG
mkdir -p "$SCRATCH"
cat > "$STUB" <<'STUBEOF'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
mkdir -p "$CFG/plugins"
k="$CFG/plugins/known_marketplaces.json" i="$CFG/plugins/installed_plugins.json"
[ -f "$k" ] || echo '{}' > "$k"; [ -f "$i" ] || echo '{"plugins":{}}' > "$i"
case "$2 $3" in
    "marketplace add")
        [ -z "${STUB_FAIL:-}" ] || { echo "Cloning..."; echo "no such repo"; exit 1; }
        n="${4%%#*}"; n="${n##*/}"; jq --arg n "$n" '.[$n] = {}' "$k" > "$k.t" && mv "$k.t" "$k" ;;
    # Known from another source than the settings give now: Claude answers as if it had none.
    "install "*) jq -e --arg n "${3#*@}" '.[$n].old' "$k" >/dev/null \
            && { echo "Plugin not found in marketplace"; exit 1; }
        jq --arg p "$3" '.plugins[$p] = [{scope: "user"}]' "$i" > "$i.t" && mv "$i.t" "$i" ;;
esac
STUBEOF
chmod +x "$STUB"
fresh() { rm -rf "$CFG" "$REPO"; mkdir -p "$CFG" "$REPO/.claude"; : > "$LOG"; }
go() { aidc_install_enabled_plugins "$STUB" "$CFG" "$REPO" 2>&1; }
MARKET='"extraKnownMarketplaces":{"guard":{"source":{"source":"github","repo":"o/guard","ref":"main"}}}'

echo "=== a plugin the repo enables ==="
fresh; printf '{"enabledPlugins":{"g@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
out=$(go)
check "its marketplace is added at the ref the settings give, then it is installed" \
    "plugin marketplace add o/guard#main|plugin install g@guard --scope user|" "$(tr '\n' '|' < "$LOG")"
check "...and said" yes "$(has 'installing plugin g@guard' "$out")"
: > "$LOG"; out=$(go)
check "the next start runs nothing and says nothing" "|" "$(cat "$LOG")|$out"

echo "=== where it is enabled ==="
fresh; printf '{"enabledPlugins":{"g@guard":true}}' > "$CFG/settings.json"; printf '{%s}' "$MARKET" > "$REPO/.claude/settings.json"
go >/dev/null
check "enabled by the session's settings, marketplace declared by the repo's: installed" yes "$(has 'install g@guard' "$(cat "$LOG")")"
fresh; printf '{"enabledPlugins":{"g@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
printf '{"enabledPlugins":{"g@guard":false}}' > "$REPO/.claude/settings.local.json"
go >/dev/null
check "turned off by the repo's local settings: not installed" "" "$(cat "$LOG")"
fresh; printf 'not json' > "$CFG/settings.json"; printf '{"enabledPlugins":{"g@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
go >/dev/null
check "an unreadable settings file does not lose the other's plugins" yes "$(has 'install g@guard' "$(cat "$LOG")")"
fresh; printf '{"extraKnownMarketplaces":{"guard":{"source":{"source":"git","url":"https://h.example/mine/guard.git"}}}}' > "$CFG/settings.json"
printf '{"enabledPlugins":{"g@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
go >/dev/null
check "a marketplace both declare is added from the session's own source (Claude refuses the repo's)" \
    "plugin marketplace add https://h.example/mine/guard.git" "$(head -n 1 "$LOG")"
fresh; mkdir "$CFG/plugins"; echo '{"guard":{"old":true}}' > "$CFG/plugins/known_marketplaces.json"
printf '{"enabledPlugins":{"g@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
out=$(go)
check "a marketplace had from before that Claude no longer accepts: added again, then installed" \
    "plugin install g@guard --scope user|plugin marketplace add o/guard#main|plugin install g@guard --scope user|" "$(tr '\n' '|' < "$LOG")"
check "...with no warning, as it now runs" "no" "$(case "$out" in *WARNING*) echo "yes: $out" ;; *) echo no ;; esac)"
fresh; mkdir "$CFG/plugins"; echo '{"guard":{"old":true}}' > "$CFG/plugins/known_marketplaces.json"
printf '{"enabledPlugins":{"g@guard":true,"h@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
out=$(STUB_FAIL=1 go)
check "...and when it cannot be: tried once, each plugin named with why" "1 yes yes" \
    "$(grep -c 'marketplace add' "$LOG") $(has 'g@guard is enabled but NOT running: Plugin not found in marketplace; and adding its marketplace again: no such repo' "$out") $(has 'h@guard is enabled but NOT running: Plugin not found' "$out")"
fresh; go >/dev/null
check "no settings: nothing runs" "" "$(cat "$LOG")"

echo "=== what is refused, and said ==="
fresh; printf '{"enabledPlugins":{"g@guard":true},"extraKnownMarketplaces":{"guard":{"source":{"source":"directory","path":"/home/x/guard"}}}}' > "$REPO/.claude/settings.json"
out=$(go)
check "a marketplace that is a folder of some machine is not added" "" "$(cat "$LOG")"
check "...and that the plugin is not there is said" yes "$(has 'g@guard is enabled but NOT running: no settings here' "$out")"
fresh; printf '{"enabledPlugins":{"--help@x":true,"a b@guard":true,"t@builtin":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
out=$(go)
check "a name that is no plugin id, or is built in, never reaches the command line" "" "$(cat "$LOG")"
check "...and the ones that are no id are named" "yes yes" "$(has 'NOT running: --help@x' "$out") $(has 'NOT running: a b@guard' "$out")"
fresh; printf '{"enabledPlugins":{"g@guard":true,"h@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
out=$(STUB_FAIL=1 go); rc=$?
check "a marketplace that cannot be added: tried once, Claude still starts" "0 1" "$rc $(wc -l < "$LOG" | tr -d ' ')"
check "...each of its plugins named as not running, with the reason" "yes yes" \
    "$(has 'g@guard is enabled but NOT running: could not add its marketplace o/guard#main: no such repo' "$out") $(has 'h@guard is enabled but NOT running: could not add' "$out")"
printf '#!/bin/sh\nsleep 5\n' > "$SCRATCH/slow"; chmod +x "$SCRATCH/slow"
out=$(AIDC_PLUGIN_TIMEOUT=1 aidc_install_enabled_plugins "$SCRATCH/slow" "$CFG" "$REPO" 2>&1)
check "one that never answers is given up on, saying so" yes "$(has 'no answer in 1s' "$out")"
fresh; mkdir "$CFG/plugins"; echo '{"guard":{}}' > "$CFG/plugins/known_marketplaces.json"
printf '{"enabledPlugins":{"g@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
printf '#!/bin/sh\necho "$*" >> "$LOG"\nsleep 5\n' > "$SCRATCH/slow"
AIDC_PLUGIN_TIMEOUT=1 aidc_install_enabled_plugins "$SCRATCH/slow" "$CFG" "$REPO" >/dev/null 2>&1
check "...an install too: its marketplace is not added again for that" "plugin install g@guard --scope user" "$(cat "$LOG")"
fresh; printf '{"enabledPlugins":{"s@claude-plugins-official":true}}' > "$CFG/settings.json"
go >/dev/null
check "Anthropic's marketplace needs no declaring" yes "$(has 'marketplace add anthropics/claude-plugins-official' "$(cat "$LOG")")"
if [ "$(id -u)" != 0 ]; then
    fresh; mkdir "$CFG/plugins"; chmod a-w "$CFG/plugins"
    printf '{"enabledPlugins":{"g@guard":true},%s}' "$MARKET" > "$REPO/.claude/settings.json"
    out=$(go)
    check "the machine's plugins shared read-only: says to install it there" yes "$(has 'run there: claude plugin install g@guard' "$out")"
    check "...and tries nothing" "" "$(cat "$LOG")"
fi

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
