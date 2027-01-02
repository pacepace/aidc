---
scope: messages
branch: feat/messages
---
# Build plan: messages in every session

Status: built, 2027-01-02. Branch `feat/messages`.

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
| `aidc messages let-in\|take-out <who> <agent>` | the messaging client's own commands |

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
  the country filter, and no proxy's time limit cuts the stream. At an IPv4 address it goes through the session's own proxy, to
  that address and port (below). A taint freeze stops it with everything else.
- **Every kind of connection in the same change:** Docker, a cluster, another machine, no container.

## Chunks

### Chunk 01: Keys with a purpose
In the messaging service: the purpose on a person's key and code, checked where a call comes in and where an approval is answered;
`POST /v1/agents/for-session`. In the messaging client: `sign-in` says what the key may do, `code --for`, `session-code`.
Done when: a `manage` key is refused an approval, `add-agents` is refused all but its one call, neither can make a wider code.

### Chunk 02: Joining while it runs
In the messaging client: `join --stdin`, and a session that is no agent yet becomes one when a key arrives, with no restart.
Done when: a running idle session joins, its tools appear, and a question wakes it.

### Chunk 03: The setting, the program and the login
`messages.yaml`, the messaging client at one pinned commit on this machine and in the images, `aidc login messages`, its row.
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

- **The way to the service is a live relay, added after create.** One that cannot be made then never stops a create, and a
  service at another address is followed by adding it again. So `aidc egress add` on both backends now follows a changed address.
- **The session's messaging client goes past the proxy by its own setting,** given with its code, so no proxy variable of the session
  is changed.
- **One exit code says "later":** the messaging client ends with 75 when the same may work later. Anything else takes the person, and is
  tried again only after `aidc login messages`, after `aidc mcp start` for the server's, or when they ask.
- **What is left is joined by one process,** which any later aidc command starts again. It gives up after 7 days, which a sign-in starts again. It writes
  what it does in `waiting.log` beside the folder of what is left. A fault in one session is kept with it and does not stop the others.
- **A service at an IPv4 address is called through the session's proxy,** not through a relay. The service accepts a call only when it
  was signed for its configured address, and a relay for an address answers to a name of its own. So "the ticket carries the relay's
  address" cannot work without a change in the messaging client. The proxy passes the address on unchanged. On Docker it reaches
  private addresses already. On a cluster the relay of that address also lets the proxy pod go there, on that port. With `https` the
  certificate is checked from the session to the service, for the address, and the proxy allows that on port 443 only. Other ports are
  refused when the address is set. So is `localhost`, which in a container is the container.
- **A relay that messages made is marked,** so that `aidc messages leave` never takes away one a person added.
- **Claude gets the hooks and tools as `--plugin-dir`,** from the image or from the session's own folder, so a session's settings
  are not touched and no session points into an installed aidc.
- **The server's key is one file in the config folder** it is given to read already, and one Secret on a cluster. It is made by
  `aidc mcp start`, and made again at each sign-in.
- **On a cluster the server's way to the service is a policy of its own,** there only while it makes sessions.
- **The messaging client's Python is its own** in the sessions' image: it needs 3.14, and the image's others are on a shared volume.

## What was tried for real, and what was not

**Tried, 2027-01-02, and it worked.** The real messaging client and the real service, both at 3tears commit
`3b71473440dd7f2a0cbd275df651670ad6f449b7`, with Postgres 16 and NATS 2 in containers, real Claude Code 2.1.358
with no login, and aidc as in commit `872a4dd`. The session had no container (`--on desk`). Through the functions of smoke step 9c:

- the address was set with `--allow-http`, and the machine signed in with a one-time code;
- `aidc create` said the session was its person's agent;
- `aidc messages check` ended with a message that landed, in 0.2 s;
- `aidc kill` ended it. Without the service's image the step is skipped with one line.

Before it, at commit `53addc1`, a session with no container joined such a service too.

**Tried, 2027-01-02, a service at an IPv4 address.** The same messaging client and service (`http`, at this machine's address), called through
squid containers of aidc's own image (2.0.0-beta.44; its files are the same here):

- through a squid as a Docker session has it, the messaging client joined and its calls were taken, signed for the address as set;
- through one that lets only public addresses pass, as a cluster's sessions have it, the join was refused. With the address in its
  relays file it joined, and another private address was still refused;
- `https` at an address on port 443 worked, and a certificate for another address was refused by the client.

The messaging client ran on the machine with the proxy settings of a session, not in one, and no network policy of a cluster was in it.

**Tried, 2027-01-02, in a Docker session.** The images of 2.0.0-beta.45 with the messaging client at 3tears commit
`90a1aa5acf7a5dc9a04659ba7173ada4affba5a0` (the one beta.45 pinned), and the service's image from the same code. The whole
smoke passed, step 9c with it: the session joined as its person's agent, a message landed, the person's key was not in the container, and
the service was not reached past the session's proxy.

**Tried, 2027-01-02, with the renamed package.** `3tears-agent-messaging` and its service at 3tears commit
`b4e788f2f1c5b3cd3df4e2d0dea360c405e6b159`, with the images of 2.0.0-beta.46: the whole smoke passed, step 9c with it. A session was made, was an
agent of its person, and a message landed in it.

**Tried, 2027-01-02, in a session on a real cluster,** with the images of 2.0.0-beta.45 and its service (`http`, at this machine's address):

- at an address the cluster does not reach this machine by, `aidc create` made the session and said which address to set instead;
- with that address set, the running session joined, a message landed in 0.4 s, and no key of the person was in its pod;
- it showed a fault: a command's join and the one that is tried by itself made the relay at the same moment, and one failed without the
  cluster's reason. Mended (one join of a session at a time; a relay another command just made is taken; the names have files of their own
  while they are written), and the same collision repeated four times there without a failure.

**Not tried yet.** These are the coordinator's, after the merge:

- `aidc create` with messages by aidc's server;
- `aidc upgrade` and then `aidc messages join`, on Docker and on a cluster, with a real Claude;
- a Mac.
