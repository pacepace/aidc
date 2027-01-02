#!/usr/bin/env bash
# Unit tests for the MCP server's faces on Docker (TRS-19): `aidc mcp start` serves local, mesh
# or both by the config's mcp.faces, passes the mesh face's settings to the server and mounts
# its identity key read-only, refuses a mesh face it cannot start before anything changes, and
# `aidc mcp status` says what the server says of itself (its faces, the mesh face's state, its
# failed audit publishes). The settings readers themselves: scripts/lib/config.sh.
#
# docker is a PATH stub that records every call; kubectl is the refusing stub. HOME holds the
# config. Scratch lives under tests/scratch/ INSIDE the repo (gitignored).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/mcp-faces-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home/.config/aidc"

assert_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
        *) echo "  FAIL: $desc (no '$needle' in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
    esac
}
assert_not_has() {
    local desc="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) echo "  FAIL: $desc ('$needle' present in:"; printf '%s\n' "$hay" | tail -15 | sed 's/^/      /'
           echo "    )"; FAIL=$((FAIL + 1)) ;;
        *) echo "  PASS: $desc"; PASS=$((PASS + 1)) ;;
    esac
}

# docker stub: each call's argv on one line of $D_LOG, its arguments one per line in $D_ARGS
# (for `run`); `ps` names the container when $D_RUNNING=1; `exec ... sh -c` is the server's
# /status through jq (with $D_STATUS_FAIL=1 the real script runs, its curl failing as curl does:
# exit 22, nothing on stdout); `image inspect` finds the image.
cat > "$SCRATCH/bin/docker" <<'STUB_MCP_FACES_x52'
#!/bin/sh
printf '%s\n' "$*" >> "$D_LOG"
case "$1" in
    info) exit 0 ;;
    ps) [ "${D_RUNNING:-}" = 1 ] && case "$*" in *"{{.Status}}"*) echo "aidc-mcp Up 1 second" ;; *) echo "aidc-mcp" ;; esac
        exit 0 ;;
    image) exit 0 ;;
    run) shift; for a in "$@"; do printf '%s\n' "$a"; done > "$D_ARGS"; echo "cid"; exit 0 ;;
    inspect) case "$*" in *aidc.mcp-settings*) printf '%s\n' "${D_LABEL:-}" ;; *.Config.Env*) printf '%s\n' "${D_ENV:-}" ;; esac; exit 0 ;;
    exec) if [ "${D_STATUS_FAIL:-}" = 1 ]; then shift 2; PATH="$D_FAILING_CURL:$PATH" exec "$@"; fi
        printf '  faces:       mesh\n  mesh:        registered (pod 0000000d-0000-4000-8000-00000000000d)\n  mesh audit:  0 failed publish(es) since the server started\n'
        exit 0 ;;
esac
exit 0
STUB_MCP_FACES_x52
chmod +x "$SCRATCH/bin/docker"
printf '#!/bin/sh\nexit 0\n' > "$SCRATCH/bin/sleep"; chmod +x "$SCRATCH/bin/sleep"
# a curl that fails as a server that does not answer makes it fail: no output, exit 22
mkdir -p "$SCRATCH/failing-curl"
printf '#!/bin/sh\necho "curl: (22) The requested URL returned error: 404" >&2\nexit 22\n' \
    > "$SCRATCH/failing-curl/curl"
chmod +x "$SCRATCH/failing-curl/curl"

export HOME="$SCRATCH/home" D_LOG="$SCRATCH/docker.log" D_ARGS="$SCRATCH/run-args" \
    D_FAILING_CURL="$SCRATCH/failing-curl" \
    XDG_STATE_HOME="$SCRATCH/home/.local/state"
# docker and kubectl first on PATH are stubs, or the test refuses to run.
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"

KEY="$SCRATCH/home/.config/aidc/mesh-key.pem"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
printf -- '-----BEGIN PRIVATE KEY-----\nKEYx52\n-----END PRIVATE KEY-----\n' > "$KEY"
CFG="$HOME/.config/aidc/config.yaml"
write_config() {
    cat > "$CFG" <<CFG_MCP_FACES_x52
connection: local
mcp:
  bind_address: 127.0.0.1
  port: 7878
${1:-}
CFG_MCP_FACES_x52
}
run() { : > "$D_LOG"; : > "$D_ARGS"; ("$AIDC_ROOT/scripts/aidc" mcp "$@" 2>&1 </dev/null); echo "exit=$?"; }

echo "=== local alone, the default ==="
write_config ""
out=$(run start)
assert_has "it starts, local alone" "faces: local" "$out"
args=$(cat "$D_ARGS")
assert_has "the server is told its faces" "AIDC_MCP_FACES=local" "$args"
assert_not_has "...and nothing of a mesh" "AIDC_MCP_MESH_" "$args"
assert_not_has "...nor a key mounted" "/aidc-mesh" "$args"

echo "=== both faces from one server ==="
write_config "  faces: both
  mesh_nats_url: nats://nats.mesh.test:4222
  mesh_namespace: meshns
  mesh_pod_id: 0000000d-0000-4000-8000-00000000000d
  mesh_issuer: the-hub
  mesh_key_file: ~/.config/aidc/mesh-key.pem
  mesh_jwks_root_key: ROOTx52"
out=$(run start)
assert_has "it says where it joins the mesh" "faces: both -- on the mesh at nats://nats.mesh.test:4222 as tool pod 0000000d-0000-4000-8000-00000000000d" "$out"
args=$(cat "$D_ARGS")
for want in AIDC_MCP_FACES=both AIDC_MCP_MESH_NATS_URL=nats://nats.mesh.test:4222 \
        AIDC_MCP_MESH_NAMESPACE=meshns AIDC_MCP_MESH_POD_ID=0000000d-0000-4000-8000-00000000000d AIDC_MCP_MESH_ISSUER=the-hub \
        AIDC_MCP_MESH_KEY_FILE=/aidc-mesh/identity-key.pem \
        THREETEARS_HUB_JWKS_ROOT_PUBLIC_KEY=ROOTx52; do
    assert_has "the server's environment has ${want%%=*}" "$want" "$args"
done
assert_has "the key file (~ expanded) is mounted read-only where the server reads it" \
    "${KEY}:/aidc-mesh/identity-key.pem:ro" "$args"
assert_not_has "the key's contents are on no command line" "KEYx52" "$(cat "$D_LOG")"

echo "=== a mesh face that cannot start is refused before anything changes ==="
write_config "  faces: mesh
  mesh_nats_url: http://nats.mesh.test:4222
  mesh_key_file: ${SCRATCH}/none.pem"
out=$(run start)
assert_has "a URL that is not NATS's" "mcp.mesh_nats_url http://nats.mesh.test:4222: expected nats://" "$out"
assert_has "no pod id" "mcp.mesh_pod_id is not set" "$out"
assert_has "no issuer" "mcp.mesh_issuer is not set" "$out"
assert_has "a key file that cannot be read" "none.pem: this server's Ed25519 identity key (PKCS#8 PEM) cannot be read" "$out"
assert_not_has "...and no server is started" "run" "$(cut -d' ' -f1 "$D_LOG")"
write_config "  faces: mesh
  mesh_nats_url: nats://nats.mesh.test:4222
  mesh_pod_id: Pod-7"
out=$(run start)
assert_has "a pod id that is not a lower-case hyphenated uuid (the server would refuse it at start)" \
    "mcp.mesh_pod_id is not a uuid in lower case with hyphens: Pod-7" "$out"
assert_not_has "...and no server is started" "run" "$(cut -d' ' -f1 "$D_LOG")"
write_config "  faces: api"
out=$(run start)
assert_has "a face the server does not have" "mcp.faces api: expected local, mesh or both" "$out"
assert_not_has "...no server is started" "run" "$(cut -d' ' -f1 "$D_LOG")"

echo "=== the state store on Postgres: its DSN as a file the server reads ==="
DSN_FILE="$SCRATCH/home/.config/aidc/state-l3-url"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
printf 'postgresql://aidc:PGx52@db.test/aidc\n' > "$DSN_FILE"
write_config "  state_l3_url_file: ~/.config/aidc/state-l3-url"
out=$(run start)
args=$(cat "$D_ARGS")
assert_has "the server is told where the DSN is" "AIDC_MCP_STATE_L3_URL_FILE=/aidc-state-l3/url" "$args"
assert_has "...mounted read-only" "${DSN_FILE}:/aidc-state-l3/url:ro" "$args"
assert_not_has "the DSN's password is on no command line" "PGx52" "$(cat "$D_LOG")"
assert_not_has "...and never printed" "PGx52" "$out"
# prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
printf 'mysql://aidc:PGx52@db.test/aidc\n' > "$DSN_FILE"
out=$(run start)
assert_has "a DSN that is not Postgres's is refused, naming the setting" \
    "cannot keep the state on Postgres: mcp.state_l3_url_file" "$out"
assert_not_has "...not as a faces problem" "cannot serve mcp.faces" "$out"
assert_not_has "...no server is started" "run" "$(cut -d' ' -f1 "$D_LOG")"
assert_not_has "...and the DSN is never printed" "PGx52" "$out"

echo "=== status says what the server says of itself ==="
write_config ""
out=$(D_RUNNING=1 run status)
assert_has "its faces" "faces:       mesh" "$out"
assert_has "the mesh face's state" "mesh:        registered (pod 0000000d-0000-4000-8000-00000000000d)" "$out"
assert_has "its failed audit publishes" "mesh audit:  0 failed publish(es)" "$out"
assert_has "...read in its own container, with its own token" "exec aidc-mcp sh -c said=\$(curl" "$(cat "$D_LOG")"
out=$(D_RUNNING=1 D_STATUS_FAIL=1 run status)
assert_has "a server that does not answer is said so (its curl fails, the real script runs)" \
    "the server did not answer /status" "$out"

echo "=== aidc upgrade mcp: the old server is replaced, and the new one must answer ==="
write_config ""
out=$(D_RUNNING=1 AIDC_MCP_RECREATE=1 run start)
assert_has "a running server is replaced" "rm -f aidc-mcp" "$(cat "$D_LOG")"
assert_has "...and the new one answers: done" "exit=0" "$out"
out=$(D_RUNNING=1 D_STATUS_FAIL=1 AIDC_MCP_READY_TRIES=3 AIDC_MCP_RECREATE=1 run start)
assert_has "one that never answers is a failure, saying where to look" "the new aidc-mcp does not answer; see: aidc mcp logs" "$out"
assert_has "...exit 1" "exit=1" "$out"

echo "=== a running server and the settings as they are now ==="
write_config "  allowed_sessions: [demo, demo@mac]
  otel_endpoint: http://collector.test:4317
  metrics: true"
out=$(run start)
args=$(cat "$D_ARGS")
for want in "AIDC_MCP_ALLOWED_SESSIONS=demo, demo@mac" AIDC_MCP_OTEL_ENDPOINT=http://collector.test:4317 AIDC_MCP_METRICS=true; do
    assert_has "the server is given ${want%%=*}" "$want" "$args"
done
assert_has "...and the limit is said" "sessions: only demo, demo@mac" "$out"
label=$(sed -n 's/^aidc.mcp-settings=//p' "$D_ARGS")
held="AIDC_MCP_ALLOWED_SESSIONS=demo,demo@mac"
out=$(D_RUNNING=1 D_LABEL="$label" D_ENV="$held" run start)
assert_has "nothing changed: the running one is left alone" "already running" "$out"
assert_not_has "...not removed" "rm -f" "$(cat "$D_LOG")"
assert_not_has "...status has nothing to say of it" "changed since it started" "$(D_RUNNING=1 D_LABEL="$label" D_ENV="$held" run status)"
sed -i.bak 's/metrics: true/metrics: false/' "$CFG"
assert_has "a setting changed: status says so, and what to type" "settings:    changed since it started: aidc mcp start puts them in place" "$(D_RUNNING=1 D_LABEL="$label" D_ENV="$held" run status)"
out=$(D_RUNNING=1 D_LABEL="$label" D_ENV="$held" run start)
assert_has "...and start puts it in place" "it is replaced" "$out"
assert_has "...with a new container" "rm -f aidc-mcp" "$(cat "$D_LOG")"
assert_has "...which has it" "AIDC_MCP_METRICS=false" "$(cat "$D_ARGS")"
write_config ""
out=$(D_RUNNING=1 D_LABEL="$label" D_ENV="$held" run start)
assert_has "a start that would lift the limit on sessions is refused" "the running server serves only these sessions: demo,demo@mac" "$out"
assert_has "...saying how to keep it, or lift it" "aidc mcp stop, then start" "$out"
assert_not_has "...the running one is left alone" "rm -f" "$(cat "$D_LOG")"
for bad in "allowed_sessions: a;b|a list of session names" "otel_endpoint: collector:4317|http:// or https://" "metrics: maybe|true or false"; do
    write_config "  ${bad%%|*}"
    out=$(run start)
    assert_has "refused: ${bad%%|*}" "${bad#*|}" "$out"
    assert_not_has "...no server is started" "run" "$(cut -d' ' -f1 "$D_LOG")"
done

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
