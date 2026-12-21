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
TERMINAL_STATUS_LINE = re.compile(r"─{10,}(?:\s+[^\r\n]*)?")
MORE_LINES = re.compile(r"↑ [1-9]\d* more lines?")
MENU_HINTS = {"Esc to cancel", "Tab to amend", "ctrl+e to explain", "Enter to select"}
NUMBERED_OPTION = re.compile(r"(❯\s*)?(\d+)\.\s+(.+)")
YES_WITH_OPTION = re.compile(r"Yes(?:[ ,+(:–—-].*\S)")


def herdr(*args):
    return subprocess.check_output(
        [HERDR, "pane", *args], text=True, stderr=subprocess.DEVNULL, timeout=5
    )


def blocked_claude():
    pane = json.loads(herdr("get", PANE))["result"]["pane"]
    return pane.get("agent") == "claude" and pane.get("agent_status") == "blocked"


def read_screen():
    return herdr("read", PANE, "--source", "visible", "--lines", "40", "--format", "text")


def yes_no_menu(screen):
    rows = [line for line in screen.splitlines() if line.strip(" \t│")]
    lines = [line.strip(" \t│") for line in rows]
    # Claude can render its session status below the active modal.
    if lines and TERMINAL_STATUS_LINE.fullmatch(lines[-1]):
        lines.pop()
    if len(lines) < 4:
        return None
    hints = set(re.split(r"\s*·\s*", lines.pop()))
    if "Esc to cancel" not in hints or not hints <= MENU_HINTS:
        return None
    if lines and MORE_LINES.fullmatch(lines[-1]):
        lines.pop()
    if len(lines) < 3:
        return None

    options = []
    for i in range(len(lines) - 1, -1, -1):
        match = NUMBERED_OPTION.fullmatch(lines[i])
        if match:
            focused, number, label = match.groups()
            options.insert(0, (i, bool(focused), number, label))
            if number == "1":
                break
        else:
            # A long second label can wrap onto a more deeply indented row.
            if not options or options[0][2] != "3" or len(rows[i]) - len(rows[i].lstrip()) < 4:
                break

    labels = [(number, label) for _, _, number, label in options]
    if labels == [("1", "Yes"), ("2", "No")]:
        target = 0
    elif (
        len(labels) == 3
        and labels[0] == ("1", "Yes")
        and labels[1][0] == "2"
        and YES_WITH_OPTION.fullmatch(labels[1][1])
        and labels[2] == ("3", "No")
    ):
        target = 1
    else:
        question, yes, no = lines[-3:]
        if not question.endswith(("?", "？")):
            return None
        if (yes, no) == ("❯ Yes", "No"):
            return 0, 0, (*lines[:-2], "Yes", "No")
        if (yes, no) == ("Yes", "❯ No"):
            return 1, 0, (*lines[:-2], "Yes", "No")
        return None

    focused_options = [index for index, (_, focused, _, _) in enumerate(options) if focused]
    if len(focused_options) != 1:
        return None
    for i, _, number, label in options:
        lines[i] = f"{number}. {label}"
    return focused_options[0], target, tuple(lines)


def log(message):
    try:
        with LOG.open("a", encoding="utf-8") as handle:
            handle.write(f"[{datetime.now().astimezone().isoformat(timespec='seconds')}] {message}\n")
    except OSError:
        pass


def stable_menu():
    # A blocked event can arrive before Claude has finished drawing the menu.
    deadline = time.monotonic() + 6
    previous = None
    since = None
    while time.monotonic() < deadline and blocked_claude():
        menu = yes_no_menu(read_screen())
        observed_at = time.monotonic()
        if menu is None:
            previous = None
        elif menu != previous:
            previous = menu
            since = observed_at
        elif observed_at - since >= 2:
            return menu
        time.sleep(0.25)
    return None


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
        menu = stable_menu()
        if menu is None:
            return

        # Confirm the current menu and cursor once more before sending keys.
        if not blocked_claude() or yes_no_menu(read_screen()) != menu:
            return
        focused, target, content = menu
        if os.environ.get("PLAN_APPROVE_DRYRUN") == "1":
            log(f"DRYRUN would select option {target + 1} on {PANE}")
            return
        if focused != target:
            direction = "Down" if focused < target else "Up"
            herdr("send-keys", PANE, *([direction] * abs(target - focused)))
            for _ in range(5):
                time.sleep(0.1)
                current = yes_no_menu(read_screen())
                if current != (focused, target, content):
                    break
            if current != (target, target, content) or not blocked_claude():
                return
        herdr("send-keys", PANE, "Enter")
        log(f"SELECTED option {target + 1} on {PANE}")


try:
    main()
except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
    # The pane, its status, and the screen may change before a hook runs.
    pass
PY
