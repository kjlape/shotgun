---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 180
axis: operation
analogue: none (team norm not established)
pr: ~
commits: ~
---

# Slice 04 — Deliver and Clean Through the Session's Backend

**Depends on:** 01-choose-the-backend-on-the-host
**Parallel with:** 02, 03, 05, 06

**Job:** When the user delivers or cleans, Shotgun reaches each session's workspace, key copy, network and image tags only through the backend that session was started with. A session whose backend isn't available on this host is refused with D9's message and left untouched. Observed via `shotgun deliver` / `shotgun clean` on a repo holding a record with `"backend" => {"name" => "bwrap"}`: that session is named with D9's message, nothing of it is touched, the others proceed, and the exit is 2.

**Done when:**
- With a fake podman and two ended git-mode records, one podman and one `"bwrap"`, `exe/shotgun deliver <repo>` lands the podman session's branch, prints `shotgun: session <id> was started on backend bwrap, which is not available: <reason>`, leaves the bwrap record undelivered, exits 2, and runs no podman command for the bwrap session. `exe/shotgun clean <repo> --yes` does the same: the bwrap session's record and leftovers are kept. (Per-session refusal follows open question 8(b)'s default.)
- `deliver`, `deliver --clean`, `clean` (repo, `--session`, `--everywhere`) and `signing remove`'s sweep issue the same podman commands as today: the gate tests pass with their assertions unmodified.
- `rg 'Deliver\.mountpoint|Deliver::UNSHARE|Clean\.remove\(|KeyTransport::DEFAULT|podman\.call' exe/shotgun` has no hit, and `lib/shotgun/clean.rb` has no `KeyTransport::DEFAULT`.

Implements D9 (deliver/clean), D11, D2 (clean and sweep half). Rabbit Hole 4 is respected: only Podman's volume version of the workspace exists.

---

## Deliverables

### Podman workspace and leftovers — `lib/shotgun/backend/podman/workspace.rb` (fills 01's stub)

Imperative shell, delegating to the existing modules.

```ruby
module Shotgun::Backend::Podman
  def self.workspace_handle(record) -> String | nil        # record.dig("backend","workspace") || record["volume"] (D8), git mode only
  def self.workspace_path(handle) -> String | nil          # Shotgun::Deliver.mountpoint(handle)
  def self.workspace_reader -> Array<String>               # Shotgun::Deliver::UNSHARE (the wrap: for check_clone, WorkspaceStatus, upload-pack)
  def self.workspace_exists?(handle) -> Boolean            # !workspace_path(handle).nil?
  def self.remove_workspaces(handles, &report)             # Shotgun::Clean.remove(handles, &report)
  def self.network_exists?(name, podman: Shotgun::Clean.method(:podman)) -> Boolean   # ["network", "exists", name]
  def self.orphan_networks(podman: ...) -> Array<String>   # Shotgun::Egress.sweepable(podman:)
  def self.image_tags(podman: ...) -> [[tag, id]]          # today's `podman images --no-trunc --format …` parse (exe/shotgun:935-942)
  def self.execute_cleanup(actions, &report) -> Integer    # Shotgun::Clean.execute(actions, &report)
end
```

### Clean's key-copy removal — `lib/shotgun/clean.rb`

`perform` (`:279`): `Shotgun::Backend::Podman.key_transport.remove(action.target, podman: podman)`, replacing `KeyTransport::DEFAULT`. `execute_cleanup` is Podman's, so it uses Podman's transport. `Clean::Action` and its `--json` form are unchanged.

### CLI — `exe/shotgun`

- `deliver_repo` (`:733-813`): before `running_ids`, run each undelivered record through `Backend.for_session!`. A refused record is added to `failures` with D9's message and stays pending, untouched. Group the rest by backend, and call `Deliver.prepare(repo, group, mountpoint: b.method(:workspace_path), wrap: b.workspace_reader, failures:, held:)` once per group, concatenating `items`/`empty`. With one backend there is one group and one call, the same as today.
- `clean_delivered` (`:709-730`): `b = Backend.for_session!(record)` (refused → counted as failed, kept). `b.workspace_handle(record)`, `b.workspace_exists?`, `b.remove_workspaces([handle])`.
- `clean_plan` (`:876-918`): `Backend.for_session!` per located record. A refused one is reported with D9's message and left out of `entries` (kept, exit 2 via the existing failure path). `volume_exists:` → the record's backend `workspace_exists?`; `network_exists:` → `network_exists?`; secrets → union of `b.key_transport.list` over `Backend.all` that are available.
- `clean_everywhere` (`:925-947`): `orphan_networks` and `image_tags` from each available backend, replacing the direct `podman.call`s. The `image_plan`/`known_tags` logic is unchanged.
- `clean_run` (`:950-1010`): `Shotgun::Clean.execute(actions)` → `Shotgun::Backend::Podman.execute_cleanup(actions)`. Every action this cycle is Podman's. The doc comment says so and names the bwrap pitch for per-backend grouping.
- `signing_sweep_secrets` (`:633-667`): loop over the available `Backend.all`, using each `key_transport.list`/`remove`, instead of `KeyTransport::DEFAULT`. The unavailable-podman warning at `:634-636` keeps its wording.

Unchanged by design: `Deliver.peek_lines`' `podman unshare ls` hint (Q1 row 54) and `Session.volume` naming (row 39, D13). See the 00-overview coverage table.

---

## Tests

- `test/shotgun/backend_podman_workspace_test.rb` (new):
  - `workspace_handle` prefers `backend.workspace`, falls back to `volume`, and is nil outside git mode.
  - `workspace_reader == Deliver::UNSHARE`.
  - `image_tags` parses the same `podman images` output `cli_clean_test.rb` feeds.
  - `network_exists?`/`orphan_networks` issue today's argv through an injected runner.
- `test/shotgun/cli_deliver_clean_backend_test.rb` (new), with fake podman on PATH as in `cli_clean_test.rb`:
  - Deliver with one podman and one `"bwrap"` record: the podman one delivers, the bwrap one is refused with D9's message, exit 2, record unchanged, and no fake podman call names its volume.
  - `clean --yes`: same outcome.
  - `clean --everywhere --dry-run` lists today's orphan networks and tags.
- **Gate (unmodified, must stay green):** `deliver_test.rb` (incl. `:227-236` shared lookup failure), `workspace_status_test.rb`, `clean_test.rb` (`:306-337` volume removal and "not installed"), `cli_clean_test.rb`, `cli_deliver_test.rb`, `cli_signing_test.rb` (remove's sweep), `key_transport_test.rb`, plus the full list in 00-overview. Integration: `deliver_integration_test.rb`, `clean_integration_test.rb`.

---

## Deployment

Not applicable. With podman available, deliver and clean behave as today. Refusal applies only to records naming an unavailable backend (and, per open question 8(a), to podman when it is missing).
