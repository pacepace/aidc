---
scope: second-orchestrator
branch: feat/second-orchestrator
partition: serial; chunk 05 waits for the design's answer
---
# Build plan: a second orchestrator, and the people who share its aidc user

Owner rulings of 2026-12-23 ("A second orchestrator drives aidc directly" and the four after it).

## Goals

- Another product drives aidc as an aidc user of its own, and two people can work in that user's
  sessions without throwing each other out, sharing one credential, or editing a config to switch.
- A person who lends their Claude account keeps the part of it they want for themselves.
- Success: two terminals in one session on both backends; one person's login removed while the
  other's works; `--user` and a kept choice reach the right namespace; no session takes an account
  past its hard limit.
- Out of scope, agreed as later: creating by repo name on Docker, publishing session state, the
  mesh without a webhook.

## Decisions (the builder's)

- **Attach asks and joins in one exec in the container**, so the answer is about the terminals there
  now, and it costs no second round trip. A terminal that only watches is in nobody's way: it never
  makes a plain attach refuse, and a plain attach does not throw it out.
- **The refusal says how long ago the other terminal was last used**, since a laptop that went to
  sleep leaves one behind and only the person can tell it from a colleague.

## Chunks

### Chunk 01: attach never takes over unasked (CLI-31)
`--share`, `--watch`, `--take-over`, on Docker, the cluster and the git agent.
Done when: tests run the real script against a real tmux of their own; both backends' callers covered.

### Chunk 02: which aidc user (CLI-32)
`--user <name>` on a command, `aidc user use <name>` kept, each with that user's kubeconfig.
Done when: tests cover the order (switch, kept choice, config), a user with no kubeconfig here, and
that nothing on Docker changes.

### Chunk 03: a login per person (K8S-29)
Done when: on the real cluster, in a throwaway user, two people's logins work, one is removed and
fails, the other still works.

### Chunk 04: a hard limit per Claude account (K8S-30)
Done when: broker tests cover every account at its limit, the week's reset, room on another account,
and one session on an account of its own, on both backends.

### Chunk 05: end a session, a key on a send, a turn id on every reply
Waits for the other product's owner to agree the design.
Critic mode: cumulative
