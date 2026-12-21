#!/usr/bin/env bash
# Local adaptation of herdr-plan-approve (MIT, Jerry Fanelli).
exec python3 - <<'PY'
import fcntl
import json
import os
import re
import subprocess
import tempfile
import time
from datetime import datetime
from pathlib import Path


HERDR = os.environ.get("HERDR_BIN_PATH") or "herdr"
PANE = os.environ.get("HERDR_PANE_ID", "")
STATE_DIR = Path(os.environ.get("HERDR_PLUGIN_STATE_DIR") or tempfile.gettempdir())
LOG = Path(os.environ.get("PLAN_APPROVE_LOG") or STATE_DIR / "plan-approve.log")
FOOTER = {"Esc to cancel", "Tab to amend"}
TERMINAL_STATUS_LINE = re.compile(r"─{10,}(?:\s+[^\r\n]*)?")
MORE_LINES = re.compile(r"↑ [1-9]\d* more lines?")
COMMAND_BORDER = re.compile(r"╌{10,}")
FILE_QUESTION = re.compile(r"Do you want to (?:make this edit to|create|overwrite) .+\?")
REMEMBER_OPTION = re.compile(
    r"2\. Yes, (?:and (?:don't ask again|switch to accept edits)|allow all edits)"
    r"(?:[ :,(].*)?"
)


def herdr(*args):
    return subprocess.check_output(
        [HERDR, "pane", *args], text=True, stderr=subprocess.DEVNULL, timeout=5
    )


def blocked_claude():
    pane = json.loads(herdr("get", PANE))["result"]["pane"]
    return pane.get("agent") == "claude" and pane.get("agent_status") == "blocked"


def read_screen(source, count):
    return herdr("read", PANE, "--source", source, "--lines", count, "--format", "text")


def permission_menu(screen):
    lines = screen.splitlines()
    while lines and not lines[-1].strip(" \t│"):
        lines.pop()
    # This Claude layout renders its session status on the horizontal rule
    # below the modal. Only remove that one bottom row, never a later prompt.
    if lines and TERMINAL_STATUS_LINE.fullmatch(lines[-1].strip(" \t│")):
        lines.pop()
        while lines and not lines[-1].strip(" \t│"):
            lines.pop()
    if len(lines) < 4:
        return None
    hints = set(re.split(r"\s*·\s*", lines[-1].strip(" \t│")))
    if not FOOTER <= hints <= FOOTER | {"ctrl+e to explain"}:
        return None

    # Match the active menu directly above the footer. A Yes elsewhere on
    # screen could be chat text, a previous dialog, or a user question.
    rows = [line for line in lines[:-1] if line.strip(" \t│")]
    menu = [line.strip(" \t│") for line in rows]
    # Claude shows the number of lines above the viewport below long menus.
    if menu and MORE_LINES.fullmatch(menu[-1]):
        menu.pop()
    if len(menu) < 3:
        return None
    if menu[-2:] == ["❯ 1. Yes", "2. No"]:
        question_index = len(menu) - 3
    elif menu[-1] == "3. No":
        # The persistent approval option can wrap in narrow panes.
        option_index = len(menu) - 2
        while option_index >= 2 and not re.match(r"(?:❯|\d+\.)", menu[option_index]):
            option_index -= 1
        if (
            option_index < 2
            or menu[option_index - 1] != "❯ 1. Yes"
            or not REMEMBER_OPTION.fullmatch(menu[option_index])
        ):
            return None
        question_index = option_index - 2
    else:
        return None

    question = menu[question_index]
    is_bash = question == "Do you want to proceed?"
    if not (is_bash or FILE_QUESTION.fullmatch(question)):
        return None
    return is_bash, rows[:question_index]


def permission_heading(is_bash, rows):

    # Identify the current prompt by its heading. Claude chat can contain
    # these same option labels, and plan/user questions can contain Yes/No.
    headings = {
        "Bash command",
        "Edit file",
        "Create file",
        "Write file",
        "Overwrite file",
    }
    for row in reversed(rows):
        if row.lstrip().startswith("│"):
            continue
        line = row.strip(" \t│")
        heading = line.split(" · ", 1)[0]
        if heading in headings:
            return (heading == "Bash command") == is_bash
        if line.startswith(("❯", "Do you want to ", "Would you like to ", "Esc to cancel")):
            break
    return False


def bash_command_box(rows):
    borders = [i for i, row in enumerate(rows) if COMMAND_BORDER.fullmatch(row.strip())]
    if len(borders) < 2:
        return False
    start, end = borders[-2:]
    # Tie a scrolled-off heading to the command box directly above the menu.
    # An older Bash dialog anywhere else in scrollback cannot satisfy this.
    return (
        any(row.strip() == "Bash command" for row in rows[max(0, start - 2):start])
        and end > start + 1
        and all(row.lstrip().startswith("│") for row in rows[start + 1:end])
        and not any(
            row.lstrip().startswith(("❯", "Do you want to ", "Would you like to ", "Esc to cancel"))
            for row in rows[end + 1:]
        )
    )


def read_permission():
    visible = read_screen("visible", "40")
    menu = permission_menu(visible)
    if menu is None:
        return None
    is_bash, rows = menu
    if permission_heading(is_bash, rows):
        return visible
    if not is_bash:
        return None

    recent = read_screen("recent", "500")
    visible_lines = visible.splitlines()
    if recent.splitlines()[-len(visible_lines):] != visible_lines:
        return None
    menu = permission_menu(recent)
    if menu is not None and menu[0] and bash_command_box(menu[1]):
        return recent
    return None


def log(message):
    try:
        with LOG.open("a", encoding="utf-8") as handle:
            handle.write(f"[{datetime.now().astimezone().isoformat(timespec='seconds')}] {message}\n")
    except OSError:
        pass


def main():
    if not re.fullmatch(r"[A-Za-z0-9:_-]+", PANE):
        return
    if PANE in os.environ.get("PLAN_APPROVE_EXCLUDE", "").split():
        return
    event = json.loads(os.environ.get("HERDR_PLUGIN_EVENT_JSON") or "{}")
    while isinstance(event, dict) and isinstance(event.get("data"), dict):
        event = event["data"]
    if not isinstance(event, dict) or event.get("agent_status") != "blocked":
        return

    lock = STATE_DIR / f"permission-{PANE}.lock"
    with lock.open("a", encoding="utf-8") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not blocked_claude():
            return
        screen = read_permission()
        if screen is None:
            return

        # Preserve the upstream two-read check, including the current cursor.
        time.sleep(2)
        if not blocked_claude() or read_permission() != screen:
            return
        if os.environ.get("PLAN_APPROVE_DRYRUN") == "1":
            log(f"DRYRUN would approve one-time permission on {PANE}")
            return
        herdr("send-keys", PANE, "Enter")
        log(f"APPROVED one-time permission on {PANE}")


try:
    main()
except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
    # The pane, its status, and the screen may change before a hook runs.
    pass
PY
