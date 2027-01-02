# shellcheck shell=bash
# The messages part of the Docker smoke (docs/guide/messages.md). Sourced by tests/smoke/run.sh, which defines
# assert, SESSION, SCRATCH, AUDIT_DIR_OVERRIDE and AIDC.
#
#   sm_part <address>   this machine's own address, where the service listens for the run: what the session's proxy
#                       and this machine both reach. A session calls an address through its proxy, and not directly
#                       (step 5b of run.sh)
#   sm_cleanup          removes what sm_part made, also after it stopped half way
#
# Which service is used, and who is signed in to it, is a setting of the person's. So every aidc here has a HOME of
# its own under $SCRATCH, with a copy of config.yaml, and the person's is not read or written. Its Claude is past the
# first-run screens and has no login (on a machine with an account broker it gets one): a message lands either way,
# since Claude Code takes it in before it asks the model.

SM_IMAGE="${AIDC_SMOKE_MESSAGES_IMAGE:-threetears-agent-messaging:latest}"
SM_SESSION="${SESSION}-msgs"
SM_NET="${SESSION}-messages"     # and the start of its containers' names: -db, -nats, -service
SM_HOME="$SCRATCH/messages-home"
SM_REPO="$SCRATCH/messages-repo"
SM_MADE=""

sm_aidc() {
    env -u XDG_STATE_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME -u XDG_DATA_HOME HOME="$SM_HOME" \
        DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" UV_CACHE_DIR="${UV_CACHE_DIR:-$HOME/.cache/uv}" \
        "$AIDC" "$@"
}
# sm_has <text> <aidc args...>: the command's output contains <text>.
# shellcheck disable=SC2329  # called in assert's commands
sm_has() { local want="$1" out; shift; out=$(sm_aidc "$@" 2>&1 </dev/null) || true; case "$out" in *"$want"*) return 0 ;; esac; return 1; }

# sm_until <seconds> <command...>: whether it works within that time.
sm_until() {
    local until=$(($(date +%s) + $1)); shift
    while ! "$@" >/dev/null 2>&1; do [ "$(date +%s)" -lt "$until" ] || return 1; sleep 1; done
}

# sm_start <address>: a database, NATS and the service, which is at SM_URL then.
sm_start() {
    local env="$SCRATCH/messages.env" password secret port=$((27000 + RANDOM % 1000))
    password=$(od -An -N16 -tx1 /dev/urandom | tr -cd '0-9a-f'); secret=$(od -An -N32 -tx1 /dev/urandom | tr -cd '0-9a-f')
    SM_URL="http://$1:${port}"
    (umask 077; cat > "$env" <<EOF_ENV
POSTGRES_PASSWORD=${password}
DATABASE_URL=postgresql://postgres:${password}@${SM_NET}-db:5432/postgres
TOKEN_SECRET=${secret}
THREETEARS_NATS_URL=nats://${SM_NET}-nats:4222
THREETEARS_NATS_SUBJECT_NAMESPACE=smoke
THREETEARS_AGENT_MESSAGING_PUBLIC_URL=${SM_URL}
THREETEARS_AGENT_MESSAGING_DATABASE_REF=env://DATABASE_URL
THREETEARS_AGENT_MESSAGING_TOKEN_SECRET_REF=env://TOKEN_SECRET
EOF_ENV
    )
    SM_MADE=1
    docker network create "$SM_NET" >/dev/null || return 1
    docker run -d --name "${SM_NET}-db" --network "$SM_NET" --env-file "$env" postgres:16-alpine >/dev/null || return 1
    docker run -d --name "${SM_NET}-nats" --network "$SM_NET" nats:2-alpine -js >/dev/null || return 1
    # Over TCP: while it makes its database, Postgres answers on its socket only.
    sm_until 60 docker exec "${SM_NET}-db" pg_isready -q -h 127.0.0.1 -U postgres || return 1
    # Its tables, and a customer with one person, "smoke": it says it is ready once it has one.
    docker run --rm --network "$SM_NET" --env-file "$env" "$SM_IMAGE" python -m threetears.agent.messaging.service migrate >/dev/null || return 1
    docker run --rm --network "$SM_NET" --env-file "$env" "$SM_IMAGE" python -m threetears.agent.messaging.service add-customer \
        00000000-0000-7000-8000-000000000001 --administrator 00000000-0000-7000-8000-000000000002=smoke >/dev/null || return 1
    docker run -d --name "${SM_NET}-service" --network "$SM_NET" --env-file "$env" -p "$1:${port}:8080" "$SM_IMAGE" >/dev/null || return 1
    sm_until 60 curl -fsS --noproxy '*' "${SM_URL}/healthz/ready"
}

sm_part() {
    if ! docker image inspect "$SM_IMAGE" >/dev/null 2>&1; then
        echo "  SKIP: no image ${SM_IMAGE} here (AIDC_SMOKE_MESSAGES_IMAGE names the messaging service's)"; return 0
    fi
    if [ -z "$1" ]; then echo "  SKIP: no host IPv4 address found (ip route get)"; return 0; fi
    if ! command -v uv >/dev/null 2>&1; then echo "  SKIP: uv is not on PATH, and messages need it"; return 0; fi
    mkdir -p "$SM_HOME/.config/aidc" "$SM_REPO/.aidc"
    [ ! -f "$HOME/.config/aidc/config.yaml" ] || cp "$HOME/.config/aidc/config.yaml" "$SM_HOME/.config/aidc/"
    printf 'audit_dir: %s\n' "$AUDIT_DIR_OVERRIDE" > "$SM_REPO/.aidc/config.yaml"
    jq -n --arg repo "$SM_REPO" '{hasCompletedOnboarding: true, projects: {($repo): {hasTrustDialogAccepted: true}}}' > "$SM_HOME/.claude.json"
    # A session runs in bypass mode, and Claude asks once whether you accept that: its tools start only after the answer.
    mkdir -p "$SM_HOME/.claude"; echo '{"skipDangerousModePermissionPrompt": true}' > "$SM_HOME/.claude/settings.json"
    git -C "$SM_REPO" init -q; chmod -R a+rwX "$SM_REPO"
    assert "a messaging service runs, with a database and NATS of its own" "sm_start '$1' 2>'$SCRATCH/messages-service.out'"
    # The rest needs it: one failure with its reason, and not one for each step.
    if ! curl -fsS --noproxy '*' "${SM_URL}/healthz/ready" >/dev/null 2>&1; then
        { tail -n 5 "$SCRATCH/messages-service.out"; docker logs --tail 5 "${SM_NET}-service"; } 2>&1 | sed 's/^/        /'
        return 0
    fi
    assert "aidc takes its address" "sm_aidc messages service '$SM_URL' --allow-http"
    # The code goes over a pipe, as it does for a person: it is in no command line.
    assert "this machine signs in with a one-time code" "docker exec '${SM_NET}-service' python -m threetears.agent.messaging.service person-code smoke 2>/dev/null | sm_aidc login messages"
    sm_aidc create "$SM_SESSION" --repo "$SM_REPO" --trust-repo-config </dev/null > "$SCRATCH/messages-create.out" 2>&1 || true
    assert "aidc create makes the session an agent of its person" \
        "grep -qF 'messages: ${SM_SESSION} is smoke/${SM_SESSION}' '$SCRATCH/messages-create.out'"
    assert "the person's key is not in the session" \
        "docker exec 'aidc-${SM_SESSION}-dev' sh -c '! find /home /etc /run /var /tmp -path \"*/person/key.pem\" 2>/dev/null | grep -q .'"
    assert "the service's address is not reached past the session's proxy" \
        "! docker exec 'aidc-${SM_SESSION}-dev' curl -fsS --noproxy '*' --max-time 5 '${SM_URL}/healthz/ready'"
    # Its Claude starts with the session, and its hooks and tools are ready a few seconds later.
    sm_until 90 sm_has "${SM_SESSION}: " messages || true
    assert "a message lands in it" "sm_aidc messages check '$SM_SESSION' </dev/null"
    assert "aidc kill ends it" "sm_aidc kill '$SM_SESSION' </dev/null && ! docker ps -a --format '{{.Names}}' | grep -q '^aidc-${SM_SESSION}-'"
}

# shellcheck disable=SC2329  # called by run.sh's trap
sm_cleanup() {
    [ -n "$SM_MADE" ] || return 0
    sm_aidc kill "$SM_SESSION" </dev/null >/dev/null 2>&1 || true
    docker rm -f -v "${SM_NET}-service" "${SM_NET}-nats" "${SM_NET}-db" >/dev/null 2>&1 || true
    docker network rm "$SM_NET" >/dev/null 2>&1 || true
}
