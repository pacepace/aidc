# Claude logins and accounts

Log in once, and every new session starts logged in:

```bash
aidc claude account add work       # open the link it prints, sign in, paste the code back
aidc create my-feature --repo ~/code/some-project
```

That is one of three ways:

| | Log in | Good for |
|---|---|---|
| [Your accounts, kept by aidc](#log-in-once-for-every-session) | once per account | most people; several sessions, or several accounts |
| [In the session](#log-in-inside-a-session) | once per session | trying aidc; a session on an account of its own; Remote Control |
| [A one-year token](#use-a-one-year-token) | once a year | sessions made by scripts |

A session never uses, or changes, the Claude login on your own machine.

## Log in once for every session

```bash
aidc claude account add work       # the first one also starts the account broker
aidc claude account add personal   # as many as you like
aidc claude account list           # each account's use, limits and state
aidc claude account remove work    # log it out and forget it
```

The **account broker** is a small container that holds your logins and keeps them fresh. Sessions get only the short-lived part of a login,
never the part that renews it.

- **Which sessions use it:** those made while it runs, for as long as they live. Any other session keeps the login it was made with; to move
  one, `aidc kill` it and `aidc create` it again.
- **Your [git container](git.md)** uses it from the next `aidc git start`.
- **It needs Docker Engine 26 or later.** On an older one sessions log in themselves, and `aidc create` says so.
- **On a cluster** the commands are the same. If Docker is your default, add `--backend kubernetes`.
- **If its network, `172.29.254.0/24`, is taken where you are,** set `claude_broker_subnet`. See
  [Network address ranges](network.md#network-address-ranges-docker).

To run the broker yourself:

```bash
aidc claude broker status
aidc claude broker start           # start it, or apply changed settings
aidc claude broker stop            # logins are kept; sessions go on until what they hold expires
aidc claude broker logs            # --follow to keep watching
```

### When a login ends

A login ends after a while, and only you can renew it. Three days before, every session's status line and `aidc claude account list` say
which one and when. Log in again under the same name:

```bash
aidc claude account add work
```

Until you do, that account is skipped. If the others are at their limits, sessions move to it as soon as you log in.

## Log in inside a session

With no broker running and no token stored, a new session asks:

```bash
aidc attach my-feature
# window 0: /login, open the link, paste the code back
```

- The login belongs to that session. It renews itself and survives `aidc restart` and `aidc upgrade`. `aidc kill` removes it.
- Remote Control works.
- To change account, run `/login` again in the session.
- Prompts sent by an orchestrator use the same login.

## Use a one-year token

```bash
aidc claude-token setup       # walks you through making and storing it
aidc claude-token show        # is one stored: its last 6 characters and its date
aidc claude-token clear       # remove it; new sessions log in themselves again
```

Know this before you choose it:

- **Making the token logs your own machine out of Claude once.** Run `/login` there afterwards.
- **Remote Control does not work** in sessions that use it, and `/login` in them has no effect.
- It lasts a year. Run `setup` again to replace it.
- It still bills your subscription.
- Only new sessions get it. To change an existing one either way, `aidc kill` it and `aidc create` it again.
- While the account broker runs, new sessions use the broker, not the token.

## Several Claude accounts

Sessions move from one account to the next as each runs low, and keep their conversation. It works the same on Docker and on a cluster.

```yaml
# ~/.config/aidc/config.yaml, then: aidc claude broker start
claude_accounts:                                   # used in this order, then round again
  - {name: work, switch_at: 90}                    # move on at 90% of its week (the default)
  - {name: personal, switch_at: 70, stop_at: 80}   # and never use more than 80% of this one
```

- Accounts you do not list come after these, by name.
- After a move Claude rereads the conversation once, and says so. That answer is slower and uses more.

### Keep part of an account for yourself

`stop_at` is a hard limit: sessions leave the account there. When no other account has room, they pause:

- A paused session waits where it is and says why. It goes on by itself when the week resets or an account has room.
- Nothing typed is lost. Esc gives you your prompt back.
- From an orchestrator, a one-off question (`session_invoke`) is refused with the reason. Ordinary prompts wait their turn.
- To go on sooner, raise `stop_at` and run `aidc claude broker start`, or add an account.

An account can end slightly over its limit:

- The request that crosses the limit is finished.
- Use is read from sessions as they talk to you, so one-off questions count only at that session's next ordinary turn.

Sessions made before 2.0.0-beta.38 change accounts but do not pause. Run `aidc upgrade --all` once.

### Switch by hand

```bash
aidc claude account use personal   # every session, now
aidc claude account use work api   # only the session api; it stays there while the others move
```

- A session you moved on its own moves again only at that account's limit: its `stop_at`, or 100%.
- You cannot switch to an account that is at its `stop_at`, or whose login has ended.

**To decide every switch yourself,** set `claude_account_switch: wait` and run `aidc claude broker start`. Sessions then stay on an account
until you switch them, and pause at its `stop_at` until you do. The one exception is an account whose login ended: they leave it at once.
The default is `auto`.
