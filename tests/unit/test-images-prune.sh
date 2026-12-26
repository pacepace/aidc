#!/usr/bin/env bash
# Unit tests for `aidc images prune` (scripts/cmd-images.sh, scripts/k8s/images-prune.sh): the same
# command on both backends removes the aidc images of other versions and keeps this version's and
# any a container or pod uses. On Docker it runs `docker rmi`; in the cluster it removes the
# registry's tag and revision links, keeps everything a kept image's index lists (its platform
# manifests carry no tag), collects and restarts the registry, and refuses while a build runs.
#
# docker and kubectl are stubs. The kubectl stub runs the commands aidc sends into the registry
# pod for real, against a fake registry folder laid out as the registry stores it, so what gets
# deleted is decided and done by the code under test. Scratch lives under tests/scratch/.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/images-prune-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc" "$SCRATCH/home/.local/state/aidc"
V="$(head -n1 "$AIDC_ROOT/VERSION")"

check() { # desc condition...
    local d="$1"; shift
    if "$@"; then echo "  PASS: $d"; PASS=$((PASS + 1)); else echo "  FAIL: $d"; FAIL=$((FAIL + 1)); fi
}
has() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
hasnt() { ! has "$1" "$2"; }

# --- docker stub -------------------------------------------------------------------------------
cat > "$SCRATCH/bin/docker" <<'STUB_DOCKER_PRUNE_x70'
#!/bin/sh
printf '%s\n' "$*" >> "$D_LOG"
# `images --filter label=org.aidc.image`: the images aidc's builds labelled, tagged or not
# (sha256:old-unlabelled and sha256:dang were built before the label: not in that list).
case "$1" in
    info) exit 0 ;;
    ps) printf 'cid1\ncid2\n' ;;
    inspect)
        # cid1 runs v1.9.9; cid2 a build of v1.9.8 whose image a rebuild has left with no tag.
        case "$*" in *Config.Image*cid2*) echo aidc/dev:v1.9.8; exit 0 ;; *Config.Image*) echo aidc/dev-base:v1.9.9; exit 0 ;; esac
        case "$*" in *cid2*) echo sha256:labinuse ;; *) echo sha256:inuse ;; esac ;;
    images)
        case "$*" in
            *"label=org.aidc.image"*)
                printf '%s\n' "aidc/mcp|${V}|sha256:cur" "aidc/mcp|v1.9.10|sha256:old" \
                    "aidc/dev-base|v1.9.9|sha256:inuse" "aidc/gitctl|v9.0.0|sha256:new" \
                    "<none>|<none>|sha256:labdang0000000000aa" "<none>|<none>|sha256:labdang0000000000aa" \
                    "aidc/dev-base|<none>|sha256:labrepo00000000bb" "<none>|<none>|sha256:labinuse" \
                    "<none>|<none>|sha256:labstuck000000000cc" "<none>|<none>|sha256:cur" ;;
            *)
                printf '%s\n' "aidc/mcp|${V}|sha256:cur" "aidc/mcp|v1.9.10|sha256:old" \
                    "aidc/dev-base|v1.9.9|sha256:inuse" "aidc/squid|<none>|sha256:dang" "aidc/proxy|v1.9.9|sha256:sib" \
                    "aidc/proxy|v1.9.8|sha256:sib8" "aidc/dev-base|v1.9.7|sha256:inuse" "aidc/proxy|v1.9.7|sha256:sib7" \
                    "other/thing|v1|sha256:x" "aidc/broker|v1.9.10|sha256:stuck" "aidc/gitctl|v9.0.0|sha256:new" \
                    "<none>|<none>|sha256:unlabelled" "<none>|<none>|sha256:labdang0000000000aa" ;;
        esac ;;
    rmi) [ "$2" = aidc/broker:v1.9.10 ] && exit 1; [ "$2" = sha256:labstuck000000000cc ] && exit 1; exit 0 ;;
esac
exit 0
STUB_DOCKER_PRUNE_x70
# --- kubectl stub --------------------------------------------------------------------------------
cat > "$SCRATCH/bin/kubectl" <<'STUB_KUBECTL_PRUNE_x70'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$K_LOG"
case "$*" in
    *"auth can-i create pods -n aidc-system"*) echo "${K_CAN:-yes}"; [ "${K_CAN:-yes}" = yes ]; exit ;;
    *"get pods -l app=registry"*) echo registry-abc; exit 0 ;;
    *"get pods -o name"*) [ -n "${K_PODS_FAIL:-}" ] && exit 1
        [ -n "${K_BUILDER:-}" ] && echo pod/builder-1; echo pod/registry-abc; exit 0 ;;
    *"config view"*"cluster.server"*) echo https://lab:6443; exit 0 ;;
    *"config view"*) exit 0 ;;
    *"get pods,deployments"*) [ -n "${K_INUSE_FAIL:-}" ] && exit 1; printf '%s' "$K_IMAGES"; exit 0 ;;
    *"rollout restart"*) [ -n "${K_ROLLOUT_FAIL:-}" ] && exit 1; exit 0 ;;
    *"rollout "*) exit 0 ;;
    *" exec "*)
        while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done; shift
        args=(); for a in "$@"; do args+=("${a//\/var\/lib\/registry/$K_REG}"); done
        case "${args[0]}" in
            registry) echo gc >> "$K_LOG"; [ -n "${K_GC_FAIL:-}" ] && exit 1; exit 0 ;;
            sh) case "$*" in *"echo checked"*) [ -n "${K_EXEC_CHECK_FAIL:-}" ] && exit 1 ;; esac ;;
            du) printf '1.0G\t/var/lib/registry\n'; exit 0 ;;
        esac
        exec "${args[@]}" ;;
esac
exit 0
STUB_KUBECTL_PRUNE_x70
chmod +x "$SCRATCH/bin/docker" "$SCRATCH/bin/kubectl"
export HOME="$SCRATCH/home" XDG_STATE_HOME="$SCRATCH/home/.local/state" V \
    D_LOG="$SCRATCH/docker.log" K_LOG="$SCRATCH/kubectl.log" K_REG="$SCRATCH/reg"
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
run() { : > "$D_LOG"; : > "$K_LOG"; ("$AIDC_ROOT/scripts/aidc" "$@" 2>&1 </dev/null); echo "exit=$?"; }

echo "=== the command ==="
out=$(run images)
check "no verb prints the help" has "aidc images prune" "$out"
out=$(run images tidy)
check "an unknown verb is refused" has "unknown images subcommand: tidy" "$out"
check "...exit 2" has "exit=2" "$out"

echo "=== Docker ==="
printf 'mcp:\n  port: 7878\n' > "$HOME/.config/aidc/config.yaml"
out=$(run images prune --dry-run)
check "dry run: an old version's image would go" has "remove  aidc/mcp:v1.9.10" "$out"
check "...this version's stays" hasnt "aidc/mcp:${V}" "$out"
check "...one a container uses is kept, saying why" has "keep    aidc/dev-base:v1.9.9 (a container uses it)" "$out"
check "...and the other images of that version, which what runs starts containers of" has "keep    aidc/proxy:v1.9.9 (a container runs another part of v1.9.9)" "$out"
check "...also when a rebuild left the image it runs with no tag" has "keep    aidc/proxy:v1.9.8 (a container runs another part of v1.9.8)" "$out"
check "...but not those of an older version that only shares an image with it" has "remove  aidc/proxy:v1.9.7" "$out"
check "...an untagged aidc/ image without aidc's label (built before it) is not touched" hasnt "squid" "$out"
check "...nor anything not aidc's" hasnt "other/thing" "$out"
check "...a newer version's is kept, saying why" has "keep    aidc/gitctl:v9.0.0 (newer than this aidc" "$out"
check "...and nothing is removed" hasnt "rmi" "$(cat "$D_LOG")"
check "an untagged image aidc built (labelled) would go, named by its id, once" has \
    "remove  <none> labdang00000 (untagged, built by aidc)" "$out"
check "...once" test "$(printf '%s\n' "$out" | grep -c labdang)" = 1
check "...one with an aidc/ name and no tag too" has "remove  <none> labrepo00000 (untagged, built by aidc)" "$out"
check "...one a container uses is kept, saying why" has "keep    <none> labinuse (untagged; a container uses it)" "$out"
check "...an id that still has a tag is not an untagged image" hasnt "<none> cur" "$out"
check "...an untagged image with no aidc label (built before it, or not aidc's) is not touched" hasnt "unlabelled" "$out"
check "...counted with the others" has "would remove 6 image(s); keeping ${V} and 6 other(s)" "$out"
check "...asking docker for aidc's label" has "images --no-trunc --filter label=org.aidc.image" "$(cat "$D_LOG")"
out=$(run images prune)
check "an untagged image aidc built is removed by its id" has "rmi sha256:labdang0000000000aa" "$(cat "$D_LOG")"
check "...said as removed" has "removed <none> labdang00000 (untagged, built by aidc)" "$out"
check "...not one a container uses" hasnt "rmi sha256:labinuse" "$(cat "$D_LOG")"
check "...not an id with a tag" hasnt "rmi sha256:cur" "$(cat "$D_LOG")"
check "...not one without aidc's label" hasnt "rmi sha256:unlabelled" "$(cat "$D_LOG")"
check "...one docker refuses is reported" has "failed  <none> labstuck0000 (docker rmi refused it)" "$out"
check "...counted" has "removed 4 image(s); kept ${V} and 6 other(s)" "$out"
check "...and the failures with the others" has "2 image(s) could not be removed" "$out"
check "an old version's image is removed by its tag" has "rmi aidc/mcp:v1.9.10" "$(cat "$D_LOG")"
check "...not this version's" hasnt "rmi aidc/mcp:${V}" "$(cat "$D_LOG")"
check "...not one in use" hasnt "rmi aidc/dev-base" "$(cat "$D_LOG")"
check "...not a newer version's" hasnt "rmi aidc/gitctl" "$(cat "$D_LOG")"
check "one docker refuses is reported" has "failed  aidc/broker:v1.9.10 (docker rmi refused it)" "$out"
check "...and the command fails" has "exit=1" "$out"
out=$(run images prune --help)
check "the help says a one-time docker image prune clears untagged images from before the label" \
    has "one-time \`docker image prune\` clears those" "$out"

echo "=== Kubernetes ==="
cat > "$HOME/.config/aidc/config.yaml" <<'CFG_PRUNE_x70'
kubernetes:
  context: lab
  user: alice
  storage_class: shared-disk
CFG_PRUNE_x70
h() { printf '%064d' "$1"; }   # a digest's hex
I1=$(h 1) C1=$(h 2) C2=$(h 3) O1=$(h 4) U1=$(h 5) UC=$(h 6) X1=$(h 7) S1=$(h 8) N1=$(h 10) D1=$(h 11)
make_registry() {
    rm -rf "$K_REG"
    local R="$K_REG/docker/registry/v2/repositories" B="$K_REG/docker/registry/v2/blobs/sha256"
    tag() { mkdir -p "$R/$1/_manifests/tags/$2/current"; printf 'sha256:%s' "$3" > "$R/$1/_manifests/tags/$2/current/link"; }
    rev() { mkdir -p "$R/$1/_manifests/revisions/sha256/$2"; printf 'sha256:%s' "$2" > "$R/$1/_manifests/revisions/sha256/$2/link"; }
    gone() { mkdir -p "$R/$1/_manifests/revisions/sha256/$2"; }   # deleted by the registry: no link
    blob() { mkdir -p "$B/${1:0:2}/$1"; printf '%s' "$2" > "$B/${1:0:2}/$1/data"; }
    tag aidc/mcp "$V" "$I1"; tag aidc/mcp v1.9.10 "$O1"; tag aidc/mcp v1.9.9 "$U1"; tag aidc/mcp v9.0.0 "$N1"
    for d in "$I1" "$C1" "$C2" "$O1" "$U1" "$UC" "$X1" "$N1"; do rev aidc/mcp "$d"; done
    blob "$N1" '{}' 
    blob "$I1" "{\"manifests\":[{\"digest\":\"sha256:${C1}\"},{\"digest\":\"sha256:${C2}\"}]}"
    blob "$U1" "{\"manifests\":[{\"digest\":\"sha256:${UC}\"}]}"
    # The platform manifests the kept indexes list: stored, with nothing more of their own.
    blob "$C1" '{"layers":[]}'; blob "$C2" '{"layers":[]}'; blob "$UC" '{"layers":[]}'
    tag aidc/squid "$V" "$S1"; rev aidc/squid "$S1"; blob "$S1" '{}'
    gone aidc/squid "$(h 9)"
    # The session image of the version whose control server runs, while no session does.
    tag aidc/dev v1.9.9 "$D1"; rev aidc/dev "$D1"; blob "$D1" '{}'
}
R="$K_REG/docker/registry/v2/repositories/aidc/mcp/_manifests"
export K_IMAGES="localhost:5000/aidc/mcp:v1.9.9 nginx:1.27 localhost:5000/aidc/mcp:${V}"
REC="$XDG_STATE_HOME/aidc/k8s-images"
write_record() {
    printf 'https://lab:6443 aidc/mcp:v1.9.10 sha256:a\nhttps://lab:6443 aidc/mcp:%s sha256:b\nhttps://other:6443 aidc/mcp:v1.9.10 sha256:c\n' "$V" > "$REC"
}
write_record

make_registry
out=$(run images prune --backend kubernetes --dry-run)
check "dry run: the old version's tag would go" has "aidc/mcp:v1.9.10" "$out"
check "...one a pod uses is kept, saying why" has "keep    aidc/mcp:v1.9.9 (a workload in the cluster uses it)" "$out"
check "...and the other images of that version: a control server starts sessions of its own" has "keep    aidc/dev:v1.9.9 (the cluster runs parts of v1.9.9, which start others of it)" "$out"
check "...a newer version's is kept (an older CLI must not remove it)" has "keep    aidc/mcp:v9.0.0 (newer than this aidc" "$out"
check "...two untagged builds counted (not the kept images' parts, nor one the registry already deleted)" has "would remove 1 tag(s) and 2 untagged build(s)" "$out"
check "...nothing removed" test -d "$R/tags/v1.9.10"
check "...nothing collected" hasnt gc "$(cat "$K_LOG")"

out=$(run images prune --backend kubernetes)
check "the old version's tag is removed" test ! -e "$R/tags/v1.9.10"
check "...and its build" test ! -e "$R/revisions/sha256/$O1"
check "an untagged build nothing lists is removed" test ! -e "$R/revisions/sha256/$X1"
check "this version's tag stays" test -f "$R/tags/$V/current/link"
check "...with its index" test -d "$R/revisions/sha256/$I1"
check "...and the platform manifests its index lists" test -d "$R/revisions/sha256/$C1"
check "..." test -d "$R/revisions/sha256/$C2"
check "the tag a pod uses stays, with what it lists" test -d "$R/revisions/sha256/$UC"
check "another image of this version is untouched" test -d "$K_REG/docker/registry/v2/repositories/aidc/squid/_manifests/revisions/sha256/$S1"
check "the registry collects" has gc "$(cat "$K_LOG")"
check "...and is restarted after" has "rollout restart deployment registry" "$(cat "$K_LOG")"
check "it says what it did" has "removed 1 tag(s) and 2 untagged build(s)" "$out"
check "...and the newer version's" test -d "$R/revisions/sha256/$N1"
check "this machine's record drops the removed image on this cluster" hasnt "https://lab:6443 aidc/mcp:v1.9.10" "$(cat "$REC")"
check "...keeps this version's" has "https://lab:6443 aidc/mcp:${V} sha256:b" "$(cat "$REC")"
check "...and another cluster's lines" has "https://other:6443 aidc/mcp:v1.9.10 sha256:c" "$(cat "$REC")"

out=$(run images prune --backend kubernetes)
check "with nothing left to remove it says so" has "nothing to remove" "$out"
check "...and still collects" has gc "$(cat "$K_LOG")"
check "...and restarts the registry (a re-run finishes a failed prune)" has "rollout restart deployment registry" "$(cat "$K_LOG")"
check "...exit 0" has "exit=0" "$out"
check "...leaving the record alone" has "https://lab:6443 aidc/mcp:${V} sha256:b" "$(cat "$REC")"

# A kept image missing a part afterwards (found 2026-12-04: a platform manifest of beta.14's squid
# and broker gone after a prune, the cluster unable to pull them): said, with the build that
# mends it, and the prune fails.
make_registry; write_record
B="$K_REG/docker/registry/v2/blobs/sha256"
rm -rf -- "${B:?}/${C2:0:2}/${C2}"
out=$(run images prune --backend kubernetes)
check "a kept image missing a part afterwards: it says which, and that the cluster cannot pull it" \
    has "after the prune, these kept images are missing parts in the registry: mcp; the cluster cannot pull them" "$out"
check "...with the build that mends it" has "mend: aidc k8s build --force --only mcp" "$out"
check "...and fails" has "exit=1" "$out"
check "...naming what is missing" has "aidc/mcp at sha256:${I1}: missing in the registry: ${C2:0:12}" "$out"
check "...after it trimmed this machine's record and said what it removed (a re-run could not)" \
    hasnt "https://lab:6443 aidc/mcp:v1.9.10" "$(cat "$REC")"
check "..." has "removed 1 tag(s)" "$out"
make_registry; write_record
rm -f -- "$K_REG/docker/registry/v2/repositories/aidc/mcp/_manifests/revisions/sha256/${C1}/link"
out=$(run images prune --backend kubernetes)
check "a part whose link in the repository is gone counts as missing too (the registry will not serve it)" \
    has "missing parts in the registry: mcp" "$out"
# An image manifest (not an index) is checked by its config and layers' files.
make_registry; write_record
B="$K_REG/docker/registry/v2/blobs/sha256"
L1=$(h 11) L2=$(h 12) CF=$(h 13)
mkdir -p "$B/${L1:0:2}/$L1" "$B/${CF:0:2}/$CF"; printf 'layer' > "$B/${L1:0:2}/$L1/data"; printf '{}' > "$B/${CF:0:2}/$CF/data"
printf '{"config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"},{"digest":"sha256:%s"}]}' "$CF" "$L1" "$L2" > "$B/${S1:0:2}/$S1/data"
out=$(run images prune --backend kubernetes)
check "an image manifest whose layer is gone: the image is missing a part" has "aidc/squid at sha256:${S1}: missing in the registry: ${L2:0:12}" "$out"
check "...and only that one" hasnt "aidc/mcp at" "$out"
mkdir -p "$B/${L2:0:2}/$L2"; printf 'layer' > "$B/${L2:0:2}/$L2/data"
out=$(run images prune --backend kubernetes)
check "...with every layer and its config there: whole" hasnt "missing" "$out"
check "...exit 0" has "exit=0" "$out"
# A check that cannot run (the registry pod does not answer) is said as such, never as a broken image.
make_registry; write_record
out=$(K_EXEC_CHECK_FAIL=1 run images prune --backend kubernetes)
check "a check that could not run: said so, and how to look" has "could not check that these kept images are whole: dev mcp squid" "$out"
check "...never as missing parts, with no rebuild advised" hasnt "mend:" "$out"
check "...and the prune fails" has "exit=1" "$out"

make_registry; write_record
out=$(K_GC_FAIL=1 run images prune --backend kubernetes)
check "a failed collection fails the prune" has "exit=1" "$out"
check "...saying to run it again before the next build" has "run \`aidc images prune --backend kubernetes\` again before the next build" "$out"
check "...and the registry is not restarted half way" hasnt "rollout restart" "$(cat "$K_LOG")"
out=$(run images prune --backend kubernetes)
check "running it again finishes: it collects" has gc "$(cat "$K_LOG")"
check "...and restarts the registry" has "rollout restart deployment registry" "$(cat "$K_LOG")"

make_registry
out=$(K_PODS_FAIL=1 run images prune --backend kubernetes)
check "when it cannot tell whether a build runs, it refuses" has "could not ask aidc-system whether an image build is running" "$out"
check "...nothing removed" test -d "$R/tags/v1.9.10"

make_registry
out=$(K_INUSE_FAIL=1 run images prune --backend kubernetes)
check "when it cannot read what the cluster uses, it refuses" has "could not read which images the cluster's workloads use" "$out"
check "...nothing removed" test -d "$R/tags/v1.9.10"

out=$(K_ROLLOUT_FAIL=1 run images prune --backend kubernetes)
check "a registry that will not restart fails the prune" has "exit=1" "$out"
check "...saying how to restart it before the next build" has "could not restart the registry in aidc-system after collecting; restart it before the next build" "$out"

{ printf 'backend: kubernetes\n'; cat "$HOME/.config/aidc/config.yaml"; } > "$SCRATCH/cfg" && mv "$SCRATCH/cfg" "$HOME/.config/aidc/config.yaml"
out=$(run images prune --dry-run)
check "the config's backend: kubernetes picks the cluster with no flag" has "from the registry in aidc-system" "$out"

make_registry
out=$(K_BUILDER=1 run images prune --backend kubernetes)
check "refused while a build runs" has "an image build is running" "$out"
check "...nothing removed" test -d "$R/tags/v1.9.10"
check "...exit 1" has "exit=1" "$out"


echo "== from a cluster user's kubeconfig (no rights in aidc-system)"
out=$(K_CAN=no run images prune)
check "a cluster user's prune is not an error" has "exit=0" "$out"
check "...it says the registry is the admin's, and that nothing was removed" has "the cluster's registry is its admin's to prune" "$out"
check "...never that there is no registry" hasnt "no registry in" "$out"
check "...and nothing in the system namespace is touched" hasnt "app=registry" "$(cat "$K_LOG")"

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
