---
status: completed
completed: 2026-10-23
audited: 2026-10-22
wave: 1
---

# Slice 01 — Launch Agents In Herdr

**Depends on:** none
**Parallel with:** none

**Done when:** `spikes/herdr-interface/findings.md` has a "Q1 Recognition" section stating, for pi plus up to two other agents, what herdr identified and which state it showed, with and without an agent hint on the sandboxed process. Each row names the exact command and the observed `herdr agent list`/`herdr agent explain` output. At least one `shotgun` session has run inside a herdr pane.

---

## Deliverables

### Scratch images — `spikes/herdr-interface/images/<agent>.Containerfile`

One Containerfile per non-pi agent, built `FROM` the default Shotgun image and adding only that agent. Used through the existing `containerfile` override key from a throwaway repo, so no product file changes.

### Throwaway repo and launch notes — `spikes/herdr-interface/probe/setup.sh`

Creates a disposable git repo under the scratchpad, writes its override file, builds the scratch images, and prints the `shotgun` commands to run in a herdr pane. Idempotent.

### Q1 findings — `spikes/herdr-interface/findings.md`

Creates the findings file with a header (date, herdr version, host agent versions, image digests) and the Q1 section.

---

## Tests

- Setup is repeatable: `bash -n spikes/herdr-interface/probe/setup.sh` passes and running it twice leaves one repo and no error.
- Hint check: for each agent, the row records detection both with and without the hint set on the host-side `shotgun` process.
- Failure path: if an agent will not install or log in inside the sandbox, the section names the failing step and the output rather than omitting the agent.
- CLI/acceptance: `herdr agent list` run while a session is up shows the pane and a state.
- Integration: `SHOTGUN_INTEGRATION=1` image build succeeds so a real launch is possible.

---

## Deployment

Not applicable — spike output only; nothing ships and no product file changes.
