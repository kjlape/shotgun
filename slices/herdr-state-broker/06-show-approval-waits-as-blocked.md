---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 45
axis: business rule (Shotgun's own waits)
analogue: none (team norm not established)
pr: ~
commits: 72c2930, f36b238 (docs)
---

# Slice 06 — Show approval waits as blocked

**Depends on:** 02-forward-reported-state-to-the-herdr-pane
**Parallel with:** none

**Job:** When Shotgun itself waits for the user's y/N approval in a herdr pane, the pane shows `blocked`; when a headless launch needs approval, the stream says `blocked` before `exit`, observed via the fake herdr socket and the events file.

**Done when:** an interactive approval prompt sends `pane.report_agent state=blocked source=shotgun` before reading and `pane.release_agent` after; a headless launch needing approval writes `{"event":"state","state":"blocked","source":"shotgun","reason":"approval_required"}` before its `exit` event; README, ARCHITECTURE, roadmap D4 row and STATUS describe the broker.

---

## Deliverables

### Approval hook — `lib/shotgun/approval.rb`

`check(…, waiting:)` calls `waiting.call(true/false)` around the y/N read.

### CLI — `exe/shotgun`

Wires it to herdr and events; the headless state event.

### Docs — `README.md`, `docs/ARCHITECTURE.md`, `enhancements/unattended-app-readiness-roadmap.md`, `docs/STATUS.md`

---

## Tests

- `approval_test.rb`: waiting called around the prompt, not for yolo/approved.
- `cli_state_test.rb`: headless approval-required stream order; prompt with fake herdr (pty-less: input stub) reports blocked then release.

---

## Deployment

Not applicable — local CLI.
