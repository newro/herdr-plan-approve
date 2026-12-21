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


def read_screen():
    return herdr("read", PANE, "--source", "visible", "--lines", "40", "--format", "text")


def focused_permission(screen):
    lines = [line.strip(" \t│") for line in screen.splitlines()]
    while lines and not lines[-1]:
        lines.pop()
    # This Claude layout renders its session status on the horizontal rule
    # below the modal. Only remove that one bottom row, never a later prompt.
    if lines and TERMINAL_STATUS_LINE.fullmatch(lines[-1]):
        lines.pop()
        while lines and not lines[-1]:
            lines.pop()
    if len(lines) < 4:
        return False
    hints = set(re.split(r"\s*·\s*", lines[-1]))
    if not FOOTER <= hints <= FOOTER | {"ctrl+e to explain"}:
        return False

    # Match the active menu directly above the footer. A Yes elsewhere on
    # screen could be chat text, a previous dialog, or a user question.
    menu = [line for line in lines[:-1] if line]
    if len(menu) < 3:
        return False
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
            return False
        question_index = option_index - 2
    else:
        return False

    question = menu[question_index]
    if not (FILE_QUESTION.fullmatch(question) or question == "Do you want to proceed?"):
        return False

    # Identify the current prompt by its heading. Claude chat can contain
    # these same option labels, and plan/user questions can contain Yes/No.
    headings = {
        "Bash command",
        "Edit file",
        "Create file",
        "Write file",
        "Overwrite file",
    }
    for line in reversed(menu[:question_index]):
        heading = line.split(" · ", 1)[0]
        if heading in headings:
            return (heading == "Bash command") == (question == "Do you want to proceed?")
        if line.startswith(("❯", "Do you want to ", "Would you like to ", "Esc to cancel")):
            break
    return False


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
        screen = read_screen()
        if not focused_permission(screen):
            return

        # Preserve the upstream two-read check, including the current cursor.
        time.sleep(2)
        if not blocked_claude() or read_screen() != screen:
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
