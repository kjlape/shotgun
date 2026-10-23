---
status: completed
completed: 2026-10-23
audited: 2026-10-22
wave: 2
---

# Slice 02 — Drive And Observe Sessions

**Depends on:** 01-launch-agents-in-herdr
**Parallel with:** none

**Done when:** `spikes/herdr-interface/findings.md` has Q2 (Driving), Q3 (Reliability of state) and Q4 (Session life) sections. Q2 contains a script that starts a sandboxed session in a new pane, sends a prompt, waits for done, and reads the result, with its output pasted. Q3 reports counts of mismatched states across at least two agents over at least ten transitions each, or states why fewer were possible. Q4 lists what survives a detach, a reattach and a herdr restart.

---

## Deliverables

### Driver script — `spikes/herdr-interface/probe/drive.sh`

Creates a workspace/pane, runs a Shotgun session on the throwaway repo, submits a prompt, waits for a terminal state and prints the read-back text, using only herdr's documented CLI. Prints JSON and exit codes so findings can quote them.

### State sampler — `spikes/herdr-interface/probe/sample-state.sh`

Polls an agent's state while a prompt runs and records each transition against what the agent's screen shows, so mismatches (idle while working, idle at an approval prompt) are countable.

### Q2–Q4 findings — `spikes/herdr-interface/findings.md`

Adds the three sections, each with a works / works-with-caveats / does-not-work label and a comparison with what the pi fleet view offers today (`.pi/subagents.json`).

---

## Tests

- Driver determinism: running `drive.sh` against the throwaway repo twice gives the same end state, and it exits non-zero when the wait is cancelled.
- Sampler accuracy: a recorded run with a known number of transitions yields the same count when re-read.
- Failure path: an unrecognised approval prompt is recorded as a finding and the driver does not type into it.
- CLI/acceptance: `bash -n` passes on both scripts; `herdr agent wait --until done` returns while the pane shows the result.
- Integration: sessions run against the throwaway repo only, never a real repo.

---

## Deployment

Not applicable — spike output only; nothing ships.
