# Observability

Covered elsewhere; this file only points there.

- Per session, the audit dir (`~/aidc-audit/<session>-<time>/`): squid's access log, policy
  events (taint), the config snapshot, meta.json, and one connection log per TCP egress relay.
  `docs/done/design-04-proxy-stack.md` and `docs/security-model.md` ("Forensics") describe
  them.
- Live: `aidc status`, `aidc logs`, `aidc list` ([See how it is doing](../../docs/guide/sessions.md#see-how-it-is-doing)).
- The control plane: aidc-mcp's own audit log (`mcp/src/aidc_mcp/audit.py`).
- What a server did on a machine that let it in: that machine's own `~/.local/state/aidc/served.log`
  (`scripts/served.py`), shown by `aidc connection log`.
