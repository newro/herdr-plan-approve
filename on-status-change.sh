#!/usr/bin/env bash
# Local adaptation of herdr-plan-approve (MIT, Jerry Fanelli).
exec python3 - "$0" "$@" <<'PY'
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path


HERDR = os.environ.get("HERDR_BIN_PATH") or "herdr"
PANE = os.environ.get("HERDR_PANE_ID", "")
STATE_DIR = Path(os.environ.get("HERDR_PLUGIN_STATE_DIR") or tempfile.gettempdir())
LOG = Path(os.environ.get("PLAN_APPROVE_LOG") or STATE_DIR / "plan-approve.log")
TRACE = STATE_DIR / "diagnostics.jsonl"
SCRIPT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else None
PLUGIN_ID = os.environ.get("HERDR_PLUGIN_ID", "jerryfane.plan-approve")
TERMINAL_STATUS_LINE = re.compile(r"─{10,}(?:\s+[^\r\n]*)?")
MODAL_TOP_RULE = re.compile(r"─{10,}")
MORE_LINES = re.compile(r"↑ [1-9]\d* more lines?")
KEY_NAME = (
    r"(?:enter|return|esc(?:ape)?|tab|space|backspace|arrow keys?|up|down|left|right"
    r"|[↑↓←→]|(?:ctrl|control|alt|option|shift|cmd|meta)\+[a-z0-9]+)"
)
KEY_HINT = re.compile(
    rf"^(?:press\s+)?{KEY_NAME}(?:(?:\s+|/){KEY_NAME})*(?:\s+(?:twice|again))?"
    r"(?:\s+(?:to|for)\b|\s*$)",
    re.IGNORECASE,
)
NUMBERED_OPTION = re.compile(r"([❯›]\s*)?(\d+)\.\s+(.+)")
YES_WITH_OPTION = re.compile(r"Yes(?:[ ,+(:–—-].*\S)", re.IGNORECASE)
NO_OPTION = re.compile(r"No(?:[ ,+(:–—-].*\S)?", re.IGNORECASE)
CODEX_QUESTION = re.compile(r"Question \d+/\d+(?: \(\d+ unanswered\))?(?: · .*)?")
CODEX_SUBMIT = re.compile(r"\bto submit (?:answer|all)\b")
CODEX_APPROVAL_FOOTER = re.compile(r"\b(?:enter|return) to (?:confirm|approve)\b")
SUPPORTED_AGENTS = {"claude", "codex"}


def cli(*args):
    return subprocess.check_output(
        [HERDR, *args], text=True, stderr=subprocess.DEVNULL, timeout=5
    )


def herdr(*args):
    return cli("pane", *args)


def pane_info():
    return json.loads(herdr("get", PANE))["result"]["pane"]


def blocked_agent(agent):
    pane = pane_info()
    return pane.get("agent") == agent and pane.get("agent_status") == "blocked"


def read_screen(pane=None):
    return herdr("read", pane or PANE, "--source", "visible", "--lines", "40", "--format", "text")


def modal_content(lines, first_option):
    # Background output can redraw above a Claude modal while it has focus.
    # Keep the visible action text inside the modal when checking identity.
    for i in range(first_option - 1, -1, -1):
        if MODAL_TOP_RULE.fullmatch(lines[i]):
            return tuple(lines[i + 1:])
    return tuple(lines)


def yes_target(labels):
    if not labels or (labels[0][0], labels[0][1].casefold()) != ("1", "yes"):
        return None
    if len(labels) == 2 and labels[1][0] == "2" and NO_OPTION.fullmatch(labels[1][1]):
        return 0
    if (
        len(labels) == 3
        and labels[1][0] == "2"
        and YES_WITH_OPTION.fullmatch(labels[1][1])
        and labels[2][0] == "3"
        and NO_OPTION.fullmatch(labels[2][1])
    ):
        return 1
    return None


def codex_question_menu(screen):
    rows = [line for line in screen.splitlines() if line.strip()]
    lines = [line.strip() for line in rows]
    if lines and TERMINAL_STATUS_LINE.fullmatch(lines[-1]):
        lines.pop()
    hints = []
    while lines and KEY_HINT.match(lines[-1]):
        hints.append(lines.pop().casefold())
    footer = " ".join(hints)
    # The request_user_input overlay exposes notes and answer submission.
    # Require those controls so execution and permission dialogs stay manual.
    if (
        "to add notes" not in footer
        or "to clear notes" in footer
        or CODEX_APPROVAL_FOOTER.search(footer)
        or not CODEX_SUBMIT.search(footer)
    ):
        return None
    start = next((i for i in range(len(lines) - 1, -1, -1) if CODEX_QUESTION.fullmatch(lines[i])), None)
    if start is None:
        return None

    options = []
    for i in range(start + 1, len(lines)):
        match = NUMBERED_OPTION.fullmatch(lines[i])
        if match:
            focused, number, label_and_description = match.groups()
            label = re.split(r"\s{2,}", label_and_description, maxsplit=1)[0]
            options.append((bool(focused), number, label))
            lines[i] = f"{number}. {label_and_description}"
        elif options and len(rows[i]) - len(rows[i].lstrip()) < 4:
            return None
    target = yes_target([(number, label) for _, number, label in options])
    focused = [i for i, (selected, _, _) in enumerate(options) if selected]
    if target is None or len(focused) != 1:
        return None
    return focused[0], target, tuple(lines[start:])


def agent_menu(screen, agent):
    if agent == "codex":
        return codex_question_menu(screen)
    return yes_no_menu(screen)


def yes_no_menu(screen):
    indexed_rows = [(i, line) for i, line in enumerate(screen.splitlines()) if line.strip(" \t│")]
    rows = [line for _, line in indexed_rows]
    lines = [line.strip(" \t│") for line in rows]
    # Claude can render its session status below the active modal.
    closed_menu = bool(lines and TERMINAL_STATUS_LINE.fullmatch(lines[-1]))
    if closed_menu:
        lines.pop()
    while lines:
        # Recognize the shortcut syntax without depending on its wording.
        hints = [part.strip() for part in lines[-1].split("·") if part.strip()]
        if not hints or not all(KEY_HINT.match(hint) for hint in hints):
            break
        lines.pop()
        closed_menu = True
    if not closed_menu:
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

    target = yes_target([(number, label) for _, _, number, label in options])
    if target is None:
        question, yes, no = lines[-3:]
        # Without numbers, a question or a blank row must mark the start
        # of the two choices.
        question_row = indexed_rows[len(lines) - 3][0]
        first_option_row = indexed_rows[len(lines) - 2][0]
        if not question.endswith(("?", "？")) and first_option_row == question_row + 1:
            return None
        if (yes, no) == ("❯ Yes", "No"):
            lines[-2:] = ["Yes", "No"]
            return 0, 0, modal_content(lines, len(lines) - 2)
        if (yes, no) == ("Yes", "❯ No"):
            lines[-2:] = ["Yes", "No"]
            return 1, 0, modal_content(lines, len(lines) - 2)
        return None

    focused_options = [index for index, (_, focused, _, _) in enumerate(options) if focused]
    if len(focused_options) != 1:
        return None
    for i, _, number, label in options:
        lines[i] = f"{number}. {label}"
    return focused_options[0], target, modal_content(lines, options[0][0])


def log(message):
    try:
        with LOG.open("a", encoding="utf-8") as handle:
            handle.write(f"[{datetime.now().astimezone().isoformat(timespec='seconds')}] {message}\n")
    except OSError:
        pass


def trace(source, stage, pane=None, **fields):
    record = {
        "time": datetime.now().astimezone().isoformat(timespec="milliseconds"),
        "source": source,
        "stage": stage,
        "pid": os.getpid(),
        "pane": pane,
        **fields,
    }
    try:
        fd = os.open(TRACE, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.write(fd, (json.dumps(record) + "\n").encode("utf-8"))
        finally:
            os.close(fd)
    except OSError:
        pass


def active_install():
    plugins = json.loads(cli("plugin", "list", "--json"))["result"]["plugins"]
    return any(
        p["plugin_id"] == PLUGIN_ID
        and p["enabled"]
        and Path(p["plugin_root"]).resolve() == SCRIPT.parent
        for p in plugins
    )


def menu_digest(menu):
    return hashlib.sha256(json.dumps(menu[1:]).encode("utf-8")).hexdigest()


def observer():
    # A separate sample catches requests revealed without a status change.
    # Keep screen content in memory only.
    with (STATE_DIR / f"observer-{SCRIPT.stat().st_ino}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        previous = {}
        pending = {}
        overdue = set()
        check_plugin_at = 0
        trace("observer", "started")
        while True:
            now = time.monotonic()
            if now >= check_plugin_at:
                if not active_install():
                    trace("observer", "stopped_plugin_changed")
                    return
                check_plugin_at = now + 10

            panes = json.loads(herdr("list"))["result"]["panes"]
            current = {}
            for pane in panes:
                agent = pane.get("agent")
                if agent not in SUPPORTED_AGENTS or pane.get("agent_status") != "blocked":
                    continue
                pid = pane["pane_id"]
                try:
                    menu = agent_menu(read_screen(pid), agent)
                except (OSError, subprocess.SubprocessError):
                    if pid in previous:
                        current[pid] = previous[pid]
                    trace("observer", "screen_unavailable", pid)
                    continue
                identity = menu_digest(menu) if menu else None
                current[pid] = identity
                if pid not in previous or previous[pid] != identity:
                    overdue.discard(pid)
                    token = (pane.get("tokens") or {}).get("num")
                    sidebar = str(token) if str(token).isdigit() else None
                    fields = {"sidebar": sidebar, "agent": agent, "eligible": menu is not None}
                    if menu:
                        fields.update(focused=menu[0] + 1, target=menu[1] + 1)
                        pending[pid] = now
                    else:
                        pending.pop(pid, None)
                    trace("observer", "blocked_screen", pid, **fields)
                elif menu and pid in pending and now - pending[pid] >= 8:
                    if pid not in overdue:
                        trace("observer", "eligible_still_open", pid, target=menu[1] + 1,
                              waiting_seconds=round(now - pending[pid], 1))
                        overdue.add(pid)
                    if agent != "claude":
                        pending.pop(pid, None)
                        continue
                    try:
                        worker = subprocess.run(
                            [str(SCRIPT), "--recover"], timeout=8, check=False,
                            env={**os.environ, "HERDR_PANE_ID": pid,
                                 "PLAN_APPROVE_RECOVERY_MENU": identity},
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        )
                    except (OSError, subprocess.TimeoutExpired):
                        trace("observer", "recovery_unavailable", pid)
                        pending.pop(pid, None)
                        continue
                    if worker.returncode != 75:
                        pending.pop(pid, None)
            for pid in previous.keys() - current.keys():
                pending.pop(pid, None)
                overdue.discard(pid)
                trace("observer", "left_blocked", pid)
            previous = current
            time.sleep(2)


def stable_menu(agent, previous_content=None, deadline=None):
    # A blocked event can arrive before Claude has finished drawing the menu.
    if deadline is None:
        deadline = time.monotonic() + 6
    previous = None
    since = None
    saw_menu = False
    while time.monotonic() < deadline and blocked_agent(agent):
        menu = agent_menu(read_screen(), agent)
        observed_at = time.monotonic()
        if menu is None or menu[2] == previous_content:
            previous = None
        elif menu != previous:
            saw_menu = True
            previous = menu
            since = observed_at
        elif observed_at - since >= 2:
            return menu
        time.sleep(0.25)
    reason = "left_blocked" if not blocked_agent(agent) else ("menu_unstable" if saw_menu else "menu_ineligible")
    trace("hook", reason, PANE, followup=previous_content is not None)
    return None


def recover():
    expected = os.environ.get("PLAN_APPROVE_RECOVERY_MENU")
    if not expected or not re.fullmatch(r"[A-Za-z0-9:_-]+", PANE):
        return
    if PANE in os.environ.get("PLAN_APPROVE_EXCLUDE", "").split():
        return

    with (STATE_DIR / f"permission-{PANE}.lock").open("a+", encoding="utf-8") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not active_install() or not blocked_agent("claude"):
            return
        handle.seek(0)
        if handle.read().strip() == expected:
            trace("recovery", "already_submitted", PANE)
            return
        menu = yes_no_menu(read_screen())
        if not menu or menu_digest(menu) != expected:
            trace("recovery", "menu_changed", PANE)
            return
        trace("recovery", "recovering_missed_confirmation", PANE, target=menu[1] + 1)
        select_menu(menu, "claude", handle, source="recovery")


def main():
    event = json.loads(os.environ.get("HERDR_PLUGIN_EVENT_JSON") or "{}")
    while isinstance(event, dict) and isinstance(event.get("data"), dict):
        event = event["data"]
    if not isinstance(event, dict) or event.get("agent_status") != "blocked":
        return
    pane = PANE if re.fullmatch(r"[A-Za-z0-9:_-]+", PANE) else None
    event_pane = event.get("pane_id")
    if not isinstance(event_pane, str) or not re.fullmatch(r"[A-Za-z0-9:_-]+", event_pane):
        event_pane = None
    trace("hook", "received_blocked", pane, event_pane=event_pane)
    if not pane or (event_pane and event_pane != pane):
        trace("hook", "pane_context_mismatch", pane, event_pane=event_pane)
        return
    if PANE in os.environ.get("PLAN_APPROVE_EXCLUDE", "").split():
        trace("hook", "pane_excluded", PANE)
        return

    lock = STATE_DIR / f"permission-{PANE}.lock"
    with lock.open("a+", encoding="utf-8") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        agent = pane_info().get("agent")
        if agent not in SUPPORTED_AGENTS:
            trace("hook", "unsupported_agent", PANE)
            return
        menu = stable_menu(agent)
        if menu is None:
            return

        if not select_menu(menu, agent, handle):
            return
        # Multiple permission requests can share one continuous blocked state.
        # Only advance to a different prompt, for a bounded time after Enter.
        deadline = time.monotonic() + 10
        while menu := stable_menu(agent, previous_content=menu[2], deadline=deadline):
            trace("hook", "followup_menu", PANE)
            if not select_menu(menu, agent, handle):
                break


def select_menu(menu, agent, handle, source="hook"):
    focused, target, content = menu
    trace(source, "menu_stable", PANE, focused=focused + 1, target=target + 1)
    # Confirm the current menu and cursor once more before sending keys.
    if not blocked_agent(agent) or agent_menu(read_screen(), agent) != menu:
        trace(source, "changed_before_key", PANE)
        return False
    if os.environ.get("PLAN_APPROVE_DRYRUN") == "1":
        trace(source, "dry_run", PANE, target=target + 1)
        log(f"DRYRUN would select option {target + 1} on {PANE}")
        return False
    if focused != target:
        direction = "Down" if focused < target else "Up"
        herdr("send-keys", PANE, *([direction] * abs(target - focused)))
        trace(source, "cursor_key_sent", PANE, target=target + 1)
        for _ in range(5):
            time.sleep(0.1)
            current = agent_menu(read_screen(), agent)
            if current == (target, target, content):
                break
            if current and current[1:] != (target, content):
                trace(source, "prompt_changed_after_cursor_key", PANE, target=target + 1)
                return False
        if current != (target, target, content):
            trace(source, "cursor_timeout", PANE, target=target + 1,
                  focused=current[0] + 1 if current else None)
            return False
        if not blocked_agent(agent):
            trace(source, "left_blocked_after_cursor_key", PANE)
            return False
    herdr("send-keys", PANE, "Enter")
    os.fchmod(handle.fileno(), 0o600)
    handle.seek(0)
    handle.truncate()
    handle.write(menu_digest(menu))
    handle.flush()
    trace(source, "enter_sent", PANE, target=target + 1)
    log(f"SELECTED option {target + 1} on {PANE}")
    return True


mode = sys.argv[2] if len(sys.argv) > 2 else ""
try:
    if mode == "--start-observer":
        subprocess.Popen(
            [str(SCRIPT), "--observe"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, start_new_session=True,
        )
    elif mode == "--observe":
        observer()
    elif mode == "--recover":
        recover()
    else:
        main()
except BlockingIOError:
    if mode == "--recover":
        sys.exit(75)
    if not mode:
        trace("hook", "pane_lock_busy", PANE)
except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as error:
    source = "recovery" if mode == "--recover" else ("observer" if mode else "hook")
    trace(source, "error", PANE if source != "observer" else None,
          error=type(error).__name__, exit_code=getattr(error, "returncode", None))
PY
