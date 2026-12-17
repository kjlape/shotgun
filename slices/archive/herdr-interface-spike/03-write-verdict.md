---
status: completed
completed: 2026-10-23
audited: 2026-10-22
wave: 3
---

# Slice 03 — Write The Verdict

**Depends on:** 01-launch-agents-in-herdr, 02-drive-and-observe
**Parallel with:** none

**Done when:** `spikes/herdr-interface/check-findings` exits 0. `findings.md` has Q5 (Host-side extras) and Q6 (Footprint) sections and a final Recommendation naming one of: adopt herdr as the optional interface layer, adopt it for the build workflow only, or drop it. Every question has a verdict label, the commands used, and the observation.

---

## Deliverables

### Q5 and Q6 findings — `spikes/herdr-interface/findings.md`

Q5 states whether herdr's host-side integrations reach the agent inside the sandbox and what making them work would require the sandbox to see. Q6 lists what herdr contacts, what can be disabled, what must be installed, and the before/after diff of herdr and agent config directories.

### Recommendation — `spikes/herdr-interface/findings.md`

A short section with the recommendation, the evidence it rests on, and what it implies for `pitches/archive/byo-cli-coding-agent.md` and the build-workflow replacement. It states plainly if the spike could not answer a question.

### Evidence checker — `spikes/herdr-interface/check-findings`

A bash script that fails when any of Q1–Q6 or the Recommendation is missing, or when a question has no verdict label or no recorded command.

---

## Tests

- Checker pass: `check-findings` exits 0 on a complete `findings.md`.
- Checker fail: removing the Q4 section or a verdict label makes it exit non-zero and name the gap.
- Boundary: after the spike, `git status` shows changes only under `spikes/herdr-interface/`, `slices/archive/herdr-interface-spike/` and `pitches/archive/herdr-interface-spike.md`, confirming no `lib/` or `container/` change and no sandbox path widened.
- CLI/acceptance: `spikes/herdr-interface/check-findings` prints a one-line pass.

---

## Deployment

Not applicable — spike output only; nothing ships.
