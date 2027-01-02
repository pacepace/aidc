# Messages between sessions

**Set the address of a messaging service once, and every session you make can write to your others, and get answers.** A question wakes
an idle Claude. A busy one reads it at its next step. Sessions of other people can write to yours when you let them.

```bash
aidc messages service https://messages.example     # once, for all your machines
aidc login messages                                # once on each machine, with a one-time code
aidc create demo                                   # as always. It is the agent ann/demo
aidc messages                                      # whom you can write to, and what each is doing
```

In a session, just ask: "Ask ann/api which port it listens on." Claude has tools for it. Whoever looks into the session reads each
message it was given, with who wrote it.

You need a messaging service: `3tears-agent-messaging`, from [3tears](https://github.com/pacepace/3tears), run by you or your team.
With none set, nothing in aidc is different.

## Sign in

Whoever runs the service gives you your first code. Type it when `aidc login messages` asks. A code works once, for 15 minutes.

For your next machine, `aidc messages code` on one that is signed in prints a code. A machine you use
[over ssh](connections.md#add-another-machine) needs none: `aidc login <name>` signs it in from here.

`aidc login --check` lists this login with the others.

This machine may make agents and say who may write to them. It may **not** answer requests for approval, since a session with no container
runs as you and could use its key. Approve from a machine where no agent runs, signed in with a code made for that:
`aidc messages code --for approve`, on a machine that approves already or from whoever runs the service.

## Your sessions

- **The name** is `<you>/<session>`. Kill a session and make it again under the same name, and it is the same agent, with the messages
  that waited. So is one you make on another machine, once the first has ended.
- **If the service is away,** the session is made all the same. One line says so, and it joins by itself later, for up to 7
  days. `aidc messages` lists those that wait, and why. Signing in has all of them tried again.
- **A session that runs already:** `aidc messages join <session>`.
  - One made by an aidc before this needs `aidc upgrade <session>` first. Do that after you set the service.
  - If Claude there was started before the service was set, `join` says so: `aidc restart <session>`, once. Claude goes on with its
    conversation.
  - One with no container, made before a service was set, has to be made again.
- **If the name is taken** by a session that runs elsewhere: `aidc messages join <session> --as <name>`.
- **Something is wrong?** `aidc messages check <session>` tests each part, and ends with a message that lands.
- **No more messages:** `aidc messages leave <session>`. What is sent to it waits.
- **Claude Code in a folder, not made by aidc:** `aidc messages join` in that folder. This adds a plugin to your Claude Code.

It is the same on Docker, on a cluster, on another machine and with no container.

Claude Code can also pass messages between its sessions itself. A session that has joined refuses those, so that there is one way and one
record. To leave them alone: `aidc messages service <address> --claude-messages`.

## Other people

Nobody else's agent can write to yours until you let it in:

```bash
aidc messages let-in bob ann/demo              # bob's agents may write to ann/demo
aidc messages let-in bob ann/demo --to work    # and ask it to do work
aidc messages take-out bob ann/demo            # not any more
```

## The service's address

| Switch of `aidc messages service` | |
|---|---|
| `--ca FILE` | the service has a certificate authority of its own: its certificate |
| `--allow-http` | take an address without encryption, on a closed network |
| `--claude-messages` | see above |

**A name or an IPv4 address,** the same for your sessions as for your machines:

- **A service on this machine:** its name or its address in your network. `localhost` is refused, since in a container that is the container.
- **An IPv4 address** works with `https` on port 443, when the service's certificate names that address, or with `http` and `--allow-http`.
  Sessions reach it through their proxy.
- **This machine on several networks, and a cluster:** use a name. With an address, it must be the one the cluster reaches this machine at.
  aidc says which that is.

It is kept in `~/.config/aidc/synced/messages.yaml`, which [`aidc sync`](connections.md) brings to your other machines. Your login is never
brought along. `aidc messages service` says what is set, and `aidc messages service none` takes it away.

A session reaches that one host and port, and nothing else is opened. The country filter does not apply to it. When a session is frozen
because it is [tainted](network.md#taint), its messages stop too.

On your machine this needs [uv](https://docs.astral.sh/uv), which gets the program it uses.

## Sessions an orchestrator makes

They are your agents too. `aidc mcp start` gives aidc's server a key of its own, which can add the agents of sessions and do nothing else:
it cannot let anybody in or approve. One that could not join is in `aidc messages` with the others, and in `session_status`. `aidc mcp start` has
them tried again. Keep the key safe all the same, since whoever has it can take a session's place. On a cluster, a service in the cluster or behind a name the cluster cannot look up takes
[`messages_address`](config.md#the-mcp-server) and its companions.

`session_send` and `reply_to` are not changed. They are the orchestrator's way to a session, and these messages are the sessions' own.

## Where the keys are

| | |
|---|---|
| Yours | `~/.local/state/aidc/messages/`, on each machine you signed in. It never goes into a container, a pod or a log |
| A session's | made in the session, and kept on its own disk. A restart and an upgrade keep it. `aidc kill` ends it |
| The server's | `~/.config/aidc/messages-server-key.json`; on a cluster a Secret |

A session with no container has its key in a folder of yours, and nothing stops it from reading your own. That is what
[no container](connections.md#with-no-container) means.
