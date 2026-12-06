---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 120
axis: operation
analogue: none (team norm not established)
pr: ~
commits: ~
---

# Slice 03 — Stop and List Sessions by Their Backend

**Depends on:** 01-choose-the-backend-on-the-host
**Parallel with:** 02, 04, 05, 06

**Job:** When the user or a supervisor lists, stops or kills a session, Shotgun names the backend the session was started with and acts through it, never through the current default. Observed via `shotgun sessions` (BACKEND column), the record and `launch` event (`backend` object), and `shotgun stop <id>` on a session whose recorded backend isn't available (exit 2, D9 message, nothing touched).

**Done when:**
- A dry-run launch writes a record with `"backend" => {"name" => "podman", "sandbox" => <container name>, "workspace" => nil}`. In git mode, `workspace` equals `volume`. The `launch` event carries the same object. After an id redraw (`Session.claim`), `backend.workspace` follows the new `volume`. The keys `container`, `volume` and `state_volume` are unchanged (D7).
- `exe/shotgun sessions` prints a header matching `ID STATE MODE PROFILE BACKEND AGENT EXIT STARTED REPO` (open question 7), and a record written before this cycle reads `podman` (D8).
- `exe/shotgun stop <id>` on a record with `"backend" => {"name" => "bwrap"}` exits 2 with `session <id> was started on backend bwrap, which is not available: <reason>`, writes no `<id>.stop`, and runs no podman (fake log empty) (D9).
- With fake podman, stop/kill/launcher-gone cleanup issue exactly the podman commands they do today: `cli_lifecycle_test.rb` and `cli_signing_launch_test.rb` pass with their assertions unmodified.
- `rg 'KeyTransport::DEFAULT|Lifecycle\.(containers|signal)|lc\.(containers|signal)' exe/shotgun` shows no hit in `stop`/`cleanup_session`.

Implements D7, D8, D9 (stop/kill), D19 (column). The open-question-8(a) default decides whether a missing podman counts as unavailable for `stop`.

---

## Deliverables

### Podman process lifecycle — `lib/shotgun/backend/podman/processes.rb` (fills 01's stub)

Imperative shell. It delegates to the existing podman code, so the gate tests on that code stay as they are.

```ruby
module Shotgun::Backend::Podman
  def self.running_session_ids -> Array<String>       # today's Session.running_ids body (session.rb:358-368), moved verbatim
  def self.live_handles(id, podman: Shotgun::Lifecycle.method(:podman)) -> Shotgun::Lifecycle.containers(id, podman:)
  def self.signal(id, handles, mode, podman: Shotgun::Lifecycle.method(:podman)) -> Shotgun::Lifecycle.signal(id, handles, mode, podman:)
  def self.cleanup_after_lost_launcher(record) -> Array<String>   # warnings: key_transport.teardown(id) + Egress.stop(Proxy(network, network))
                                                                  # (today's cleanup_session minus the state dir, exe/shotgun:1129-1145)
end
```

### Running ids through the backends — `lib/shotgun/session.rb`

- `running_ids` (`:358-368`) becomes `Shotgun::Backend.all.flat_map(&:running_session_ids).uniq`. It unions the **registered** backends and raises exactly as today when podman can't be asked, as `session_test.rb:336-348` asserts. The name and signature are unchanged, so every caller stays put (`exe/shotgun:642, :751, :894, :1029`, `plan.rb:157`, `session.rb:310, :326`).
- `reid` (`:240-251`): when `record["backend"].is_a?(Hash)` and git mode, set `renamed["backend"] = record["backend"].merge("workspace" => volume(repo, id))`.

### Record and event field — `lib/shotgun/lifecycle.rb`

`launch_fields` (`:110-135`) adds `"backend" => plan.backend.record(sandbox: container, workspace: plan.session&.fetch("volume"))`. The `launch` event already merges the claimed record (`exe/shotgun:276`).

### CLI — `exe/shotgun`

- `sessions` (`:1016-1052`): add a `Shotgun::Backend.name_of(e)` column after PROFILE and `BACKEND` to the header row.
- `stop` (`:1069-1125`): after `Session.find`, `backend = Shotgun::Backend.for_session!(record)`. Rescue `Backend::Unavailable` → `warn "shotgun: #{e.message}"`, `return Shotgun::Lifecycle::EXIT_REFUSED`, before `request_stop`. Then `lc.containers(id)` → `backend.live_handles(id)` (both call sites, `:1084` and `:1096`) and `lc.signal` → `backend.signal` (`:1100`). Pass `backend` to `cleanup_session`.
- `cleanup_session(record, backend)` (`:1129-1145`): `backend.cleanup_after_lost_launcher(record).each { |l| warn l }`, then the agent-state dir removal stays as it is. That dir is Shotgun's own host path, not the backend's.

---

## Tests

- `test/shotgun/backend_podman_processes_test.rb` (new):
  - `live_handles`/`signal` with an injected fake runner issue the same argv `lifecycle_test.rb` pins (`ps -q --filter label=shotgun.session=<id>`, `stop --time 5 …`, `kill --signal KILL …`).
  - `cleanup_after_lost_launcher` on a record with an egress network and a signing session issues `secret rm shotgun-signing-<id>`, `rm -f --time 0 <net>` and `network rm -f <net>`, through PATH fakes as in `cli_lifecycle_test.rb:237-240`.
  - `running_session_ids` parses the label output.
- `test/shotgun/cli_session_backend_test.rb` (new):
  - A dry-run launch (plain and `--git`) writes the `backend` object.
  - An id redraw keeps `backend.workspace == volume`.
  - `sessions` lists an old record (no `backend`) as `podman`.
  - `stop`/`kill` on a `"bwrap"` record: exit 2, D9 message, no `.stop`, empty fake log.
  - `stop` on a podman record works as today.
- Expected-output update (pitch-requested, not gate): `cli_lifecycle_test.rb:216` header regex gains `BACKEND +` after `PROFILE +`.
- **Gate (unmodified, must stay green):** `lifecycle_test.rb`, `session_test.rb` (`running_ids` argv and errors), `cli_lifecycle_test.rb` (stop/kill/launcher-gone logs, `:237-275`), `cli_state_test.rb`, `supervisor_state_test.rb`, `cli_signing_launch_test.rb` (secret rm on stop), plus the full list in 00-overview. Integration: `lifecycle_integration_test.rb`.

---

## Deployment

Not applicable. Records are only added to. A pre-cycle record is read as podman and never rewritten (D8).
