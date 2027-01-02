---
schema: 1
type: feature
scope: messages-one-package
date: 2027-01-02
title: messages use 3tears-agent-messaging, and a session shows each message in full
closes: []
---
**Why:** the service and the program in each session were two 3tears packages. They are one now, renamed before anyone had joined, so nothing
has to be carried over. Whoever looks into a session wants to read what it was sent, which was one line of 70 characters.

**What:** the pin (`.devcontainer/messaging.txt`) is the new package's. aidc's own names follow: `+messaging`, `/opt/aidc/messaging`,
`AIDC_MESSAGING`, `scripts/docker/messaging.sh` and `scripts/k8s/messaging.sh`.

## Consumer note

- A session made by 2.0.0-beta.45 has the old program: `aidc messages join` says so, and `aidc upgrade <name>` gives it the new one.
  One with no container is ended and made again.
