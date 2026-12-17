---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 60
axis: data variant (agent)
analogue: none (team norm not established)
pr: ~
commits: 1cdbf63
---

# Slice 05 — Report pi state through an extension

**Depends on:** 04-report-codex-state-through-hooks
**Parallel with:** none

**Job:** When pi runs in a reporting session, its turns arrive as `working`/`idle` (and `blocked` while an extension raises `herdr:blocked`), observed via the dry-run argv `pi -e /opt/shotgun/state/pi-state.ts` and the extension's own test.

**Done when:** with the channel on, pi's command gains `-e /opt/shotgun/state/pi-state.ts` (default image with no args, or args starting with `pi`); off, pi's argv is byte-identical to before; the extension loads in the image's pi and reports `idle` at session start.

---

## Deliverables

### Extension — `lib/shotgun/state_broker.rb`

`PI_EXTENSION` TypeScript text: session_start → idle, agent_start → working, agent_settled (idle) → idle, `herdr:blocked` counter → blocked; writes to the FIFO, never throws.

### Command injection — `lib/shotgun/agent.rb`, `lib/shotgun/plan.rb`

pi's `state_flags`; empty args become `["pi", …]` only for the default image.

---

## Tests

- `agent_test.rb`: injection rules for pi.
- Integration: `pi -e <ext> --help`-style load check, or `pi -p` offline reporting `idle`.

---

## Deployment

Not applicable — local CLI.
