# aidc dev container base image.
#
# Pinning policy (CTR-01): the base image is tag-pinned to an LTS major
# (ubuntu:26.04, codename "resolute"). Tag-pinning satisfies CTR-01;
# digest-pinning is a P2 future hardening we have NOT adopted for v1 -- it keeps
# maintenance simple. Add Renovate later if we want a holdback window before tag
# bumps land.
#
# 26.04 over the previous 24.04 pin: it carries materially newer versions of the
# apt-sourced tooling we depend on (pip 25.1 vs 24.0, pipx 1.8 vs 1.4,
# docker-buildx 0.30 vs 0.23), which is the whole point of this image. Note that
# 26.04 still ships a default `ubuntu` user at UID 1000, so the userdel dance
# further down remains necessary.
FROM ubuntu:26.04

# Avoid prompts from apt during image build.
ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# Minimal base toolchain plus docker.io (provides the inner Docker daemon
# for DinD — DKR-01). docker.io is Ubuntu's packaged Docker; using it
# instead of Docker's upstream repo keeps the Dockerfile simple. iptables
# is required by dockerd for its NAT/bridge rules.
#
# Explicitly NOT installed (anti-patterns):
#   - gh (GitHub CLI) -- GIT-03 forbids it. /usr/local/bin/gh is aidc's stand-in
#     (gh-standin.sh, below): no login, no network of its own; on the Kubernetes backend it
#     hands pull requests to the user's git container as request files.
#   - openssh-client / sshpass -- no SSH outbound from container
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        tmux \
        git \
        curl \
        ca-certificates \
        gnupg \
        vim \
        less \
        jq \
        ripgrep \
        tree \
        procps \
        sudo \
        bash \
        locales \
        docker.io \
        docker-compose-v2 \
        docker-buildx \
        iptables \
        uidmap \
        fuse-overlayfs \
        tini \
    && rm -rf /var/lib/apt/lists/*

# ---- Supply-chain cooldown (REL-09) -----------------------------------------
# No package manager here takes a version published in the last 14 days. Most
# malicious releases (a hijacked maintainer account, a typosquat) are found and
# pulled within days; waiting two weeks lets that happen first. Each tool's own
# setting, as a SYSTEM default, so it covers this build AND everything installed
# inside a session (pip install, uv add, npm install), while a project's own config
# can still set its own. One command that needs something newer overrides it:
#   uv:  --exclude-newer false        pip: --uploaded-prior-to <now, ISO 8601>
#   npm: --min-release-age=0
# Not covered, on purpose: Claude Code (kept current), the Go/Rust/CPython
# toolchains (straight from their makers), and apt packages (holding back distro
# security updates does more harm than good).
# npm's global config file lives under its prefix, which vscode moves into its home
# below; NPM_CONFIG_GLOBALCONFIG pins it to /etc/npmrc for every user. It chooses
# the file only; its settings keep global precedence (below project and user).
ENV NPM_CONFIG_GLOBALCONFIG=/etc/npmrc
RUN mkdir -p /etc/uv \
    && printf 'exclude-newer = "14 days"\n' > /etc/uv/uv.toml \
    && printf '[global]\nuploaded-prior-to = P14D\n' > /etc/pip.conf \
    && printf 'min-release-age=14\n' > /etc/npmrc \
    && chmod 0644 /etc/uv/uv.toml /etc/pip.conf /etc/npmrc

# Node + npm (for JS-based tooling that profiles may need).
# Uses NodeSource's distribution so we get the current ACTIVE LTS (24.x, the
# "Krypton" line) on Ubuntu without waiting for Ubuntu's package to lag.
#
# Why 24 and not 20/22: Node 20 bundles npm 10.x and Node 22 bundles npm 10.9.x
# -- both below the npm 11.10+ floor this image guarantees. Node 24 ships npm
# 11.17+, and we then move to npm@latest (12.x) on top; npm 12 requires
# node ^22.22 || ^24.15 || >=26, which 24.x satisfies. The `npm_major` check
# below is a build-time tripwire: if a future NodeSource/npm combination ever
# lands us back under 11, the image fails to build instead of shipping quietly.
#
# Note: Claude Code is NOT installed here. We use Anthropic's native installer
# instead (further down, as the vscode user). The native installer puts claude
# under the user's home (~/.local/share/claude/), which is the same place a
# regular host install of Claude Code lives -- and crucially, claude can
# auto-update itself because it owns its own install dir. The previous
# `npm install -g @anthropic-ai/claude-code` approach put claude under
# /usr/lib/node_modules/ (root-owned), making in-session auto-update fail
# with EACCES -- "Auto-update failed - Try claude doctor or npm i -g ...".
RUN curl -fsSL https://deb.nodesource.com/setup_24.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/* \
    && npm config set update-notifier false \
    && npm install -g npm@latest \
    && node --version \
    && npm --version \
    && npm_major="$(npm --version | cut -d. -f1)" \
    && if [ "$npm_major" -lt 11 ]; then \
           echo "FATAL: npm $(npm --version) is below the npm 11.10+ floor" >&2; exit 1; \
       fi

# ---- Python ecosystem -------------------------------------------------------
# Includes everything aidc users need to run tests: pyenv (version mgmt),
# uv (Astral, modern), poetry and pipenv (as uv tools), pipx, plus:
#   - build deps for pyenv to compile any Python version
#   - native libs for common wheel builds (psycopg2, lxml, Pillow, python-ldap)
#   - postgresql-client (psql + pg_dump for tests that need to verify DB state)
# Explicitly NOT included: mysql/mariadb anything. Use postgres.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        python3-pip python3-venv python3-dev pipx \
        build-essential pkg-config cmake \
        libssl-dev libbz2-dev libreadline-dev libsqlite3-dev libffi-dev \
        liblzma-dev zlib1g-dev libncurses-dev tk-dev xz-utils \
        libpq-dev postgresql-client \
        libxml2-dev libxslt1-dev \
        libjpeg-dev libpng-dev libtiff-dev libwebp-dev \
        libldap2-dev libsasl2-dev \
    && rm -rf /var/lib/apt/lists/*

# Everything installed below belongs to uid 1000, `vscode`, which is made further down. Each step gives
# away what it installed: done once at the end, it copies every file into the image a second time.
#
# pyenv: system-wide install at /usr/local/pyenv. PATH+init wiring via
# /etc/profile.d so it's picked up by every shell (bash, sh) for every user.
ENV PYENV_ROOT=/usr/local/pyenv
ENV PATH="${PYENV_ROOT}/shims:${PYENV_ROOT}/bin:${PATH}"
RUN git clone --depth=1 https://github.com/pyenv/pyenv.git "${PYENV_ROOT}" \
    && git clone --depth=1 https://github.com/pyenv/pyenv-virtualenv.git "${PYENV_ROOT}/plugins/pyenv-virtualenv" \
    && chown -R 1000:1000 "${PYENV_ROOT}" \
    && cat > /etc/profile.d/pyenv.sh <<'EOF'
export PYENV_ROOT=/usr/local/pyenv
export PATH="${PYENV_ROOT}/shims:${PYENV_ROOT}/bin:${PATH}"
if command -v pyenv >/dev/null 2>&1; then
    eval "$(pyenv init -)"
    eval "$(pyenv virtualenv-init -)" 2>/dev/null || true
fi
EOF

# Pre-install the most recent Python minors via pyenv so the common cases start
# instantly. Projects requesting any other version are handled by the entrypoint
# (it reads .python-version and `pyenv install --skip-existing` if needed).
#
# Cross-session persistence: /usr/local/pyenv/versions/ is mounted as a shared
# named volume by compose. On first ever session, Docker copies the image's
# baked versions into the empty volume; from then on the volume is the source
# of truth and ALL installed versions (including ones added on-demand at runtime)
# persist across aidc kill + create.
#
# How many to bake is the single biggest cost in this image: each one is a full
# CPython source build, and the image is already >5GB. It was 3; it is now 2.
# The third bought little -- because of the shared volume above, "instant start"
# only ever applies to the FIRST session on a machine, and a project asking for
# an unbaked version compiles it once and then keeps it forever. Meanwhile every
# CI rebuild on a cold cache paid for all three, which is what exhausted the
# runner's disk on the v0.6.0 smoke run.
#
# Tune with `--build-arg PYTHON_BAKE_COUNT=N` (3 restores the old behavior, 1 is
# the cheapest useful image) rather than editing the pipeline below.
ARG PYTHON_BAKE_COUNT=2
# Discover the N most recent Python minor versions pyenv knows about (skipping
# `t` free-threaded variants), then bake the latest patch of each. When pyenv
# learns about 3.15 / 3.16 / etc., a rebuild auto-picks them up — no Dockerfile
# edit required. The shared aidc-pyenv-versions volume lets the same logic
# install older versions on-demand when projects ask via .python-version.
RUN LATEST_MINORS=$(pyenv install --list \
            | grep -E '^ +3\.[0-9]+\.[0-9]+$' \
            | sed 's/^ *//' \
            | awk -F. '{print $1"."$2}' \
            | sort -uV \
            | tail -"${PYTHON_BAKE_COUNT}") \
    && for minor in $LATEST_MINORS; do \
        ver=$(pyenv install --list | awk -v m="$minor" '$0 ~ "^ +"m"\\.[0-9]+$" {v=$1} END {print v}'); \
        echo "==> baking Python $ver (latest $minor)" && pyenv install -s "$ver"; \
    done \
    && LATEST=$(pyenv versions --bare | grep -v 't$' | sort -V | tail -1) \
    && pyenv global "$LATEST" \
    && python --version \
    && echo "pyenv versions:" && pyenv versions --bare \
    && chown -R 1000:1000 "${PYENV_ROOT}"

# uv: download the Astral installer to a system location so vscode user
# inherits it without per-user setup.
RUN curl -fsSL https://astral.sh/uv/install.sh \
    | env UV_INSTALL_DIR=/usr/local/bin INSTALLER_NO_MODIFY_PATH=1 sh \
    && uv --version

# poetry and pipenv: uv tools in a system location, so they are on everyone's PATH
# and were resolved under the cooldown above. Built against Ubuntu's own Python,
# which ships in the image: the pyenv versions live on a volume shared across
# sessions that can hold a different patch release, which would strand a tool built
# against the image's copy; and a uv-downloaded Python would land in root's home,
# where vscode cannot run it.
RUN for tool in poetry pipenv; do \
        UV_TOOL_DIR=/opt/uv-tools UV_TOOL_BIN_DIR=/usr/local/bin \
            uv tool install --python /usr/bin/python3 "$tool" || exit 1; \
    done \
    && poetry config virtualenvs.in-project true \
    && poetry --version \
    && pipenv --version \
    && chown -R 1000:1000 /opt/uv-tools

# The cooldown only binds a pip that knows `uploaded-prior-to` (pip 25.3+); an older
# pip ignores the setting WITHOUT A WORD (measured: pip 25.1 downloads the newest
# version under a config key it does not know). Ubuntu's python3-pip is 25.1, so it
# is upgraded here, and the build then fails unless every interpreter's pip, and the
# pip its venvs would seed (ensurepip), know the option. Floor: pip 25.3. Not
# covered: a venv seeded from Ubuntu's /usr/bin/python3 (its ensurepip wheel stays
# 25.1) until `pip install -U pip` inside it; the README says so.
# --ignore-installed: apt's pip has no RECORD file, so pip cannot uninstall it; the new
# one lands in /usr/local/lib/python3.*/dist-packages, which Debian puts first on
# sys.path, and shadows it.
RUN export PYTHONDONTWRITEBYTECODE=1 \
    && /usr/bin/python3 -m pip install --break-system-packages --ignore-installed --quiet 'pip>=25.3' \
    && for py in /usr/bin/python3 /usr/local/pyenv/versions/*/bin/python; do \
        "$py" -m pip install --help | grep -q -- --uploaded-prior-to \
            || { echo "FATAL: $py has a pip that ignores the 14-day cooldown ($("$py" -m pip --version))" >&2; exit 1; }; \
        case "$py" in /usr/local/pyenv/*) \
            ver=$("$py" -m ensurepip --version | awk '{ print $2 }'); \
            printf '25.3\n%s\n' "$ver" | sort -V -C \
                || { echo "FATAL: venvs from $py would seed pip $ver, which ignores the cooldown" >&2; exit 1; } ;; \
        esac; \
    done

# ---- Go ---------------------------------------------------------------------
# NOT `apt-get install golang-go`. On the old 24.04 base that package was Go
# 1.22 -- outside upstream's support window (Go patches only the two most recent
# majors), which is what prompted this switch. On 26.04 it is a much healthier
# 1.26, so the gap is small TODAY; the reason to keep the tarball is that a
# distro package is frozen for the life of the release, so it drifts back out of
# support as 1.27/1.28 ship while this pin auto-tracks. Resolving "latest stable"
# from go.dev at build time means a rebuild picks up new Go releases with no
# Dockerfile edit -- same spirit as the pyenv block above.
#
# Unlike the apt package (which lands in /usr/bin, always on PATH), the tarball
# installs to /usr/local/go, so PATH is wired two ways: ENV for non-login shells
# and docker exec, /etc/profile.d for login shells (tmux panes) that reset PATH.
ENV PATH="/usr/local/go/bin:${PATH}"
RUN GO_VERSION="$(curl -fsSL 'https://go.dev/VERSION?m=text' | head -1)" \
    && ARCH="$(dpkg --print-architecture)" \
    && curl -fsSL "https://go.dev/dl/${GO_VERSION}.linux-${ARCH}.tar.gz" -o /tmp/go.tar.gz \
    && tar -C /usr/local -xzf /tmp/go.tar.gz \
    && rm /tmp/go.tar.gz \
    && printf 'export PATH="/usr/local/go/bin:${PATH}"\n' > /etc/profile.d/go.sh \
    && chmod 0644 /etc/profile.d/go.sh \
    && go version

# ---- Rust -------------------------------------------------------------------
# rustup-managed, stable channel, system-wide so vscode picks it up.
#
# The /etc/profile.d entry is NOT redundant with the ENV above. entrypoint.sh
# drops privileges with `exec sudo -E -u vscode`, and sudo replaces PATH with
# its own `secure_path` -- which strips /usr/local/cargo/bin. Anything that
# survives that has to be re-exported by /etc/profile.d when the login shell
# starts, which is how pyenv and go already do it. Without this file, `rustc`
# and `cargo` are simply missing from every tmux pane in a real aidc session
# (the image ENV only covers `docker exec`, which bypasses the entrypoint).
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo
ENV PATH="${CARGO_HOME}/bin:${PATH}"
RUN curl -fsSL https://sh.rustup.rs \
    | sh -s -- -y --default-toolchain stable --profile minimal --no-modify-path \
    && chmod -R a+rX "${RUSTUP_HOME}" "${CARGO_HOME}" \
    && chown -R 1000:1000 "${RUSTUP_HOME}" "${CARGO_HOME}" \
    && printf 'export RUSTUP_HOME=/usr/local/rustup\nexport CARGO_HOME=/usr/local/cargo\nexport PATH="/usr/local/cargo/bin:${PATH}"\n' \
        > /etc/profile.d/cargo.sh \
    && chmod 0644 /etc/profile.d/cargo.sh \
    && rustc --version \
    && cargo --version

# ---- Browser runtime for Playwright -----------------------------------------
# The system libraries and fonts Chromium needs, so a session can run browser
# checks without sudo. Exactly what `npx playwright install-deps chromium` installs
# on this Ubuntu (Playwright 1.63's ubuntu26.04 list: its `tools`, then `chromium`).
# Without them `npx playwright install chromium` downloads the browser but launch
# fails with "Host system is missing dependencies to run browsers". The browser
# itself is NOT baked: it stays a per-project download (`npx playwright install
# chromium`, cached in ~/.cache/ms-playwright), so it matches each project's
# Playwright version. Firefox and WebKit need more; install-deps them in-session.
# Placed after the toolchains so a change here does not rebuild the baked Pythons.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        xvfb fonts-noto-color-emoji fonts-unifont libfontconfig1 libfreetype6 \
        xfonts-cyrillic xfonts-scalable fonts-liberation fonts-ipafont-gothic \
        fonts-wqy-zenhei fonts-tlwg-loma-otf fonts-freefont-ttf \
        libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 \
        libcairo2 libcups2t64 libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 \
        libnspr4 libnss3 libpango-1.0-0 libx11-6 libxcb1 libxcomposite1 \
        libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2 \
    && rm -rf /var/lib/apt/lists/*

# Claude wrapper. Dispatches on env vars set by compose from aidc config:
#   AIDC_CLAUDE_MODE    permission mode. Default `yolo` (--dangerously-skip-permissions).
#                       `safe` is an alias for the native `default` mode; the rest map
#                       to `--permission-mode`: default, acceptEdits, auto,
#                       bypassPermissions, dontAsk, plan.
#   AIDC_CLAUDE_RESUME  true (default) -> --continue (resume previous convo)
#                       false          -> start fresh every time
#   AIDC_CLAUDE_CONVERSATION  <id>:<bytes>: the conversation to resume at the first start
#                       (aidc create --conversation), before the rule above applies
# Per-session memory is bind-mounted from the host, so --continue picks up
# wherever the previous container left off. Only passed when conversation
# transcripts exist for the current directory — avoids a hard error on first run.
#
# Human-in-the-loop tools are denied because an aidc session is driven by an
# external orchestrator that pastes text into the tmux pane (no human at the
# terminal). AskUserQuestion renders a keyboard-navigated widget paste+Enter can't
# answer, and a turn that stops on it never reaches end_turn — the session
# deadlocks, unseen by the orchestrator; it is denied in EVERY mode. The plan-mode
# tools (EnterPlanMode / ExitPlanMode) are denied too — with no human to approve a
# plan the agent would otherwise strand read-only — EXCEPT when the session's mode
# IS `plan`, which is built on them (its approve prompt is answered by the orchestrator
# over the existing session_send loop, like any other turn). The deny removes the
# tools from the model's context (holds even under --dangerously-skip-permissions).
# The transcript watcher's interactive-block detection remains as a safety net.
RUN cat > /usr/local/bin/aidc-claude <<'EOF' \
 && chmod 0755 /usr/local/bin/aidc-claude
#!/usr/bin/env bash
# aidc-claude: wraps `claude` with the session's configured flags.
mode="${AIDC_CLAUDE_MODE:-yolo}"
args=()
# Human-in-the-loop deny (see image comment). AskUserQuestion is denied in every
# mode; the plan-mode tools are denied in every mode EXCEPT `plan`, which needs
# them. --disallowedTools is variadic and repeating it appends; a mode/permission
# flag is ALWAYS appended below right after the deny, so the variadic is terminated
# and — with "$@" exec'd before args — never swallows a user prompt. (A literal
# "--" in the wrapper args would end option parsing; no aidc caller passes one —
# bare interactive / headless `--print <prompt>`.)
args+=(--disallowedTools AskUserQuestion)
if [ "$mode" != "plan" ]; then
    args+=(--disallowedTools ExitPlanMode --disallowedTools EnterPlanMode)
fi
# Permission mode. `yolo` keeps the strong --dangerously-skip-permissions flag;
# `safe` aliases the native `default` mode; the rest pass straight to
# --permission-mode (claude validates the value against its own choices).
case "$mode" in
    yolo)          args+=(--dangerously-skip-permissions) ;;
    safe|default)  args+=(--permission-mode default) ;;
    acceptEdits|auto|bypassPermissions|dontAsk|plan)
                   args+=(--permission-mode "$mode") ;;
    *)
        printf 'aidc-claude: unknown AIDC_CLAUDE_MODE=%s (expected yolo|safe|default|acceptEdits|auto|bypassPermissions|dontAsk|plan)\n' \
            "$mode" >&2
        exit 2
        ;;
esac
# A headless run (--print / -p: session_invoke, session_invoke_async) is a fresh
# Claude, never a resume: with --continue it would load the resident agent's whole
# conversation and could act on its work (the orchestrator, 2026-10-22).
resume="${AIDC_CLAUDE_RESUME:-true}" headless=false
for arg in "$@"; do
    case "$arg" in --print|-p) resume=false headless=true ;; esac
done
if [ "$headless" = false ]; then
    # The plugins the session's and the repo's settings enable, before Claude reads them.
    . /usr/local/bin/aidc-claude-plugins.sh
    aidc_install_enabled_plugins "${HOME}/.local/bin/claude" "${CLAUDE_CONFIG_DIR:-${HOME}/.claude}" "$(pwd)"
fi
if [ "$resume" = "true" ]; then
    # A transcript holding a message, not just a transcript: see
    # aidc_has_resumable_conversation.
    . /usr/local/bin/aidc-claude-state-install.sh
    proj="${HOME}/.claude/projects/$(aidc_claude_project_name "$(pwd)")"
    named="" refused=false
    if [ -n "${AIDC_CLAUDE_CONVERSATION:-}" ]; then
        # The conversation `aidc create --conversation` named, on the session's first start.
        named=$(aidc_take_named_conversation "$proj" "${CLAUDE_CONFIG_DIR:-${HOME}/.claude}" \
            "$AIDC_CLAUDE_CONVERSATION" /usr/local/bin/aidc-claude-lease) || refused=true
    fi
    if [ -n "$named" ]; then
        args+=(--resume "$named")
    elif [ "$refused" = true ]; then
        : # said to the user: a new conversation starts, not another old one
    elif [ "${AIDC_BACKEND:-}" = kubernetes ]; then
        # The history folder is the user's disk's, shared by their sessions: only this
        # session's own newest conversation is resumed, by id (see
        # aidc_own_resumable_conversation); a new session starts a new one.
        own=$(aidc_own_resumable_conversation "$proj" "${AIDC_TRANSCRIPT_OUT:-/var/aidc/transcript-out}/own-transcripts")
        # The history is synced with the user's machines too: one may hold that conversation now
        # (its lease, aidc-claude-lease), and it is not resumed here then.
        if [ -n "$own" ] && holder=$(/usr/local/bin/aidc-claude-lease free-id "$proj" "$own"); then
            args+=(--resume "$own")
        elif [ -n "$own" ]; then
            echo "aidc: your last conversation here is open on ${holder}; starting a new one" >&2
        fi
    elif aidc_has_resumable_conversation "$proj"; then
        args+=(--continue)
    fi
fi
# Messages (aidc messages): the messaging client's hooks and tools, when a service is set or this session has joined.
# They are there before it joins, so that it can while it runs. A headless run is never the agent.
if [ "$headless" = false ] && [ -d /opt/aidc/messaging/plugin/3tears ] \
        && { [ -n "${AIDC_MESSAGES:-}" ] || [ -e "${HOME}/.3tears-agent-messaging/folders.json" ]; }; then
    args+=(--plugin-dir /opt/aidc/messaging/plugin/3tears)
fi
exec "${HOME}/.local/bin/claude" "$@" "${args[@]}"
EOF

# Create the unprivileged `vscode` user. Originally provided by the
# common-utils Dev Container Feature, but features only apply via the
# devcontainer CLI — under our `aidc create` (plain docker compose) path
# they don't run. Bake the user into the image so behavior is identical
# regardless of how the container is launched.
#
# Ubuntu 24.04 ships with a default `ubuntu` user at UID 1000. We delete
# it first to free UID 1000 for vscode (matches the Linux default first-
# user UID, which keeps host/container ownership semantics clean).
#
# Adds vscode to the docker group so it can talk to the inner DinD socket
# without sudo.
#
# The last line fails the build when a step above left something in root's hands.
RUN { userdel -r ubuntu 2>/dev/null || true; } \
    && groupadd -g 1000 vscode \
    && useradd -m -u 1000 -g 1000 -s /bin/bash vscode \
    && echo 'vscode ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/vscode \
    && chmod 0440 /etc/sudoers.d/vscode \
    && usermod -aG docker vscode \
    && mkdir -p /home/vscode/.claude \
    && chown -R vscode:vscode /home/vscode \
    && left=$(find /usr/local/pyenv /usr/local/rustup /usr/local/cargo /opt/uv-tools ! -user vscode -print -quit) \
    && { [ -z "$left" ] || { echo "FATAL: $left is not vscode's: the step that installed it must chown it" >&2; exit 1; }; }

# User-owned npm global prefix. Without this, `npm install -g <anything>` as the
# `vscode` user targets root-owned /usr/lib/node_modules and dies with EACCES --
# the exact trap that broke Claude Code auto-update and got the npm-global
# install removed from post-create.sh. Anything a project installs globally now
# lands in vscode's own home instead.
#
# PATH is set via ENV (not just profile.d) because aidc drives the container
# with `docker exec`, which gets a non-login shell that never sources
# /etc/profile.d. That does put a vscode-writable dir on root's PATH too;
# irrelevant here, since vscode already holds NOPASSWD:ALL sudo above -- there
# is no privilege boundary between the two accounts to protect.
ENV PATH="/home/vscode/.npm-global/bin:${PATH}"
RUN mkdir -p /home/vscode/.npm-global \
    && chown -R vscode:vscode /home/vscode/.npm-global \
    && printf 'export PATH="${HOME}/.npm-global/bin:${PATH}"\n' > /etc/profile.d/npm-global.sh \
    && chmod 0644 /etc/profile.d/npm-global.sh \
    && su vscode -c 'npm config set prefix "${HOME}/.npm-global"'

# Claude Code via Anthropic's native installer.
# Runs AS the vscode user so the install lands at /home/vscode/.local/share/claude/
# with everything vscode-owned. The binary symlink lands at /home/vscode/.local/bin/claude
# which is on vscode's PATH by default (Ubuntu default). Auto-update works because the
# install dir is user-owned -- no EACCES against /usr/lib/node_modules/ like the prior
# npm-global approach.
#
# The bake provides the floor version; auto-update within the running session moves
# forward from there (mirroring what a host install does).
#
# CLAUDE_CODE_REFRESH exists only to bust Docker's layer cache. Without it a
# rebuild reuses this layer and ships whatever version was fetched the first
# time the layer was built. `aidc rebuild` passes a fresh value every run so the
# bake always picks up the current release; everything above stays cached.
ARG CLAUDE_CODE_REFRESH=0
# The container owns its Claude config directory (see cmd-create.sh
# "Authentication"): credentials, .claude.json and session state live under
# CLAUDE_CONFIG_DIR on the dev-home volume, never bridged from the host. Set in
# the image, not only in compose, so every way of running claude here -- the
# tmux window, `docker exec`, the VS Code devcontainer path -- agrees on it.
ENV CLAUDE_CONFIG_DIR=/home/vscode/.claude
# The account broker changes the account under a running session (docs/design-12-kubernetes.md,
# "Switching accounts mid-work"). Claude Code stops a conversation that goes on under another
# account than it began with and waits for a typed answer, which a session working on its own
# never gets: the turn a subagent's result starts is refused. This turns that stop off.
ENV CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1
USER vscode
RUN echo "claude-code refresh: ${CLAUDE_CODE_REFRESH}" \
    && curl -fsSL https://claude.ai/install.sh | bash \
    && /home/vscode/.local/bin/claude --version \
    # The version check above writes first-run state (a .claude.json, its
    # backup, sessions/). Ship the config dir EMPTY: a session's first start
    # installs the seeded .claude.json, and a stale image-time backup would
    # otherwise greet every new session with "configuration file not found".
    && rm -rf /home/vscode/.claude.json /home/vscode/.claude/.claude.json \
              /home/vscode/.claude/backups /home/vscode/.claude/sessions \
              /home/vscode/.claude/downloads
USER root

# System-level git hooks directory (GIT-05). The pre-push hook lives here
# and is activated by `git config --system core.hooksPath /etc/git-hooks`
# at IMAGE BUILD TIME so the policy applies whether the container is started
# via `aidc create` (plain docker compose) OR via VS Code Dev Containers.
# (Originally this lived in post-create.sh — but post-create is a Dev
# Container lifecycle hook that doesn't run for the compose-driven path.)
RUN mkdir -p /etc/git-hooks
COPY pre-push-hook.sh /etc/git-hooks/pre-push
COPY repo-hook.sh /etc/git-hooks/repo-hook
COPY install-git-hooks.sh /usr/local/share/aidc/install-git-hooks.sh
RUN chmod 0755 /etc/git-hooks/pre-push /etc/git-hooks/repo-hook \
    && chown root:root /etc/git-hooks/pre-push /etc/git-hooks/repo-hook \
    && sh /usr/local/share/aidc/install-git-hooks.sh /etc/git-hooks \
    && git config --system core.hooksPath /etc/git-hooks \
    && git config --system --add safe.directory '*'

# The workspace repo is bind-mounted from the host, so inside the container it is
# owned by the host's uid, not `vscode`. Modern git then refuses every command
# with "detected dubious ownership" — breaking `git status` / commit / the
# pre-push policy hook. Trust all directories at the system level: the container
# is single-purpose and isolated, so git's cross-user-ownership guard adds no
# security here (it protects multi-user hosts), and without it the intended
# git-asymmetry (local works, push blocked) can't function at all.

# Helper scripts. Copied here, executed by postCreateCommand and by the
# tmux entrypoint. The `vscode` user is created by the common-utils
# Dev Container Feature, not here.
COPY post-create.sh        /usr/local/bin/aidc-post-create.sh
COPY tmux-start.sh         /usr/local/bin/aidc-tmux-start.sh
COPY entrypoint.sh         /usr/local/bin/aidc-entrypoint.sh
COPY user-main.sh          /usr/local/bin/aidc-user-main.sh
COPY transcript-mirror.sh  /usr/local/bin/aidc-transcript-mirror.sh
COPY hook-event.sh        /usr/local/bin/aidc-hook-event
COPY managed-settings.sh  /usr/local/bin/aidc-managed-settings.sh
COPY claude-usage.sh      /usr/local/bin/aidc-claude-usage
COPY claude-lease.sh      /usr/local/bin/aidc-claude-lease
COPY claude-state-install.sh /usr/local/bin/aidc-claude-state-install.sh
COPY claude-plugins.sh    /usr/local/bin/aidc-claude-plugins.sh
COPY dockerd-start.sh      /usr/local/bin/aidc-dockerd-start.sh
COPY gh-standin.sh         /usr/local/bin/gh
# Before Docker's own CLI (/usr/bin/docker) on the PATH: gives image builds the proxy settings.
COPY docker-standin.sh     /usr/local/bin/docker
COPY git-remote-aidc.sh    /usr/local/bin/git-remote-aidc
COPY git-credential-aidc.sh /usr/local/bin/git-credential-aidc
# What a session's Claude is told at start about where it runs (how git reaches GitHub here):
# the managed instructions, root's, always loaded, beside the managed settings.
COPY session-CLAUDE.md     /etc/claude-code/CLAUDE.md
# git push to GitHub goes to git-remote-aidc, which explains how to push from a session and
# pushes nothing (without it git asks GitHub first and fails for a login, before the hook).
RUN git config --system --add url.aidc::https://github.com/.pushInsteadOf https://github.com/ \
    && git config --system --add url.aidc::https://github.com/.pushInsteadOf git@github.com: \
    && git config --system --add url.aidc::https://github.com/.pushInsteadOf ssh://git@github.com/
# A fetch GitHub wants a login for (a private repository) goes on to fail, since a session holds
# none, but first git-credential-aidc says what to do instead. Public fetches never ask.
RUN git config --system --add credential.https://github.com.helper /usr/local/bin/git-credential-aidc
RUN chmod 0755 /usr/local/bin/gh /usr/local/bin/docker /usr/local/bin/git-remote-aidc /usr/local/bin/git-credential-aidc \
                /usr/local/bin/aidc-post-create.sh \
                /usr/local/bin/aidc-tmux-start.sh \
                /usr/local/bin/aidc-entrypoint.sh \
                /usr/local/bin/aidc-user-main.sh \
                /usr/local/bin/aidc-transcript-mirror.sh \
                /usr/local/bin/aidc-claude-state-install.sh \
                /usr/local/bin/aidc-claude-plugins.sh \
                /usr/local/bin/aidc-hook-event \
                /usr/local/bin/aidc-managed-settings.sh \
                /usr/local/bin/aidc-claude-usage \
                /usr/local/bin/aidc-claude-lease \
                /usr/local/bin/aidc-dockerd-start.sh

# The messaging client (docs/guide/messages.md), at the one commit messaging.txt names, with its hooks and tools as a
# folder aidc-claude gives Claude. It is there in every session and runs in none until a messaging service is set. Its
# Python is its own: it needs 3.14, and the pyenv versions live on a shared volume. Compiled here, as the session's user
# cannot write beside it and every start would compile it again.
COPY messaging.txt /opt/aidc/messaging/messaging.txt
RUN UV_PYTHON_INSTALL_DIR=/opt/aidc/messaging/python UV_TOOL_DIR=/opt/aidc/messaging/tools UV_TOOL_BIN_DIR=/usr/local/bin \
        uv tool install --no-cache --compile-bytecode --managed-python --python 3.14 \
            "$(grep -v '^#' /opt/aidc/messaging/messaging.txt)" \
    && THREETEARS_AGENT_MESSAGING_HOME=/opt/aidc/messaging 3tears-agent-messaging install --write-only \
    && chmod -R a+rX /opt/aidc/messaging \
    && su vscode -c '3tears-agent-messaging --version'

# testament (K8S-25), when the user's config names its repo: aidc builds its newest release
# into a wheel on the user's machine (scripts/lib/testament.sh) and puts it in testament/ of
# this build's context; the folder is empty otherwise, and the image has no testament. Installed
# like poetry above (a uv tool on Ubuntu's Python, on everyone's PATH); the wheel stays in
# /opt/aidc/testament for a project that wants testament's pytest plugin in its own venv. An
# install that fails leaves the image without it and says so: testament is optional while it is
# private, and never fails a build. `aidc upgrade` puts a newer release in a running session.
COPY testament/ /opt/aidc/testament/
RUN set -u; \
    w=$(find /opt/aidc/testament -maxdepth 1 -name 'testament-*.whl' | head -n1); \
    if [ -z "$w" ]; then echo "testament: not in this image (not configured, or not fetched)"; \
    elif UV_TOOL_DIR=/opt/uv-tools UV_TOOL_BIN_DIR=/usr/local/bin \
            uv tool install --python /usr/bin/python3 "$w" && testament --version; then chown -R 1000:1000 /opt/uv-tools; \
    else echo "testament: ${w##*/} did not install; the image goes on without it"; fi; \
    chmod -R a+rX /opt/aidc/testament

# tini is PID 1 — it reaps zombies (which a plain shell as PID 1 wouldn't)
# and properly forwards SIGTERM/SIGINT through.
#
# entrypoint.sh starts dockerd + writes gitconfig + handles per-repo Python
# install (all as root), then drops privileges and `exec $@`. The CMD below
# is the default when nothing else is passed (`docker run` with no command,
# or VS Code without overrideCommand). aidc's compose template overrides
# CMD with its own tmux+tail invocation; VS Code with overrideCommand:true
# overrides with its keep-alive loop. Either way the entrypoint just runs it.
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/usr/local/bin/aidc-entrypoint.sh"]
CMD ["/usr/local/bin/aidc-user-main.sh"]
