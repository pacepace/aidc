"""Tests for the tmux screen classifier (design-10 S2).

Fixtures under fixtures/screens/ are real `capture-pane -p -e` captures of Claude
Code 2.1.270 / 2.1.274 in an aidc dev container, with paths sanitized.
"""
from pathlib import Path

import pytest

from claude_terminal.screen import (
    ADD_DIR_PROMPT,
    EMPTY,
    FIRST_LAUNCH_DIALOGS,
    HAS_TEXT,
    LIMIT_MENU,
    LOGIN_ENDED,
    NOT_AT_PROMPT,
    NOT_LOGGED_IN,
    PERMISSION_MENU,
    QUESTION_MENU,
    TRUST_PROMPT,
    UNRECOGNIZED,
    ScreenState,
    classify,
    same_text,
)

SCREENS = Path(__file__).parent / "fixtures" / "screens"


def _screen(name):
    return (SCREENS / f"claude-2.1.27x-{name}.ansi").read_text()


@pytest.mark.parametrize("name, expected", [
    ("idle-empty", ScreenState(EMPTY, working=False)),
    ("idle-after-pushbacks", ScreenState(EMPTY, working=False)),
    ("typed-unsent", ScreenState(HAS_TEXT, working=False)),
    ("typed-multiline", ScreenState(HAS_TEXT, working=False)),
    ("busy-tool-empty-box", ScreenState(EMPTY, working=True)),
    # The dim "Press up to edit queued messages" placeholder is not typed text.
    ("busy-with-queued-message", ScreenState(EMPTY, working=True)),
    # An Esc before Claude wrote anything puts the prompt back in the box.
    ("esc-before-output-prompt-restored", ScreenState(HAS_TEXT, working=False)),
    ("esc-before-output-sent-prompt-restored", ScreenState(HAS_TEXT, working=False)),
    ("trust-folder", ScreenState(NOT_AT_PROMPT, working=False)),
    # No box and no known dialog hint. (The send path reports a shell as "Claude not
    # running" before it ever reads the screen.)
    ("shell-after-exit", ScreenState(UNRECOGNIZED, working=False)),
])
def test_real_captures(name, expected):
    assert classify(_screen(name)) == expected


@pytest.mark.parametrize("fixture", [
    "claude-2.1.27x-trust-folder.ansi",
    # Claude Code 2.1.332 in a home folder (the git agent's, live 2026-11-27): it trusts a
    # home folder for one run only, so every restart stopped here, reported as "starting".
    "claude-2.1.332-trust-home-folder.ansi",
    # 2.1.358 asks in other words, with no rule above them and its key hints in lower case.
    "claude-2.1.358-trust-folder.ansi",
])
def test_the_folder_trust_prompt_is_named(fixture):
    state = classify((SCREENS / fixture).read_text())
    assert state.input_box == NOT_AT_PROMPT and state.dialog == TRUST_PROMPT
    assert TRUST_PROMPT in FIRST_LAUNCH_DIALOGS


def test_the_added_folder_prompt_is_named():
    """Claude Code 2.1.332 asks about a folder passed with --add-dir that it has not worked
    in, before its input box appears (the git agent, live 2026-11-27: it never started, and
    session_status said running, "starting"). A plain capture (no -e), home path replaced."""
    state = classify((SCREENS / "claude-2.1.332-add-dir-new-directory.ansi").read_text())
    assert state.input_box == NOT_AT_PROMPT and state.dialog == ADD_DIR_PROMPT
    assert ADD_DIR_PROMPT in FIRST_LAUNCH_DIALOGS


QUESTION = SCREENS / "claude-2.1.332-question-menu.ansi"
QUESTION_ID = "a41e5935805a68a3297915532e7b1e28"


def test_the_question_menu_is_named_with_its_options_and_pointer():
    """Claude Code 2.1.332's question tool (AskUserQuestion) menu, the git agent asking about
    a git request (live 2026-11-27; a plain capture, names replaced): no input box, a dialog
    of its own, its numbered options and the pointer on the first."""
    state = classify(QUESTION.read_text())
    assert state.input_box == NOT_AT_PROMPT and state.dialog == QUESTION_MENU
    menu = state.question
    assert menu.options == ((1, "Deny"), (2, "Approve"), (3, "Type something."),
                            (4, "Chat about this"))
    assert menu.pointer == 1 and menu.several is False
    assert QUESTION_ID in "".join(menu.text.split())
    assert QUESTION_MENU not in FIRST_LAUNCH_DIALOGS


def test_the_pointer_is_read_on_any_option():
    text = QUESTION.read_text().replace("❯ 1. Deny", "  1. Deny").replace(
        "  2. Approve", "❯ 2. Approve")
    assert classify(text).question.pointer == 2


def test_a_menu_of_several_questions_says_so():
    text = QUESTION.read_text().replace(" ☐ PR request", "←  ☐ PR request  ☐ Merge  ✔ Submit  →")
    assert classify(text).question.several is True


def test_a_reply_quoting_the_question_menu_is_not_one():
    """Quoted above the live input box (a reply, a diff), the menu's rows are text."""
    quoted = QUESTION.read_text().rsplit("\n", 3)[0]
    rule = "─" * 80
    state = classify(quoted + "\n" + "\n".join(["", rule, "❯\xa0", rule, "  ? for shortcuts"]))
    assert state.input_box == EMPTY and state.question is None


def test_a_permission_menu_is_not_the_question_menu():
    state = classify(RULE + "\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel\n")
    assert state.dialog == PERMISSION_MENU and state.question is None


def test_a_permission_question_is_named():
    state = classify((SCREENS / "claude-2.1.358-permission.ansi").read_text())
    assert state.input_box == NOT_AT_PROMPT and state.dialog == PERMISSION_MENU


@pytest.mark.parametrize("name", ["claude-2.1.358-permission", "claude-2.1.358-trust-folder"])
def test_a_reply_quoting_a_question_is_not_one(name):
    """Quoted above the live input box, its rows are text."""
    quoted = (SCREENS / f"{name}.ansi").read_text()
    state = classify(f"{quoted}\n{RULE}\n❯\xa0\n{RULE}\n  ? for shortcuts\n")
    assert state.input_box == EMPTY and state.dialog == ""


def test_a_permission_question_about_the_trust_text_is_a_permission_question():
    trust = (SCREENS / "claude-2.1.358-trust-folder.ansi").read_text()
    asked = (SCREENS / "claude-2.1.358-permission.ansi").read_text()
    assert classify(trust + asked).dialog == PERMISSION_MENU


LIMIT = SCREENS / "claude-2.1.332-limit-menu.ansi"


def test_the_usage_limit_menu_is_named():
    """Claude Code 2.1.332's menu after a prompt hit the account's weekly limit (live
    2026-11-28; a plain capture, home path replaced): no input box, a dialog of its own."""
    state = classify(LIMIT.read_text())
    assert state.input_box == NOT_AT_PROMPT and state.dialog == LIMIT_MENU
    assert LIMIT_MENU not in FIRST_LAUNCH_DIALOGS and state.question is None


def test_a_reply_quoting_the_limit_menu_is_not_one():
    """Quoted above the live input box (a reply, a diff), the menu's rows are text."""
    rule = "─" * 80
    state = classify(LIMIT.read_text().rstrip("\n") + "\n"
                     + "\n".join(["", rule, "❯\xa0", rule, "  ? for shortcuts"]))
    assert state.input_box == EMPTY and state.dialog == ""


@pytest.mark.parametrize("text", [
    # A permission menu below a quoted copy: its own rule comes after the quoted `▔` row.
    LIMIT.read_text().rstrip("\n").rsplit("\n", 1)[0] + "\n" + "─" * 80
    + "\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel\n",
    # The title without the menu's option is not the menu.
    "▔" * 80 + "\n  What do you want to do?\n\n  ❯ 1. Yes\n\n  Enter to confirm · Esc to cancel\n",
    # The option without the title first.
    "▔" * 80 + "\n  Pick one\n  ❯ 1. Stop and wait for limit to reset\n\n  Esc to cancel\n",
])
def test_a_dialog_quoting_the_limit_menu_is_not_that_menu(text):
    state = classify(text)
    assert state.input_box == NOT_AT_PROMPT and state.dialog in ("", PERMISSION_MENU)


RULE = "─" * 80
# A permission menu inside a turn, whose diff preview (above the menu's own rule) quotes the
# trust prompt: a session working on this very module shows one.
QUOTING_PREVIEW = "\n".join([
    RULE, " Edit file", " mcp/tests/fixtures/screens/trust.ansi",
    " ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌",
    " 1 + Accessing workspace:", " 2 + Do you trust the files in this folder?",
    " 3 + ❯ 1. Yes, I trust this folder",
    " ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌",
    " Do you want to make this edit to trust.ansi?", " ❯ 1. Yes", "   2. No", "",
    " Esc to cancel · Tab to amend", ""])


@pytest.mark.parametrize("text", [
    # A permission or question menu inside a turn is a dialog, but no first-launch one.
    RULE + "\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel\n",
    QUOTING_PREVIEW,
    # The trust text above the dialog's own rule is another screen's, not this dialog's.
    " Accessing workspace:\n ❯ 1. Yes, I trust this folder\n" + RULE
    + "\n Do you want to proceed?\n ❯ 1. Yes\n\n Enter to confirm · Esc to cancel\n",
])
def test_a_dialog_quoting_the_trust_text_is_not_the_trust_prompt(text):
    state = classify(text)
    assert state.input_box == NOT_AT_PROMPT and state.dialog in ("", PERMISSION_MENU)


@pytest.mark.parametrize("text", [
    # A permission menu whose preview quotes the added-folder prompt.
    RULE + "\n Edit file\n 1 + Adding a new directory:\n 2 + ❯ No, exit\n 3 +   Yes, add it\n"
    " Do you want to make this edit?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel · Tab to amend\n",
    # Its rows above the dialog's own rule are another screen's.
    " Adding a new directory:\n   Yes, add it\n" + RULE
    + "\n Do you want to proceed?\n ❯ 1. Yes\n\n Enter to confirm · Esc to cancel\n",
    # The title without its option is not the dialog.
    RULE + "\n Adding a new directory:\n\n /home/alice\n\n ❯ 1. Yes\n\n Enter to confirm\n",
])
def test_a_dialog_quoting_the_added_folder_text_is_not_that_prompt(text):
    state = classify(text)
    assert state.input_box == NOT_AT_PROMPT and state.dialog in ("", PERMISSION_MENU)


def test_a_screen_with_its_input_box_names_no_dialog():
    assert classify(_screen("idle-empty")).dialog == ""


def test_a_rule_carrying_the_session_name_still_bounds_the_box():
    """Claude Code 2.1.284 draws a named session's name into the box's top rule
    (`──── orchestrator ─`). Read as "no box", every orchestrator prompt to the session
    waited in the queue as screen_unrecognized (live, 2026-09-29)."""
    screen = (SCREENS / "claude-2.1.284-idle-empty-session-name-in-rule.ansi").read_text()
    assert classify(screen) == ScreenState(EMPTY, working=False)


@pytest.mark.parametrize("rule", [
    "─" * 30 + " orchestrator ─",
    "─" * 30 + " a longer name ─" + "─" * 5,
    "── label " + "─" * 30,
])
def test_labelled_rules_bound_the_box(rule):
    assert classify(f"{rule}\n❯\xa0typed\n{RULE}\n  status\n") == ScreenState(
        HAS_TEXT, working=False, typed="typed")


# The top rule of a session's input box as tmux showed it, 80 columns wide (live, 2026-12-15,
# Claude Code 2.1.347): the conversation was named after its first prompt, an orchestrator's
# (the agent's name and the conversation id replaced, at their own lengths).
LONG_NAME_RULE = " [Sent through aidc by Nemo (an agent), from conversation 01234567-89ab-7cde-… ─"


def test_a_name_too_long_for_the_rule_still_bounds_the_box():
    """A name too long for the top rule is drawn in place of it, cut short with an ellipsis,
    with one `─` after it. Read as "no box", every prompt sent to the session waited in the
    queue as screen_unrecognized for thirteen hours (live, 2026-12-15)."""
    assert len(LONG_NAME_RULE) == 80
    assert classify(f"  a reply\n\n{LONG_NAME_RULE}\n❯\xa0\n{RULE}\n  status\n") == ScreenState(
        EMPTY, working=False)
    assert classify(f"{LONG_NAME_RULE}\n❯\xa0typed\n{RULE}\n  status\n") == ScreenState(
        HAS_TEXT, working=False, typed="typed")


@pytest.mark.parametrize("line", [
    " a reply that happens to end in a rule character ─",    # a name that fills the rule is cut short
    " cut… ─",                                                # far too narrow to be the box's rule
    " two… ─ pieces… ─",                                      # the closing run comes once, at the end
    "─" * 10 + " not a rule, too little rule " + "─" * 5,   # under the minimum run
    "─" * 20 + " two " + "─" * 5 + " labels " + "─" * 5,      # more than one label
    "─" * 20 + "x" + "─" * 5,                                 # label not set off by spaces
])
def test_lines_that_only_look_like_labelled_rules_are_not_rules(line):
    assert classify(f"{line}\n❯\xa0typed\n{RULE}\n  status\n").input_box == UNRECOGNIZED


@pytest.mark.parametrize("name, typed", [
    ("typed-unsent", None),   # checked only for being non-empty below
    ("typed-multiline", "line one\nline two"),
    ("esc-before-output-prompt-restored",
     "Write a 600-word essay about lighthouses. Do not use any tools."),
    # A prompt the MCP pasted, restored by an Esc 1 s later (joint test, 2026-09-17).
    ("esc-before-output-sent-prompt-restored",
     "Think carefully, then write a 300-word explanation of how TCP slow start works."),
])
def test_typed_text_is_read_from_the_box(name, typed):
    state = classify(_screen(name))
    assert state.typed if typed is None else state.typed == typed


@pytest.mark.parametrize("name", ["idle-empty", "busy-with-queued-message", "trust-folder"])
def test_no_typed_text_without_text_in_the_box(name):
    assert classify(_screen(name)).typed == ""


def test_same_text_ignores_wrapping_and_indent():
    assert same_text("Think carefully, then write\n  a 300-word explanation",
                     "Think carefully, then write a 300-word explanation")
    assert same_text("line one\nline two", "line one line two")
    assert not same_text("reply ONE", "reply TWO")


RULE = "─" * 60


def _box(row, status="  ⏵⏵ bypass permissions on (shift+tab to cycle)", extra_rows=()):
    return "\n".join(["some reply text", "", RULE, row, *extra_rows, RULE, status, ""])


def test_startup_placeholder_is_empty():
    """Measured right after launch: `❯\\xa0` then dim `Try "refactor <filepath>"`."""
    row = '\x1b[39m❯\xa0\x1b[2mTry "refactor <filepath>"\x1b[0m'
    assert classify(_box(row)).input_box == EMPTY


def test_startup_placeholder_under_the_cursor_is_empty():
    """Measured on Claude Code 2.1.332 in a new cluster session: the cursor (reverse
    video, not dim) covers the placeholder's first letter. Read as typed text, every
    prompt to the session was held as input_has_text (live, 2026-11-27)."""
    row = '\x1b[39m❯\xa0\x1b[7mT\x1b[0;2mry "edit <filepath> to…"\x1b[0m'
    assert classify(_box(row)).input_box == EMPTY


@pytest.mark.parametrize("row, typed", [
    # The cursor on a typed letter, typed text after it.
    ('❯\xa0\x1b[7ma\x1b[27mbc', "abc"),
    # The cursor on the only typed letter.
    ('❯\xa0x\x1b[7my\x1b[0m', "xy"),
    # Typed text, then the cursor as a reverse space.
    ('❯\xa0typed\x1b[7m \x1b[0m', "typed"),
])
def test_text_under_the_cursor_is_still_typed(row, typed):
    assert classify(_box(row)) == ScreenState(HAS_TEXT, working=False, typed=typed)


def test_dim_is_cleared_by_reset_so_later_typed_text_counts():
    row = '\x1b[39m❯\xa0\x1b[2mhint\x1b[0mtyped'
    assert classify(_box(row)).input_box == HAS_TEXT


def test_dim_cleared_by_sgr_22():
    row = '❯\xa0\x1b[2mhint\x1b[22mtyped'
    assert classify(_box(row)).input_box == HAS_TEXT


def test_whitespace_only_is_empty():
    assert classify(_box("❯\xa0   ")).input_box == EMPTY


def test_continuation_row_with_text_counts():
    assert classify(_box("❯\xa0", extra_rows=["  second line"])).input_box == HAS_TEXT


def test_scrollback_prompt_style_row_is_not_the_box():
    """Earlier prompts are drawn `❯ ` with a normal space on a background colour;
    a box whose first row looks like that is not Claude's live input box."""
    row = "\x1b[38;5;239m\x1b[48;5;237m❯ \x1b[38;5;231mold prompt\x1b[39m"
    assert classify(_box(row)).input_box == UNRECOGNIZED


def test_working_is_read_from_the_status_row_only():
    status = "  ⏵⏵ bypass permissions on · esc to interrupt · ← for agents"
    assert classify(_box("❯\xa0", status=status)).working is True
    # The words appearing in the conversation above the box do not count.
    text = "\n".join(["press esc to interrupt it", RULE, "❯\xa0", RULE, "  ⏵⏵ bypass", ""])
    assert classify(text).working is False


def test_the_background_agent_list_under_the_status_rows_still_has_the_box():
    """Claude Code 2.1.300 lists running background agents under the status rows.
    Read as "no box", an orchestrator prompt waited in the queue as
    screen_unrecognized with no paste attempted (live, 2026-10-15)."""
    screen = (SCREENS / "claude-2.1.300-idle-agent-panel.ansi").read_text()
    assert classify(screen) == ScreenState(EMPTY, working=False)


def _with_agents(rows, status="  ⏵⏵ bypass permissions on · ← for agents"):
    return "\n".join(["some reply text", "", RULE, "❯\xa0typed", RULE,
                      "  the orchestrator · ctx 64%", status, "", *rows, ""])


def test_any_number_of_listed_agents_is_set_aside():
    agents = ["  ● main", *[f"  ◯ general-purpose  task {i}" for i in range(8)]]
    assert classify(_with_agents(agents)) == ScreenState(HAS_TEXT, working=False,
                                                         typed="typed")


def test_working_is_read_from_the_status_row_not_the_agent_list():
    agents = ["  ● main", "  ◯ general-purpose  press esc to interrupt it"]
    assert classify(_with_agents(agents)).working is False
    busy = _with_agents(agents, status="  ⏵⏵ bypass permissions on · esc to interrupt")
    assert classify(busy).working is True


@pytest.mark.parametrize("rows", [
    ["  ● main", "  ✻ unknown glyph  task", "  ◯ general-purpose  task"],  # unmeasured glyph
    ["  ● main", "shell output", "  ◯ general-purpose  task"],             # not agent rows
])
def test_trailing_rows_that_are_not_an_agent_list_fail_closed(rows):
    assert classify(_with_agents(rows)).input_box == UNRECOGNIZED


def test_an_agent_row_under_the_pointer_is_still_the_agent_list():
    """Live 2026-10-21 (Claude Code 2.1.30x): Claude sat at its prompt with one
    background agent running, and the row the mouse rested on (or the keyboard
    selected) was drawn `❯ ◯ general-purpose …`. Read as "no box", an orchestrator
    prompt waited five minutes as screen_unrecognized."""
    screen = (SCREENS / "claude-2.1.30x-idle-agent-row-pointed.ansi").read_text()
    state = classify(screen)
    assert state == ScreenState(EMPTY, working=False)
    assert state.agent_pointed is True


@pytest.mark.parametrize("rows", [
    ["❯ ● main", "  ◯ general-purpose  task"],
    ["  ● main", "❯ ◯ general-purpose  task", "  ◯ general-purpose  task"],
])
def test_the_pointer_may_sit_on_any_agent_row(rows):
    state = classify(_with_agents(rows))
    assert state == ScreenState(HAS_TEXT, working=False, typed="typed")
    assert state.agent_pointed is True


def test_a_hovered_agent_row_does_not_take_the_keyboard():
    screen = (SCREENS / "claude-2.1.30x-idle-agent-row-pointed.ansi").read_text()
    assert classify(screen).list_focused is False


def test_the_list_has_the_keyboard_when_its_key_hints_replace_the_status_row():
    """Measured on Claude Code 2.1.304: selecting an agent from the keyboard swaps the
    permission-mode row for `Enter to view · x to stop`, and then a single `x`
    stops that agent."""
    screen = (SCREENS / "claude-2.1.30x-idle-agent-list-selected.ansi").read_text()
    state = classify(screen)
    assert state.input_box == EMPTY
    assert state.agent_pointed is True
    assert state.list_focused is True


def test_the_main_row_selected_from_the_keyboard_is_focus_too():
    state = classify(_with_agents(["❯ ● main", "  ◯ general-purpose  task"],
                                  status="  ↑/↓ to select"))
    assert state.list_focused is True


def test_an_agent_list_without_the_pointer_is_not_pointed():
    assert classify(_with_agents(["  ● main", "  ◯ a"])).agent_pointed is False
    assert classify(_screen("idle-empty")).agent_pointed is False


@pytest.mark.parametrize("rows", [
    ["  ● main", "❯ shell output"],            # the pointer on something else
    ["  ● main", "❯\xa0◯ general-purpose"],    # the input box's glyph, not the pointer
])
def test_a_pointer_on_a_row_that_is_not_an_agent_fails_closed(rows):
    assert classify(_with_agents(rows)).input_box == UNRECOGNIZED


def test_agent_rows_without_the_blank_separator_are_counted_as_rows():
    text = "\n".join([RULE, "❯\xa0", RULE, "  status", "  ⏵⏵ bypass",
                      "  ● main", "  ◯ a", "  ◯ b", ""])
    assert classify(text).input_box == UNRECOGNIZED


def test_rules_far_above_the_bottom_are_not_the_box():
    lines = [RULE, "❯\xa0", RULE] + [f"shell output {i}" for i in range(10)]
    assert classify("\n".join(lines)).input_box == UNRECOGNIZED


def test_garbage_and_empty_fail_closed():
    assert classify("").input_box == UNRECOGNIZED
    assert classify("\x1b[31mhello\x1b[0m\n\x1b]0;title\x07world").input_box == UNRECOGNIZED
    assert classify("\x1b").input_box == UNRECOGNIZED


@pytest.mark.parametrize("colour", ["38;2;2;2;2", "38;5;2", "48;5;2", "38;2;0;2;0;1", "58;5;2"])
def test_extended_colour_values_are_not_the_dim_attribute(colour):
    """Under truecolor or 256-colour themes, a `2` inside a colour spec must not turn
    typed text into 'placeholder' and let a prompt be pasted on top of it."""
    row = f"❯\xa0\x1b[{colour}mtyped by a person\x1b[0m"
    assert classify(_box(row)).input_box == HAS_TEXT


def test_dim_inside_a_combined_sgr_still_counts():
    row = "❯\xa0\x1b[38;5;246;2mTry something\x1b[0m"
    assert classify(_box(row)).input_box == EMPTY


@pytest.mark.parametrize("name", ["not-logged-in", "not-logged-in-narrow"])
def test_claude_with_no_login_is_seen_in_its_status_row(name):
    """Measured on 2.1.358 with an empty config folder: the box is there and takes text."""
    state = classify((SCREENS / f"claude-2.1.358-{name}.ansi").read_text())
    assert (state.input_box, state.login) == (EMPTY, NOT_LOGGED_IN)


@pytest.mark.parametrize("name", ["login-ended", "login-refused"])
def test_a_login_that_ended_is_seen_in_the_answer_to_a_prompt(name):
    """Measured on 2.1.358: no status row says it. An ended one and a refused token."""
    state = classify((SCREENS / f"claude-2.1.358-{name}.ansi").read_text())
    assert (state.input_box, state.login) == (EMPTY, LOGIN_ENDED)


def test_an_ended_login_is_not_seen_before_a_prompt_was_refused():
    state = classify((SCREENS / "claude-2.1.358-login-ended-at-start.ansi").read_text())
    assert (state.input_box, state.login) == (EMPTY, "")


@pytest.mark.parametrize("above, status, login", [
    ("", "  ⏵⏵ auto mode on      ⚠ Not logged in · run /login", NOT_LOGGED_IN),
    ("● Not logged in · run /login", "  ⏵⏵ auto mode on", ""),              # said by Claude
    ("● Login expired · Please run /login", "  ⏵⏵ auto mode on", ""),
    ("∷ Login expired · Please run /login\n❯ /login\n  ⎿  Login successful", "  ok", ""),
])
def test_only_claude_codes_own_rows_say_it(above, status, login):
    assert classify("\n".join([above, RULE, "❯\xa0", RULE, status])).login == login


def test_text_in_the_box_hides_no_missing_login():
    state = classify("\n".join([RULE, "❯\xa0hi", RULE, "  x    Not logged in · run /login"]))
    assert (state.input_box, state.login) == (HAS_TEXT, NOT_LOGGED_IN)
