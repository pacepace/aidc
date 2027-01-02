# Claude logins and accounts

## Claude auth — the container logs in on its own

Each session owns its Claude config directory: `CLAUDE_CONFIG_DIR=/home/vscode/.claude`, on the session's `dev-home` volume, the same layout Anthropic's reference devcontainer uses. Credentials, `.claude.json` and session state live there. Nothing auth-related is bind-mounted from the host.

**Why not share the host's login?** Claude Code replaces `.credentials.json` and `.claude.json` by writing a new file and renaming it into place, on every refresh and every `/login`. Many Claude processes on one host coexist because they share the same *directory*: a write lock serialises refreshes and each process re-reads the file when it changes. A single-file bind mount breaks both halves. After the host's first refresh the container is left holding the old inode ([anthropics/claude-code#18443](https://github.com/anthropics/claude-code/issues/18443)), and the container's own writes fail because you cannot rename over a mount point. That is what made in-container logins expire after a few hours and account switches not stick. Sharing the whole `~/.claude` *directory* would keep the renames working, but it hands the sandboxed container every project's memory and history, and `~/.claude.json` sits at the home root outside any directory that could be shared, so the container gets its own.

**Three ways in. All are supported; pick per host.** With a Claude account broker running (way 3) new sessions use it; without one, way 1 or 2.

**1. Log in inside the session (default).** The first launch of a new session shows Claude's login prompt:

```bash
aidc attach my-feature
# window 0: /login  → open the URL, paste the code back
```

That claude.ai session belongs to the container. It refreshes itself on the volume, survives `aidc restart` and `aidc upgrade`, and is discarded by `aidc kill`. Because it is a full login, **Remote Control works**, and the account can differ from the host's: run `/login` again inside the session to switch, for example when one account hits its session limit. The MCP tools (`session_invoke`, `session_send`) use the same login. Nothing you do inside touches the host's own login.

**2. Long-lived token (no login step).** `claude setup-token` mints a one-year token; aidc injects it into every new session as `CLAUDE_CODE_OAUTH_TOKEN`:

```bash
aidc claude-token setup       # one-time: walks you through generating + storing the token
aidc claude-token show        # confirms a token is stored (last-6 chars + mtime)
aidc claude-token clear       # removes it; new sessions log in inside instead
```

Trade-offs: running `claude setup-token` invalidates the host's current login once (`/login` on the host afterwards); the token is **inference-only**, so **Remote Control does not work** in sessions that use it, and `/login` inside such a session is ignored while the token is set; rotate yearly by re-running setup. Billing stays on your subscription. Existing sessions keep whatever they were created with; `aidc kill` + `aidc create` moves one onto the other path.

**3. Your Claude accounts, logged in once.** Log in once and every new session starts logged in. Add a second account and sessions move to it when the first runs low.

```bash
aidc claude account add work       # Claude's own login; starts the account broker the first time
aidc claude account add personal   # as many as you like
aidc claude account list           # each account's usage, limits and state
```

The account broker is a small container of your own that holds the logins and keeps them fresh. Sessions never get the long-lived part of a login, and your own `~/.claude` is never written.

- **Which sessions use it:** those made while it runs, for as long as they live. Sessions made before it, or while it is stopped, keep way 1 or 2.
- **The git agent** moves to it at the next `aidc git start`.
- **It needs Docker Engine 26 or later.** On an older one, sessions keep way 1 or 2, and `aidc create` says so.
- **Its network** is `172.29.254.0/24`. If that is taken where you are, set `claude_broker_subnet` (see "Config").
- **To run it yourself:** `aidc claude broker start|stop|status|logs`.

## Several Claude accounts

Sessions move from one Claude account to the next as each runs low, and keep their conversation. The same on Docker and on a cluster. After a move Claude rereads the conversation once, and says so: that answer is slower and uses more.

```yaml
# ~/.config/aidc/config.yaml, then: aidc claude broker start
claude_accounts:                                   # used in this order, then round again
  - {name: work, switch_at: 90}                    # move on at 90% of its week (the default)
  - {name: personal, switch_at: 70, stop_at: 80}   # and never use more than 80% of this one
```

**Keep part of an account for yourself with `stop_at`.** It is a hard limit: sessions leave the account there. When no other account has room, they pause:

- A paused session waits where it is and says why. It goes on by itself when a week resets or an account has room.
- Nothing typed is lost. Esc gives you your prompt back.
- A one-off question from an orchestrator (`session_invoke`) is refused with the reason. Ordinary prompts wait their turn.
- To go on sooner, raise `stop_at` and run `aidc claude broker start`, or add an account.

Two things to know. An account can end slightly over its limit, because the request that crosses it is finished. And usage is read from sessions as they talk to you, so one-off questions alone are only counted at the session's next ordinary turn.

Sessions made before 2.0.0-beta.38 change accounts but do not pause: run `aidc upgrade --all` once.

**A login ends after a while, and only you can renew it.** Three days before, every session's status line and `aidc claude account list` say which one and when. Run `aidc claude account add <name>` again (with `--backend kubernetes` for a cluster's). An account whose login ended is skipped until you do; if the others are at their limits, sessions move to it as soon as you log in.

**Switch by hand:**

```bash
aidc claude account use personal   # every session, now
aidc claude account use work api   # only the session api; it stays there while the others move
```

A session you moved by itself moves on only at that account's limit: its `stop_at`, or 100%. With `claude_account_switch: wait`, sessions wait for you to switch them, and pause at a hard limit until you do.
