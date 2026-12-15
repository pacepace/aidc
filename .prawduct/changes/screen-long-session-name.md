---
schema: 1
type: fix
scope: screen-long-session-name
date: 2026-12-15
title: a conversation name too long for the input box's top rule no longer hides the box
closes: []
---
`mcp/src/aidc_mcp/screen.py`: `_is_rule` also takes a line that is a name cut short with an
ellipsis and one closing `─` run, at least as wide as the shortest rule. Claude Code draws a
conversation's name into the top rule of its input box; a name too long for the rule is drawn in
place of it, with no rule before it, and the reader took only a name with rule on both sides. So
the screen read as "neither the input box nor a known dialog", and every prompt sent to the
session waited in the send queue as `screen_unrecognized`.

Seen live 2026-12-15 on Claude Code 2.1.347: a conversation an orchestrator had opened was named
after its first prompt, and four prompts waited thirteen hours. The test holds the line as the
terminal showed it. The ellipsis is required, so a reply line that happens to end in a rule
character is still no rule.

## Consumer note
A session whose prompts wait as `screen_unrecognized` with a long name in the top line of Claude's
input box: update, `aidc rebuild`, `aidc mcp stop` and `aidc mcp start`. Until then, `/rename` the
conversation to something short in the session.
