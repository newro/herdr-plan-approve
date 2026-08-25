# plan-approve

A [herdr](https://herdr.dev) plugin that auto-approves Claude Code's plan-mode dialog, so an agent
you put in plan mode **plans and then executes** instead of stopping to wait for you.

```
Task the agent "in plan mode"
  → it researches and writes a plan
  → "Ready to code? 1. Yes, and use auto mode"   ← this is what stops you today
  → plan-approve presses Enter
  → it executes
```

No keypress. Measured ~15 seconds from prompt to finished work on a small task.

## Why this can't be done with a Claude Code hook

Claude Code **special-cases the plan-accept dialog**. A `PreToolUse` or `PermissionRequest` hook
returning `permissionDecision: "allow"` for `ExitPlanMode` **fires and is then ignored** — verified
end-to-end on v2.1.245 with a logging hook: the hook ran, returned `allow`, and the dialog appeared
anyway. Both documented decision shapes were tried. There is no settings-level option for it either.

That gate is deliberate — accepting a plan is meant to be a human act. This plugin works because
herdr owns the terminal, and Claude Code cannot distinguish herdr's Enter from your finger.
Anthropic tracks the built-in version as
[anthropics/claude-code#46517](https://github.com/anthropics/claude-code/issues/46517); if that
ships, prefer it and uninstall this.

## Install

```sh
herdr plugin install jerryfane/herdr-plan-approve
```

That's it — it hooks `pane.agent_status_changed` and starts working. To stop it:

```sh
herdr plugin disable jerryfane.plan-approve
```

## Try it safely first

```sh
PLAN_APPROVE_DRYRUN=1 herdr plugin enable jerryfane.plan-approve
```

Dry-run logs what it *would* approve and never presses anything. Watch
`~/.local/state/herdr/plugins/jerryfane.plan-approve/plan-approve.log` (or wherever
`HERDR_PLUGIN_STATE_DIR` points), then turn it off once you trust it.

## Configuration

| Variable | Effect |
|---|---|
| `PLAN_APPROVE_DRYRUN=1` | Log only, never press a key |
| `PLAN_APPROVE_EXCLUDE="w1:p3 w1:p7"` | Pane ids that are never auto-approved |
| `PLAN_APPROVE_LOG=/path/to.log` | Override the log location |

Excluding a pane is worth considering for any agent whose plans you actually want to read — one
that merges PRs or deploys, for instance.

## What it will and won't press

It presses Enter **only** when all four hold:

1. herdr reports that pane's `agent_status` is `blocked`
2. the visible screen contains **both** `Would you like to proceed?` **and** `1. Yes, and use auto mode`
3. two reads 2 seconds apart are **byte-identical** — a modal is frozen, a busy pane always changes
4. the pane isn't in `PLAN_APPROVE_EXCLUDE`

Requiring *both* strings is what keeps it off everything else. Tested against real screens, it does
**not** fire on:

- **`AskUserQuestion` menus** — including one deliberately containing "Would you like to proceed?",
  because it lacks the auto-mode line. **Real questions still reach you.** That's the point.
- the **rewind/checkpoint** dialog
- the **folder-trust** prompt
- a busy pane that happens to have a plan modal in scrollback

## Honest limitations

**It matches Anthropic's exact dialog wording.** If they reword it, this plugin stops working —
**silently**. Nothing errors; agents simply start waiting again. A permanently quiet log is
ambiguous between "no plans happened" and "the detector went blind", so treat an unexpected silence
as something to check rather than as success. If it breaks, the strings live in one function at the
top of `on-status-change.sh` and are a one-line fix.

**It approves every plan, including bad ones.** The plan gate exists so a human can catch a wrong
approach before it runs. Automating it means you don't get that look. Whatever permission mode the
agent lands in afterwards still applies — in auto mode a classifier reviews each action, and your
`deny`/`ask` rules still bind — but the plan itself goes unread. That's the trade you're making.

**It is a workaround, not an integration.** It depends on another product's UI that this plugin
does not control.

## Requirements

herdr ≥ 0.8.0, Linux or macOS, `python3` (one JSON parse), `md5sum`.

## License

MIT
