---
schema: 1
type: feature
scope: messages
date: 2027-01-02
title: sessions write to each other, and to other people's, through a messaging service
closes: []
---
**Why:** Claude Code's own messages between sessions reach only some of them: not across accounts and machines, and a session on
another permission mode holds them back. Agents that work on one task need an answer in seconds, wherever each one runs.

**What:** `aidc messages service <address>` sets a service once for a person's machines, and `aidc login messages` signs each one in.
Every session aidc makes then joins as an agent of its person, with the service's own hooks and tools, which wake an idle Claude. A
session that cannot join yet is tried again by itself. aidc's server has a key that can add sessions' agents and nothing else, and no
person's key is in a container. A Claude with no login is named, and gets no prompts.

**Run for real (2027-01-02):** the smoke on Docker with the service in containers, a session on a cluster, one with no container, and
Claude Code sessions writing to each other. The plan has what was not.

## Consumer note

Nothing changes until a service is set. To use one: rebuild the images, `aidc upgrade mcp`, then `aidc upgrade <name>` and
`aidc messages join <name>` for a session that runs.
