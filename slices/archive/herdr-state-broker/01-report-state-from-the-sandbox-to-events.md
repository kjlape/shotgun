---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 190
axis: none
analogue: none (team norm not established)
pr: ~
commits: e054222
---

# Slice 01 — Report state from the sandbox to events

**Depends on:** none
**Parallel with:** none

**Job:** When a supervisor launches a session with `--events`, it can see what the agent says it is doing (`working`, `blocked`, `idle`) as `state` events, observed via the events file after a sandboxed `shotgun-state working`.

**Done when:** a real launch `shotgun --events <f> <repo> -- sh -c 'sh /opt/shotgun/state/shotgun-state working; sh /opt/shotgun/state/shotgun-state idle'` writes `{"event":"state","state":"working","source":"agent",…}` then `idle` before `exit`; garbage, oversized and flooding lines produce no extra events (latest state still delivered); without `--events` (and outside herdr) the argv has no state mount and nothing extra runs; the per-session dir is removed after the session.

---

## Deliverables

### State dir check — `lib/shotgun/paths.rb`

`Paths.state_dir(id)` creates and vets `~/.local/state/shotgun/agent-state/<id>/` (0700, owned, no symlink anywhere on its path, not $HOME/ancestor, never holding `$HERDR_SOCKET_PATH`); `.local/state/shotgun` joins `PROTECTED_DIRS` so `.pi-sandbox` cannot reach other sessions' channels.

### Broker — `lib/shotgun/state_broker.rb`

Functional core (`STATES`, `parse` lines with a 16-byte cap, a coalescing limiter, the `shotgun-state` sh helper text, `args` for the read-only mount and `SHOTGUN_STATE` env) plus the shell (`open` makes the FIFO and helper; a reader thread drains it and calls sinks; `close` flushes, joins, removes the dir).

### Launch argv — `lib/shotgun/launch.rb`, `lib/shotgun/plan.rb`

`RepoLaunch#state` (the host dir or nil) adds `-v <dir>:/opt/shotgun/state:ro` to the base argv, so every profile carries it; `Plan.for(state:)` sets it and records `plan.state_dir`; a summary line names it.

### CLI — `exe/shotgun`

Turns the channel on when `--events` is given; opens the broker after claim (id swaps follow), emits `state` events, closes it after the run.

### Docs — `docs/profiles.md`

What the sandbox can reach: one write-only FIFO for its own session's state.

---

## Tests

- `state_broker_test.rb`: parse accepts the three states only, drops >16-byte and partial lines; limiter coalesces a flood to the latest; reader over a real FIFO emits events and survives garbage.
- `paths_test.rb`: state_dir refuses a symlinked root, a dir containing the herdr socket, and `.pi-sandbox` `~/.local/state/shotgun`.
- `cli_state_test.rb`: dry run with `--events` shows the mount and env; without it, none.
- `state_broker_integration_test.rb`: real launch reports `working`/`idle`; garbage/oversize/flood dropped; dir removed.

---

## Deployment

Not applicable — local CLI; off unless `--events` (or herdr, slice 02) is used.
