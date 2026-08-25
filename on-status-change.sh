#!/usr/bin/env bash
# plan-approve — herdr plugin event handler.
#
# Presses Enter on Claude Code's plan-approval dialog ("Ready to code? / 1. Yes, and use auto
# mode"), so an agent that plans then executes without waiting for a human keypress.
#
# WHY THIS EXISTS AT THE TERMINAL LAYER: Claude Code special-cases that dialog. A PreToolUse or
# PermissionRequest hook returning "allow" for ExitPlanMode FIRES and is then IGNORED — verified
# end-to-end on v2.1.245 with a logging hook. No settings-level option auto-approves it. herdr
# owns the terminal, and Claude Code cannot distinguish herdr's Enter from a human's.
#
# Triggered by pane.agent_status_changed (global, every pane). Exits immediately unless the pane
# is genuinely blocked, so the common case is nearly free.
#
# CONFIG (environment):
#   PLAN_APPROVE_DRYRUN=1              log what it would do, never press a key
#   PLAN_APPROVE_EXCLUDE="p1 p2"       pane ids that must never be auto-approved
#   PLAN_APPROVE_LOG=/path/to.log      override the log location
set -uo pipefail
HERDR="${HERDR_BIN_PATH:-herdr}"
STATE_DIR="${HERDR_PLUGIN_STATE_DIR:-${TMPDIR:-/tmp}}"
LOG="${PLAN_APPROVE_LOG:-$STATE_DIR/plan-approve.log}"
DRYRUN="${PLAN_APPROVE_DRYRUN:-0}"
EXCLUDE="${PLAN_APPROVE_EXCLUDE:-}"

PANE="${HERDR_PANE_ID:-}"
[ -n "$PANE" ] || exit 0
case " $EXCLUDE " in *" $PANE "*) exit 0 ;; esac

# --- 1. cheap pre-filter: only blocked panes are candidates -----------------------------------
# input_prompt_kind is deliberately NOT used as a gate. Measured: a real plan modal reported it as
# null while another agent's modal reported "select" the same afternoon. Treating it as
# authoritative silently misses modals. The pane's own content is the authority.
status=$(printf '%s' "${HERDR_PLUGIN_EVENT_JSON:-}" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
while isinstance(d, dict) and "data" in d and isinstance(d["data"], dict):
    d = d["data"]
print(d.get("agent_status") or "")
' 2>/dev/null)
[ "$status" = "blocked" ] || exit 0

# --- 2. authoritative check: BOTH exact strings must be on screen ------------------------------
# Requiring both is what keeps this off AskUserQuestion menus, the rewind dialog and the
# folder-trust prompt. A real question must always reach a human.
sig_ok() {
  printf '%s' "$1" | grep -qF "Would you like to proceed?" || return 1
  printf '%s' "$1" | grep -qF "1. Yes, and use auto mode" || return 1
  return 0
}

s1=$("$HERDR" pane read "$PANE" --source visible --lines 40 2>/dev/null || true)
[ -n "$s1" ] || exit 0
sig_ok "$s1" || exit 0

# --- 3. frozen check: a modal is static, a busy pane changes -----------------------------------
# Required even on an event trigger, because the event fires AT the transition, when the screen
# may still be settling. Two reads 2s apart must be byte-identical.
sleep 2
s2=$("$HERDR" pane read "$PANE" --source visible --lines 40 2>/dev/null || true)
if [ "$s1" != "$s2" ] || ! sig_ok "$s2"; then
  echo "[$(date -Iseconds)] skipped $PANE (screen changed between reads - busy, not a modal)" >>"$LOG" 2>/dev/null
  exit 0
fi

fp=$(printf '%s' "$s2" | md5sum 2>/dev/null | cut -c1-8)
if [ "$DRYRUN" = "1" ]; then
  echo "[$(date -Iseconds)] DRYRUN would approve plan modal on $PANE (fp=$fp)" >>"$LOG" 2>/dev/null
  exit 0
fi

"$HERDR" pane send-keys "$PANE" Enter >/dev/null 2>&1
echo "[$(date -Iseconds)] APPROVED plan modal on $PANE (fp=$fp)" >>"$LOG" 2>/dev/null
exit 0
