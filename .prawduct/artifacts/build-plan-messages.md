# Build plan: messages in every session

scope: every session aidc makes has an address other agents and people can write to, with nothing to set up in it
Status: building, 2027-01-02. Branch `feat/messages`, on `feat/places`.

**What it gives.** With one setting, the address of a messaging service, each session aidc makes is an agent in its
person's own space (`ann/demo`), gets its messages by itself, and has tools to write to others. Without the setting
nothing changes and nothing is said.

## What a person types

| Command | What it does |
|---|---|
| `aidc messages service <address> [--ca FILE]` | once, for all their machines (`~/.config/aidc/synced/messages.yaml`) |
| `aidc login messages` | signs this machine in with a one-time code; `aidc login` lists it with the others |
| `aidc create demo` | as always. The session is `ann/demo` |
| `aidc messages` | who can be reached, and how each is |
| `aidc messages join\|leave\|check [<session>]` | for a session that runs, or this folder when none is named |
| `aidc messages let-in\|take-out <who> <agent>` | the connector's own commands |

## Rules

- **The person's key never leaves their machine.** It is in `~/.local/state/aidc/messages/`, outside `~/.config/aidc`, which
  aidc's server is given to read. Where the server is given the whole home folder, an empty folder covers this one.
- **A key has a purpose**, kept and checked by the service. `manage` (what a machine gets): agents and permissions, and no
  approvals. `approve`: that and approvals, only when asked for by name. `add-agents`: adding the agents of sessions, and
  nothing else; for aidc's server. A key makes a code for no more than it may itself.
- **A session gets its own one-time code**, over standard input, never in a command line, the environment or a file. Its key is
  made inside and is on the session's own disk (the home volume, the home claim), so a restart and an upgrade keep it.
- **Made again under the same name, it is the same agent**, with the messages that waited. An agent somebody added by hand is
  never taken for a session of the same name: that is refused, and said.
- **Messages never hold a session up.** Service away, not signed in, name taken: the session is made, one line says it, and what
  can be done later is done later by itself.
- **Nothing else is opened.** The session reaches the service through a relay to that one host and port (NET-15): it passes by
  the country filter, and no proxy's time limit cuts the stream. A taint freeze stops it with everything else.
- **Every kind of connection in the same change:** Docker, a cluster, another machine, no container.

## Chunks

### Chunk 01: Keys with a purpose
In the messaging service: the purpose on a person's key and code, checked where a call comes in and where an approval is answered;
`POST /v1/agents/for-session`. In the connector: `sign-in` says what the key may do, `code --for`, `session-code`.
Done when: a `manage` key is refused an approval, `add-agents` is refused all but its one call, neither can make a wider code.

### Chunk 02: Joining while it runs
In the connector: `join --stdin`, and a session that is no agent yet becomes one when a key arrives, with no restart.
Done when: a running idle session joins, its tools appear, and a question wakes it.

### Chunk 03: The setting, the program and the login
`messages.yaml`, the connector at one pinned commit on this machine and in the images, `aidc login messages`, its row.
Done when: a throwaway home signs in against a real service, and a home with no setting shows nothing new.

### Chunk 04: Sessions join by themselves
Create on Docker, a cluster and with no container; the relay; what is left for later and who does it.
Done when: a session made with the service away joins once it is back, with nobody doing anything.

### Chunk 05: aidc's server
The narrow key, on Docker and in the cluster, for `session_create`; the person's key covered.
Done when: a session made by the server is the person's agent, and the server's key can do nothing else.

### Chunk 06: aidc messages
The command, on every connection, and upgrade, restart and kill.

### Chunk 07: Documentation and a real try
`docs/guide/messages.md`, the other guides, the changelog; a real service, a session with no container, the image's size.

## Decided while building

