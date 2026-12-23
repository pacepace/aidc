#!/usr/bin/env bash
# aidc config global [edit], acting as another aidc user (CLI-32): their settings, kept on the
# cluster (ConfigMap aidc-settings in their area) for everyone who works as them.

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"

[ $# -le 1 ] || die "usage: aidc config global [edit] --user <name>"
k8s_require || exit 1
ns=$(k8s_user_ns "$AIDC_K8S_USER")
raw=$(k8s_get "$ns" configmap "$K8S_SETTINGS_CM" -o json) || die "cannot read ${AIDC_K8S_USER}'s settings: ${raw}"
have=$(printf '%s' "${raw:-null}" | jq -r '.data["config.yaml"] // ""')
rv=$(printf '%s' "${raw:-null}" | jq -r '.metadata.resourceVersion // ""')

case "${1:-}" in
    "")
        if [ -n "$raw" ]; then printf '%s\n' "$have"
        else info "${AIDC_K8S_USER} keeps no settings yet: aidc config global edit --user ${AIDC_K8S_USER} makes them"; fi
        exit 0 ;;
    edit) ;;
    *) die "usage: aidc config global [edit] --user <name>" ;;
esac

[ -n "$raw" ] || have="# The settings of the aidc user ${AIDC_K8S_USER}, kept on the cluster for everyone who works as them.
# The same settings as in your own ~/.config/aidc/config.yaml, but for what is a machine's own
# (backend, kubernetes, storage, sync, ports, testament, audit_dir) and anything that names a file.
#
# orchestrator:
#   callback_url: https://orchestrator.example.com
# mcp:
#   session_create: true
# git:
#   mode: ask
# claude_accounts:
#   - {name: work, switch_at: 80}"
tmpdir=$(umask 077 && mktemp -d); f="${tmpdir}/${AIDC_K8S_USER}.yaml"
KEEP=0
trap '[ "$KEEP" = 1 ] || rm -rf "$tmpdir"' EXIT
printf '%s\n' "$have" > "$f"
# lost <why>: the edit is kept for the person to use again.
lost() { KEEP=1; die "$1 (nothing was changed; your edit is in ${f})"; }
${EDITOR:-vim} "$f" || lost "the editor failed"
new=$(cat "$f")
if [ -n "$raw" ] && [ "$new" = "$have" ]; then info "no change"; exit 0; fi
json=$(aidc_yq '. // {}' -o=json -I=0 "$f" 2>/dev/null) && [ "$(printf '%s' "$json" | jq -r type 2>/dev/null)" = object ] \
    || lost "that is not YAML settings"
bad=$(printf '%s' "$json" | jq -r --argjson keys "$K8S_SETTINGS_KEYS" "def settings_bad: ${K8S_SETTINGS_BAD};"'([keys[] | select(IN($keys[]) | not)]
    + [settings_bad[] | map(tostring | @json[1:-1]) | join(".")]) | unique | join(", ")')
[ -z "$bad" ] || lost "these cannot be kept for everyone (a machine's own, no setting aidc has, one that names a file, or text with a quote, a line break, a backslash, a backtick or a dollar sign): ${bad}"
verb=create; [ -z "$rv" ] || verb=replace
jq -n --arg ns "$ns" --arg name "$K8S_SETTINGS_CM" --arg rv "$rv" --rawfile cfg "$f" \
    '{apiVersion: "v1", kind: "ConfigMap", metadata: ({name: $name, namespace: $ns, labels: {"app.kubernetes.io/managed-by": "aidc"}}
      + (if $rv == "" then {} else {resourceVersion: $rv} end)), data: {"config.yaml": $cfg}}' \
    | k8s_kubectl "$verb" -f - >/dev/null || lost "the cluster did not take the settings: someone may have changed them meanwhile"
info "saved ${AIDC_K8S_USER}'s settings; what runs takes them when it is started again: aidc mcp start, aidc git start, aidc claude broker start (each with --user ${AIDC_K8S_USER})"
