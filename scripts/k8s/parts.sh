#!/usr/bin/env bash
# aidc's own running parts in the user's namespace, for `aidc upgrade <part>`
# (scripts/part-upgrade.sh): whether each runs, and its own start code run again. docker/parts.sh
# is the same for this machine. Sourced.

# shellcheck source=lib.sh
# shellcheck source=../lib/parts.sh
declare -F parts_merge >/dev/null || . "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/lib/parts.sh"
declare -F k8s_load_settings >/dev/null || . "${AIDC_SCRIPTS:?AIDC_SCRIPTS not set}/k8s/lib.sh"
# shellcheck source=manifests.sh
declare -F k8s_node_selector >/dev/null || . "$AIDC_SCRIPTS/k8s/manifests.sh"

parts_require() { k8s_require || exit 1; }
# Syncthing syncs a person's own conversations with their machines (sync.peers, this machine's):
# never another user's, whose peers these are not (CLI-32).
part_has() {
    [ "$1" != sync ] || [ -z "${AIDC_ACT_AS:-}" ] || { printf "aidc sync is about your own user, not %s: aidc user use --own first" "$AIDC_ACT_AS"; return 1; }
}

# part_state <part>: RUNNING, STARTING or NOT RUNNING; returns 2, saying why on stdout, when the
# cluster did not answer.
part_state() {
    local name
    case "$1" in
        git) name=git ;;
        mcp) name="$K8S_MCP_NAME" ;;
        broker) name="$K8S_BROKER_NAME" ;;
        sync) name="$K8S_SYNC_NAME" ;;
    esac
    k8s_deployment_state "$(k8s_user_ns "$AIDC_K8S_USER")" "$name"
}

# part_roll <part>: it again, from this aidc version's image.
part_roll() {
    case "$1" in
        git) bash "$AIDC_SCRIPTS/k8s/git-setup.sh" ;;
        mcp) AIDC_BACKEND_FLAG=kubernetes AIDC_MCP_RECREATE=1 bash "$AIDC_SCRIPTS/cmd-mcp.sh" start ;;
        broker) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-claude.sh" broker start ;;
        sync) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-sync.sh" start ;;
    esac
}

# parts_versions: as docker/parts.sh's, for the user's namespace. A pod's version is its workload's
# image tag (Syncthing's is its own). One this version built again since is behind too, where this
# machine built it: what its pods run is compared with the record aidc k8s build keeps here
# (k8s_image_digest); a machine with no record cannot tell. A part scaled to nothing is off.
parts_versions() {
    local out rows a b c d want
    out=$(k8s_get "$(k8s_user_ns "$AIDC_K8S_USER")" deployment,statefulset,pod -o json) \
        || { printf 'the cluster did not answer: %s' "$out"; return 2; }
    [ -n "$out" ] || return 0
    rows=$(printf '%s' "$out" | jq -r --arg tag "$AIDC_VERSION_TAG" --arg mcp "$K8S_MCP_NAME" \
        --arg broker "$K8S_BROKER_NAME" --arg sync "$K8S_SYNC_NAME" --arg syncimage "$K8S_SYNC_IMAGE" '
        def row($kind; $who; $v; $st): "\($kind)|\($who)|\($v)|\($st)";
        def session($l): ($l["aidc/session"] // "") != "" and ($l.app == "dev" or $l.app == "proxy");
        (.items[] | select(.kind == "Pod" and .metadata.deletionTimestamp == null) | .metadata.labels as $l
        | (if session($l) then "session|\($l["aidc/session"])"
           elif $l.app == "git" then "part|git" elif $l.app == $mcp then "part|mcp"
           elif $l.app == $broker then "part|broker" else empty end) as $who
        | ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
        | select((.image | endswith(":" + $tag)) and (.image | test("/aidc/[^/]+:")) and (.imageID | test("@sha256:")))
        | "\($who)|\(.image | sub("^.*/aidc/"; "aidc/"))|run \(.imageID | split("@") | last)"),
        (.items[] | select(.kind != "Pod") | .metadata as $m | .metadata.labels as $l
        | select(session($l) or .spec.replicas != 0)
        | ([.spec.template.spec | (.initContainers // [])[], .containers[] | .image]) as $images
        | (if $m.name == "git" then ["part", "git"]
           elif $m.name == $mcp then ["part", "mcp"]
           elif $m.name == $broker then ["part", "broker"]
           elif $m.name == $sync then ["part", "sync"]
           elif session($l) then ["session", $l["aidc/session"]]
           else empty end) as $w
        | if $w[1] == "sync" and $w[0] == "part" then
              ([$images[] | select(test("syncthing"))] | first // $images[0]) as $i | row("part"; "sync"; ($i | split(":") | last); (if $i == $syncimage then "current" else "behind" end))
          else
              [$images[] | select(test("/aidc/[^/]+:")) | split(":") | last] as $tags
              | if ($tags | length) == 0 then row($w[0]; $w[1]; "?"; "unknown it runs \($images[0])")
                else ([$tags[] | select(. != $tag)] | first) as $old
                | if $old == null then row($w[0]; $w[1]; $tag; "current") else row($w[0]; $w[1]; $old; "behind") end end
          end)') || { printf 'its answer could not be read'; return 2; }
    [ -z "${AIDC_ACT_AS:-}" ] || rows=$(printf '%s\n' "$rows" | grep -v '^part|sync|' || true)
    [ -n "$rows" ] || return 0
    printf '%s\n' "$rows" | sort -u | while IFS='|' read -r a b c d; do
        case "$d" in
            "run "*)
                want=$(k8s_image_digest "$c")
                [ -z "$want" ] || [ "$want" = "${d#run }" ] || printf '%s|%s|%s, built again since|behind\n' "$a" "$b" "$AIDC_VERSION_TAG" ;;
            *) printf '%s|%s|%s|%s\n' "$a" "$b" "$c" "$d" ;;
        esac
    done | parts_merge
}

# parts_settings_ready <part or session...>: whether the settings these parts are started with are
# the ones that belong there (k8s_settings_ready), asked before anything is listed or confirmed.
# Sessions and Syncthing send none.
parts_settings_ready() {
    local w
    for w in "$@"; do
        case "$w" in
            part:git|part:mcp|part:broker)
                k8s_settings_ready "$(k8s_user_ns "$AIDC_K8S_USER")" "aidc upgrade"
                return ;;
        esac
    done
}

# parts_blind: 0 when this machine has no record of this version's builds, so that one built again
# elsewhere shows as current.
parts_blind() { [ -z "$(k8s_image_digest "aidc/dev-base:${AIDC_VERSION_TAG}")" ]; }

part_taint() {
    local t
    t=$(k8s_session_taint "$(k8s_user_ns "$AIDC_K8S_USER")" "$1")
    printf '%s' "${t%% *}"
}

# parts_images_ready <part or session...>: whether the cluster can pull what these move onto, asked
# once, before anything is restarted; says which image is missing when not.
parts_images_ready() {
    local w roles="" sel
    for w in "$@"; do
        case "$w" in
            part:git) roles="${roles} gitctl" ;;
            part:mcp) roles="${roles} mcp" ;;
            part:broker) roles="${roles} broker" ;;
            session:*) case "$roles" in *"$K8S_SESSION_IMAGE_ROLES"*) ;; *) roles="${roles} ${K8S_SESSION_IMAGE_ROLES}" ;; esac ;;
        esac
    done
    [ -n "$roles" ] || return 0
    sel=$(k8s_node_selector) || return 1
    k8s_images_check "$(k8s_user_ns "$AIDC_K8S_USER")" upgrade-all "$sel" "${roles# }"
}
session_roll() { bash "$AIDC_SCRIPTS/k8s/session-upgrade.sh" "$1" --yes; }
