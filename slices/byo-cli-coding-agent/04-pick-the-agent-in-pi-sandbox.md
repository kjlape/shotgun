---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 70
axis: entry method
analogue: none (team norm not established)
pr: ~
commits: [4a930b3]
---

# Slice 04 — Pick the agent in .pi-sandbox

**Depends on:** 01-launch-an-agent-chosen-with-a-flag
**Parallel with:** none

**Job:** When a repo commits `agent = "claude"` in `.pi-sandbox`, the user is asked once (`agent: claude (forwards read-only: …)`) and later launches run Claude Code; a headless launch without that saved approval exits 75, observed via the approval prompt and the JSON line.

**Done when:** `.pi-sandbox` `agent` is validated (unknown names refused); a non-pi value is part of the approval request; `--agent` overrides it with no approval; `agent = "pi"` asks nothing.

---

## Deliverables

### Override key — `lib/shotgun/override.rb`

`agent` string key validated against `Agent::BUILTIN`.

### Approval — `lib/shotgun/approval.rb`

`Request#agent`, recorded only when set; prompt line names the forwarded files.

### Plan — `lib/shotgun/plan.rb`

Flag wins; `.pi-sandbox` choice (non-pi, no flag) rides on the request; summary source `(.pi-sandbox)`.

### Docs — `docs/profiles.md`

Overrides/approval and headless sections mention `agent`.

---

## Tests

- `override_test.rb`: valid/unknown agent.
- `approval_test.rb`: agent request lines and record.
- `plan_test.rb`: flag beats file; file choice makes a request.
- `cli_agent_test.rb`: headless with an unapproved `.pi-sandbox` agent exits 75.

---

## Deployment

Not applicable — existing approvals are unaffected (key added only when set).
