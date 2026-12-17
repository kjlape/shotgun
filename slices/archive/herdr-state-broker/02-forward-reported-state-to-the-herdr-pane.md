---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 100
axis: entry method (herdr pane vs --events)
analogue: none (team norm not established)
pr: ~
commits: 7742f0c
---

# Slice 02 — Forward reported state to the herdr pane

**Depends on:** 01-report-state-from-the-sandbox-to-events
**Parallel with:** none

**Job:** When a user launches a session from a herdr pane, herdr receives the agent's reported state for exactly that pane, observed via a fake herdr socket receiving `pane.report_agent` with the launcher's `HERDR_PANE_ID`.

**Done when:** with `HERDR_ENV=1`, `HERDR_SOCKET_PATH=<fake>`, `HERDR_PANE_ID=<p>` on the launcher, a sandboxed `shotgun-state working` reaches the fake socket as `{"method":"pane.report_agent","params":{"pane_id":"<p>","source":"shotgun","agent":"<agent>","state":"working","seq":…}}`, and `pane.release_agent` follows when the session ends; the channel turns on in herdr without `--events`; no `HERDR_*` variable or the socket path appears in the argv, and the sandbox cannot see the socket.

---

## Deliverables

### Herdr client — `lib/shotgun/state_broker.rb`

`Herdr.detect(env)` → target or nil; pure request builders for `report`/`release`; a best-effort client (0.5 s timeouts, one response line, errors ignored).

### CLI — `exe/shotgun`

Channel on when herdr is detected or `--events` given; herdr sink added; release on close.

### Tests helper — `test/test_helper.rb`

Deletes `HERDR_*` from the environment for the whole run so no test reaches a real pane.

---

## Tests

- `state_broker_test.rb`: detect needs all three vars; request JSON shape; client against a fake UNIX server; a dead socket doesn't raise.
- `cli_state_test.rb`: herdr env turns the mount on without `--events`; argv carries no `HERDR_`/socket path.
- Integration: fake herdr socket gets the tagged report and the release; `ls`/`test -S` of the socket path inside the sandbox fails.

---

## Deployment

Not applicable — local CLI; only active in a herdr pane.
