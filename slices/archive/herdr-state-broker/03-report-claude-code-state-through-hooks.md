---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 45
axis: data variant (agent)
analogue: none (team norm not established)
pr: ~
commits: b285890
---

# Slice 03 — Report Claude Code state through hooks

**Depends on:** 01-report-state-from-the-sandbox-to-events
**Parallel with:** none

**Job:** When Claude Code runs in a reporting session, its prompt submissions, tool use, permission prompts and stops arrive as `working`/`blocked`/`idle`, observed via `state` events from a real `claude -p` (fake key, dead base URL).

**Done when:** the dry run's command for `--agent claude` includes `--settings /opt/shotgun/state/claude-settings.json` only when the channel is on; a real offline `claude -p hi` reports `idle` (SessionStart) and `working` (UserPromptSubmit) as `state` events.

---

## Deliverables

### Hook file — `lib/shotgun/state_broker.rb`

`claude_settings`: `{"hooks": …}` mapping SessionStart/Stop/StopFailure → idle, UserPromptSubmit/PreToolUse/PostToolUse → working, PermissionRequest and Notification(permission_prompt|elicitation_dialog) → blocked; written into the state dir.

### Command injection — `lib/shotgun/agent.rb`, `lib/shotgun/plan.rb`

`Spec#state_flags`; `Agent.command(spec, args, state:)` inserts them after the agent's binary when the command starts with it.

---

## Tests

- `agent_test.rb`: flags injected only with state on and only after `claude`.
- `state_broker_test.rb`: settings JSON maps each event.
- Integration: offline `claude -p` produces `idle`, `working` events.

---

## Deployment

Not applicable — local CLI.
