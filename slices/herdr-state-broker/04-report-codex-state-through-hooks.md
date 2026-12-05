---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 50
axis: data variant (agent)
analogue: none (team norm not established)
pr: ~
commits: 6a2adf3
---

# Slice 04 — Report Codex state through hooks

**Depends on:** 03-report-claude-code-state-through-hooks
**Parallel with:** none

**Job:** When Codex runs in a reporting session, its hooks report states without a hook-trust prompt, observed via `state` events from a real `codex exec` (fake provider, dead URL).

**Done when:** with the channel on, Codex's setup copies `codex-hooks.json` into `$CODEX_HOME/hooks.json` and adds the recorded trust entries to the session config; a real offline `codex exec` reports `idle` (SessionStart) and `working` (UserPromptSubmit); with the channel off nothing changes.

---

## Deliverables

### Hook file and trust — `lib/shotgun/state_broker.rb`

`codex_hooks` (fixed command strings) and `CODEX_TRUST` (`hooks.state` entries recorded from codex 0.174.0 for exactly that file).

### Setup — `lib/shotgun/agent.rb`

Codex's setup installs both when `/opt/shotgun/state` exists.

---

## Tests

- `agent_test.rb`: setup snippet installs hooks only when the state dir exists.
- Integration: offline `codex exec` produces `idle`, `working`.

---

## Deployment

Not applicable — local CLI. A codex upgrade must re-record the trust hashes (integration test fails otherwise).
