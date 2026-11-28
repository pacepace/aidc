---
paths:
  - "scripts/**/*.sh"
  - "tests/unit/*.sh"
  - ".devcontainer/*.sh"
  - "proxy/**/*.sh"
---

# Shell libraries

- A sourced shell library reports failure itself (stderr, non-zero) and never calls a helper (die, err) from a library it does not load, because `cmd || die` swallows a missing die. Checked by tests/unit/test-lib-self-contained.sh.
