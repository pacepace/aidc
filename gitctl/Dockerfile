# aidc git container (aidc/gitctl): the one place a Kubernetes user's work leaves the cluster.
#
# One per user, in the user's namespace (docs/design-12-kubernetes.md, "Git"). It holds the
# user's GitHub login, which the user adds themselves by attaching to its tmux (gitctl login);
# the admin never handles it. Sessions cannot push; this container does.
#
# Same Ubuntu base as the dev image, so git behaves the same on both sides of the shared working
# copies, and one base image is cached on the node instead of two.
FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# git for the pushes (HTTPS only: gitctl pins core.sshCommand off, so no ssh client is installed),
# tmux for the user's terminal, tini to reap what tmux leaves.
# curl only for the downloads below and Claude Code's own updates. sudo is how gitctl switches
# to the users that hold the login; jq reads Claude Code's hook input and gh's JSON; inotify-tools
# wakes the request holder when a request arrives (git-requests watch).
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        git \
        tmux \
        tini \
        curl \
        ca-certificates \
        less \
        vim-tiny \
        procps \
        sudo \
        jq \
        inotify-tools \
    && rm -rf /var/lib/apt/lists/*

# GitHub's gh CLI, pinned and checksum-verified: it holds the user's GitHub token, so the build
# never takes whatever was published last. The version is older than the 14-day cooldown
# (REL-09) when pinned; bump deliberately, with both checksums from the release's
# gh_<version>_checksums.txt.
ARG GH_VERSION=2.103.3
ARG GH_SHA256_AMD64=4c806978ffce1cec70853302a56d70ac6da4f19bae7adca4e1a8ab00633dd91d
ARG GH_SHA256_ARM64=ee32df2323c8847f5fac6cb6b4b69ca75828e9329a8f22f677021f7b3306ce63
RUN ARCH="$(dpkg --print-architecture)" \
    && case "$ARCH" in \
           amd64) SUM="$GH_SHA256_AMD64" ;; \
           arm64) SUM="$GH_SHA256_ARM64" ;; \
           *) echo "no pinned gh checksum for $ARCH" >&2; exit 1 ;; \
       esac \
    && curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${ARCH}.tar.gz" \
        -o /tmp/gh.tar.gz \
    && echo "${SUM}  /tmp/gh.tar.gz" | sha256sum -c - \
    && tar -C /tmp -xzf /tmp/gh.tar.gz \
    && install -m 0755 "/tmp/gh_${GH_VERSION}_linux_${ARCH}/bin/gh" /usr/local/bin/gh \
    && rm -rf /tmp/gh.tar.gz "/tmp/gh_${GH_VERSION}_linux_${ARCH}" \
    && gh --version

# The git user, uid 2000, its own primary group (2000) and a member of the session group
# (1000). Its own primary group, not 1000, so what it keeps in its own home is not the
# sessions'; the working copies it shares with sessions get group 1000 from their setgid
# folders. Ubuntu's default `ubuntu` user holds 1000 and goes first.
RUN userdel -r ubuntu 2>/dev/null || true \
    && groupadd -g 1000 session \
    && groupadd -g 2000 git \
    && useradd -m -u 2000 -g 2000 -G session -s /bin/bash git

# The hard rules in code (docs/design-12-kubernetes.md, "Git", K8S-24), and the GitHub login
# out of the agent's reach. Three users:
#   git     (2000) the agent and the user's terminal; runs ordinary git as itself and holds no
#                  credential, so nothing it runs can reach GitHub;
#   gitrun  (2002) runs git for gitctl's fetch and push, only in its own private bare copies
#                  (/var/lib/gitctl/gitrun, the git-run claim, its alone), never in a working
#                  copy; commits reach it and leave it as bundles; holds no secret; its home is
#                  root's;
#   gitcred (2001) runs gh and git's credential helper; the only user that can read the
#                  GitHub login, in its home on the git-cred claim (/var/lib/gitctl/gitcred).
# git reaches the other two only through gitctl (gitctl/sudoers), a set of fixed verbs that
# build their own command lines. /opt/aidc/bin, first on PATH, holds gitctl and gh: the same
# stand-in as a session's (gh-standin.sh), which hands a push, pull request or merge to the
# request holder (gitreq, below) as a request.
RUN groupadd -g 2001 gitcred \
    && useradd -M -u 2001 -g 2001 -d /var/lib/gitctl/gitcred -s /usr/sbin/nologin gitcred \
    && groupadd -g 2002 gitrun \
    && useradd -M -u 2002 -g 2002 -d /home/gitrun -s /usr/sbin/nologin gitrun \
    && install -d -o root -g root -m 0755 /home/gitrun /var/lib/gitctl \
    && install -d -o gitcred -g gitcred -m 0711 /var/lib/gitctl/gitcred \
    && install -d -o gitrun -g gitrun -m 0700 /var/lib/gitctl/gitrun
# On the Docker backend only (gitctl refuses it elsewhere): gitwc (1000, the sessions' uid and
# the user's own on their machine) runs the agent's gitctl verbs that write a working copy
# (fetch's import, tidy), because there the working copies are the user's own and are not made
# group-writable for the agent. Its home holds only the bundles of those verbs. The request
# folder's mount point is the agent's, setgid in the session group, so a new aidc-git-requests
# volume starts that way.
RUN useradd -M -u 1000 -g 1000 -d /home/gitwc -s /usr/sbin/nologin gitwc \
    && install -d -o gitwc -g session -m 0700 /home/gitwc
# gitreq (2003) holds the sessions' requests and decides them (git-requests.sh, owner ruling
# 2026-11-26): the request folder, the session modes and the decisions are its, and gitctl runs
# the verbs that change GitHub only for it. The agent (git) reaches it only through the sudo rule
# naming the verbs that read requests; approvals come from outside the container (the user's
# aidc, or the MCP server, exec as gitreq). In the session group, as the request folder's
# requests/ and results/ are. Its home holds only its bundles. The request folder's mount point
# is its, setgid in the session group, so a new aidc-git-requests volume starts that way.
RUN groupadd -g 2003 gitreq \
    && useradd -M -u 2003 -g 2003 -G session -d /var/lib/gitctl/gitreq -s /usr/sbin/nologin gitreq \
    && install -d -o gitreq -g gitreq -m 0700 /var/lib/gitctl/gitreq \
    && install -d -o root -g root -m 0755 /var/aidc /etc/aidc \
    && install -d -o gitreq -g session -m 2755 /var/aidc/git-requests
# gh-standin.sh and transcript-mirror.sh are the sessions' own (.devcontainer/), and
# claude-state.sh the CLI's own writer of Claude's first-launch keys (scripts/lib/, which
# git-claude.sh sources), put beside this Dockerfile by the staged build context
# (aidc_build_context, scripts/lib/common.sh).
COPY gitctl-rules.sh gitctl.sh gitctl-run.sh gitctl-cred.sh gitctl-agent.sh git-read.sh git-requests.sh gh-standin.sh cred-helper.sh claude-hook.sh \
     git-claude.sh git-notify.sh transcript-mirror.sh claude-state.sh claude-refresh.sh /opt/aidc/lib/gitctl/
COPY gitconfig /etc/gitconfig
COPY sudoers /etc/sudoers.d/aidc-gitctl
# The git agent's Claude Code: its managed settings (the hook, its permissions) and its one set
# of instructions, the managed CLAUDE.md, always loaded, root's, which nothing inside changes.
# No skills (owner, 2026-11-24): the instructions are this one file.
COPY managed-settings.json /etc/claude-code/managed-settings.json
COPY CLAUDE.md /etc/claude-code/CLAUDE.md
RUN chown -R root:root /opt/aidc /etc/claude-code /etc/gitconfig /etc/sudoers.d/aidc-gitctl \
    && chmod 0755 /opt/aidc /opt/aidc/lib /opt/aidc/lib/gitctl /etc/claude-code \
    && chmod 0644 /opt/aidc/lib/gitctl/gitctl-rules.sh /opt/aidc/lib/gitctl/transcript-mirror.sh /etc/gitconfig /etc/claude-code/managed-settings.json \
                  /etc/claude-code/CLAUDE.md \
    && chmod 0755 /opt/aidc/lib/gitctl/gitctl.sh /opt/aidc/lib/gitctl/git-read.sh /opt/aidc/lib/gitctl/git-requests.sh /opt/aidc/lib/gitctl/gh-standin.sh \
                  /opt/aidc/lib/gitctl/cred-helper.sh /opt/aidc/lib/gitctl/claude-hook.sh \
                  /opt/aidc/lib/gitctl/git-claude.sh /opt/aidc/lib/gitctl/git-notify.sh \
                  /opt/aidc/lib/gitctl/claude-refresh.sh \
    && chmod 0644 /opt/aidc/lib/gitctl/gitctl-run.sh /opt/aidc/lib/gitctl/gitctl-cred.sh /opt/aidc/lib/gitctl/gitctl-agent.sh \
                  /opt/aidc/lib/gitctl/claude-state.sh \
    && chmod 0440 /etc/sudoers.d/aidc-gitctl \
    && visudo -c -f /etc/sudoers.d/aidc-gitctl \
    && install -d -m 0755 /opt/aidc/bin \
    && ln -s /opt/aidc/lib/gitctl/gitctl.sh /opt/aidc/bin/gitctl \
    && ln -s /opt/aidc/lib/gitctl/gh-standin.sh /opt/aidc/bin/gh \
    && ln -s /opt/aidc/lib/gitctl/git-requests.sh /opt/aidc/bin/git-requests \
    && ln -s /opt/aidc/lib/gitctl/git-claude.sh /opt/aidc/bin/git-claude \
    && printf '%s\n' 'case ":$PATH:" in *:/opt/aidc/bin:*) ;; *) PATH="/opt/aidc/bin:$PATH" ;; esac' \
        > /etc/profile.d/aidc-gitctl.sh \
    # ~/.profile puts ~/.local/bin first; /opt/aidc/bin goes before it.
    && printf '\n%s\n' 'PATH="/opt/aidc/bin:$PATH"' >> /home/git/.profile

COPY gitctl-main.sh /usr/local/bin/gitctl-main.sh
# The git agent's Claude Code hooks (MCP-46/47, the managed settings: SessionStart, Stop,
# Notification, UserPromptSubmit), the sessions' own writer: the dev image's
# .devcontainer/hook-event.sh, which aidc_build_context (scripts/lib/common.sh) puts beside this
# Dockerfile in the staged build context, so there is one writer. Run as the agent (in tmux
# window main:claude, the window it writes events for), it writes
# each event into the mirror aidc's MCP server reads for the session git
# (/var/aidc/transcript-out/hook-events, which aidc git start mounts on Docker); with no mirror
# mounted (Kubernetes, until the per-user server reads the git pod's transcripts) it writes
# nothing and never holds Claude up.
COPY hook-event.sh /usr/local/bin/aidc-hook-event
# The sessions' own rate-limit reporter (.devcontainer/claude-usage.sh, staged the same way): in
# a cluster the agent's StopFailure rate_limit hook tells the user's Claude account broker.
COPY claude-usage.sh /usr/local/bin/aidc-claude-usage
RUN chmod 0755 /usr/local/bin/gitctl-main.sh /usr/local/bin/aidc-hook-event /usr/local/bin/aidc-claude-usage

# Claude Code, installed as the dev image installs it: Anthropic's native installer, as the
# user, so it lands under ~/.local and can update itself. The home is a volume in the cluster
# (it keeps the user's secrets); the Deployment seeds a new one from this image's /home/git.
# CLAUDE_CODE_REFRESH only busts the layer cache (`aidc k8s build --force` passes a fresh one).
ARG CLAUDE_CODE_REFRESH=0
ENV PATH="/opt/aidc/bin:/home/git/.local/bin:${PATH}"
# The git agent continues its conversation (git-claude.sh) under whichever account the broker
# gives it; Claude Code would stop it when that account changes and wait for a typed answer.
ENV CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1
USER git
WORKDIR /home/git
RUN echo "claude-code refresh: ${CLAUDE_CODE_REFRESH}" \
    && curl -fsSL https://claude.ai/install.sh | bash \
    && /home/git/.local/bin/claude --version \
    # The version check writes first-run state; ship the home without it.
    && rm -rf /home/git/.claude.json /home/git/.claude/backups /home/git/.claude/sessions \
              /home/git/.claude/downloads

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/gitctl-main.sh"]
