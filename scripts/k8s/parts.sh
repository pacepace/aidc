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
part_has() { :; }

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
        mcp) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-mcp.sh" start ;;
        broker) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-claude.sh" broker start ;;
        sync) AIDC_BACKEND_FLAG=kubernetes bash "$AIDC_SCRIPTS/cmd-sync.sh" start ;;
    esac
}

# parts_versions: as docker/parts.sh's, for the user's namespace. A pod's version is its workload's
# image tag (Syncthing's is its own); an image built again under the same tag is not seen here.
parts_versions() {
    local out
    out=$(k8s_get "$(k8s_user_ns "$AIDC_K8S_USER")" deployment,statefulset -o json) \
        || { printf 'the cluster did not answer: %s' "$out"; return 2; }
    [ -n "$out" ] || return 0
    printf '%s' "$out" | jq -r --arg tag "$AIDC_VERSION_TAG" --arg mcp "$K8S_MCP_NAME" \
        --arg broker "$K8S_BROKER_NAME" --arg sync "$K8S_SYNC_NAME" --arg syncimage "$K8S_SYNC_IMAGE" '
        def row($kind; $who; $v; $st): "\($kind)|\($who)|\($v)|\($st)";
        .items[] | .metadata as $m | .metadata.labels as $l
        | ([.spec.template.spec | (.initContainers // [])[], .containers[] | .image]) as $images
        | (if $m.name == "git" then ["part", "git"]
           elif $m.name == $mcp then ["part", "mcp"]
           elif $m.name == $broker then ["part", "broker"]
           elif $m.name == $sync then ["part", "sync"]
           elif ($l["aidc/session"] // "") != "" and ($l.app == "dev" or $l.app == "proxy") then ["session", $l["aidc/session"]]
           else empty end) as $w
        | if $w[1] == "sync" and $w[0] == "part" then
              ([$images[] | select(test("syncthing"))] | first // $images[0]) as $i | row("part"; "sync"; ($i | split(":") | last); (if $i == $syncimage then "current" else "behind" end))
          else
              [$images[] | select(test("/aidc/[^/]+:")) | split(":") | last] as $tags
              | if ($tags | length) == 0 then row($w[0]; $w[1]; "?"; "unknown it runs \($images[0])")
                else ([$tags[] | select(. != $tag)] | first) as $old
                | if $old == null then row($w[0]; $w[1]; $tag; "current") else row($w[0]; $w[1]; $old; "behind") end end
          end' 2>/dev/null | parts_merge
}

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
