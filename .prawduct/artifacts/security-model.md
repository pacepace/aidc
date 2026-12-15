# Security model

Covered elsewhere; this file only points there.

- `docs/security-model.md` — the threat model, what aidc does and does not protect
  against, the taint model, and the deliberate holes (attached networks, TCP egress relays, a
  repo's own config, what a session can ask the git container to do).
- `docs/design-12-kubernetes.md` "Git" — the git container's boundaries (gitctl's users and
  verbs, bundles, the request folder) and its recorded residuals.
- `docs/requirements.md` — the enforceable rules: NET (egress enforcement, relays), SEC (taint,
  repo-config trust), MCP-12 (sessions cannot reach the control plane), REL-09 (14-day
  supply-chain cooldown), K8S-04/K8S-24 (the git container and its hard rules).

## Direction

- **A session the account broker serves never holds a Claude refresh token.** The broker writes
  an access token only into a session's Claude config folder; the refresh token stays on
  storage only the broker mounts.
  Why: a session runs untrusted work and can read everything in its own folder. An access token
  expires in hours and gives the session nothing it did not already have; a refresh token would
  give whatever ran there the account itself (K8S-16, K8S-17; `docs/security-model.md`, "Claude
  logins in a cluster").
