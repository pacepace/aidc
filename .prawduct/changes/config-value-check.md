---
schema: 1
type: fix
scope: config-value-check
date: 2026-12-23
title: Config values are checked before they are written into what aidc makes (SEC-11)
closes: []
---
**Why:** SEC-09 sorted a repo's settings by what the key may do, and `claude_mode`, `claude_resume`
and `profile` apply as written. Their text went unchecked into the compose file and the manifests,
so a value with a quote and lines of its own could add a service or an object there. A session can
write its repo's `.aidc/config.yaml`.

**What:**
- `_aidc_config_value_ok` (`scripts/lib/config.sh`): `load_config` refuses a value that does not have
  the form its key takes, for every config file and both parsers, naming the file and the key.
- `scripts/k8s/session-create.sh` refuses a profile that is none, `--profile` included, as Docker's
  create does.

## Consumer note
A repo's `.aidc/config.yaml` can no longer add to what `aidc create` makes. A config value with a
quote, a line break, a backslash, a backtick or a dollar sign is refused, naming the file and the key.
