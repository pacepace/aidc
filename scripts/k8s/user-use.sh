#!/usr/bin/env bash
# aidc user use [<name>|--own]: the aidc user this machine's commands act as from now on (CLI-32).

set -euo pipefail
: "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}"
# shellcheck source=lib.sh
. "$AIDC_SCRIPTS/k8s/lib.sh"
# shellcheck source=../lib/act-as.sh
. "$AIDC_SCRIPTS/lib/act-as.sh"

case "${1:-}" in -h|--help) exec bash "$AIDC_SCRIPTS/cmd-user.sh" --help ;; esac
[ $# -le 1 ] || die "usage: aidc user use [<name>|--own]"
own=$(aidc_own_user) f=$(aidc_act_as_file)
case "${1:-}" in
    "")
        kept=$(aidc_kept_user)
        if [ -z "$kept" ] || [ "$kept" = "$own" ]; then printf '%s (your own)\n' "$own"
        else printf '%s (your own is %s: aidc user use --own goes back)\n' "$kept" "$own"; fi
        exit 0 ;;
    --own|"$own") rm -f "$f"; info "commands act as ${own}, your own user"; exit 0 ;;
    -*) die "unknown option: $1 (aidc user use [<name>|--own])" ;;
esac
aidc_act_as_valid "$1" || die "'$1' is not the name of an aidc user (lowercase letters, digits and dashes)"
# Kept only once it works from here: every later command would fail on a wrong name.
AIDC_ACT_AS="$1"; export AIDC_ACT_AS
k8s_require || exit 1
tmp=$(mktemp "${f}.XXXXXX") && printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$f" || die "cannot write ${f}"
info "commands about the cluster act as $1 from now on (aidc user use --own goes back; --user <name> on a command wins)"
[ -f "$(k8s_user_kubeconfig "$1")" ] || info "with this machine's own cluster credentials: there is no $(k8s_user_kubeconfig "$1")"
[ "$AIDC_K8S_SETTINGS" = kept ] || info "$1 keeps no settings yet: aidc config global edit makes them"
