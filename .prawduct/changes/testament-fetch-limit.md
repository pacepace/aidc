---
schema: 1
type: fix
scope: testament-fetch-limit
date: 2026-12-31
title: an image build no longer hangs when the connection drops while testament is fetched
closes: []
---
**Why:** building the beta.41 cluster images, `git clone` of testament lost its connection and spun at full CPU for 57 minutes. Its
five-minute limit sent one TERM, which git did not end on, and `timeout` then waited for it without end.

**What:** the limit kills what has not ended 10 seconds after being asked (`timeout -k`), for testament's tag list, clone and build.
The smoke test's list of the MCP tools offered by default leaves out `repo_add`, which is served only with repos in `mcp.repo_add`
(README); it had expected it since the tool was added.

## Consumer note

Nothing to do. A build whose fetch stalls goes on without testament after five minutes, and says so, as documented.
