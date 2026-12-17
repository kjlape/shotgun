---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 180
axis: none
analogue: none (team norm not established)
pr: ~
commits: ~
---

# Slice 01 — Choose the Backend on the Host

**Depends on:** none
**Parallel with:** none (wave 1)

**Job:** When the user launches a repo, they see which backend runs it, `--backend` picks it from the host, an unknown name is refused, and a host without the backend fails before anything is asked or written. Observed via `SHOTGUN_NO_LAUNCH=1 exe/shotgun --backend podman <repo> sh` (summary line `backend: podman (rootless)`), `exe/shotgun --backend bwrap <repo>` (exit 2) and a launch with no podman on PATH (exit 3, no prompt, no record).

**Done when:**
- `SHOTGUN_NO_LAUNCH=1 exe/shotgun test/fixtures/plain-repo sh` and the same with `--backend podman` both print `backend: podman (rootless)` as the second stdout line. Their `would run:` lines are byte-identical to each other and to today's.
- `exe/shotgun --backend bwrap test/fixtures/plain-repo` exits 2, stderr starts `shotgun: unknown backend "bwrap" (available: podman)`, and no session record exists. With `--events`, the exit event has `reason: "refused"`.
- With PATH lacking `podman` (and no `SHOTGUN_NO_LAUNCH`), a launch of a repo whose `.pi-sandbox` needs approval exits 3, prints `shotgun: backend podman is not available: podman is not installed`, prints no approval prompt, and leaves no session record. With `--events`, the exit event has `reason: "launch_failed"`. (The exit code and the dry-run skip follow open question 2's default.)
- `.pi-sandbox` with `backend = "podman"` is refused as an unknown key (D15). This already holds and gets a test.
- `bundle exec rake` passes. The D14 gate is unmodified; the only test edits are the expected-summary updates in `plan_test.rb:45-59` and `:110-111`.

Implements D2 (planning half), D3 (declared), D8/D9 (the helper), D15, D17, D19 (summary half).

---

## Deliverables

### Backend registry — `lib/shotgun/backend.rb` (new)

Functional core. It holds the list of backends, the guarantee vocabulary and the record rule. Nothing here shells out except `available!`, through the backend's own `availability`.

```ruby
module Shotgun::Backend
  DEFAULT = "podman"
  # D3, in this order everywhere (refusals, `shotgun backends`, docs).
  # id => phrase as the pitch's `shotgun backends` example prints it
  GUARANTEES = {repo_only_writes: "repo-only writes", ro_host_repo: "read-only host repo (git mode)",
                secret_masking: "secret masking", egress_allowlist: "egress allowlist",
                resource_limits: "resource limits", uid_remap: "uid remap", image_contract: "image contract",
                nested_engine: "nested engine (compose)", gui_socket: "gui socket", no_host_env: "no host env",
                isolation: "process/network/keyring isolation", signing_key_delivery: "signing key delivery"}.freeze
  Availability = Struct.new(:ok, :reason, :version, keyword_init: true)
  class Unavailable < Shotgun::Error; end

  def self.registry -> {"podman" => Podman}            # the only entry (D15, D21)
  def self.all -> [Podman]
  def self.fetch!(name) -> backend                      # raise Shotgun::Error, %(unknown backend "#{name}" (available: #{registry.keys.join(", ")}))
  def self.available!(backend) -> backend               # raise Unavailable, "backend #{backend::NAME} is not available: #{reason}" (D17)
  def self.name_of(record) -> String                    # record.dig("backend", "name") || DEFAULT (D8), no availability check
  def self.for_session!(record) -> backend              # name_of → registry, then availability; raise Unavailable,
                                                        # "session #{id} was started on backend #{name}, which is not available: #{reason}" (D9);
                                                        # unknown name: reason per open question 8(c)
end
```

### Podman backend identity — `lib/shotgun/backend/podman.rb` (new)

Imperative shell for availability only. Everything else is constant or pure. It ends with `require_relative` of the four companions below.

```ruby
module Shotgun::Backend::Podman
  NAME = "podman"                                       # never def self.name: it would shadow Module#name
  MODE = "rootless"                                     # open question 4: constant, no `podman info`
  def self.label -> "podman (rootless)"
  def self.availability(run: ->(argv) { Open3.capture2e(*argv) }) -> Availability
    # `podman --version` only (already run by Runner; D14). "podman version 6.1.4" → version "6.1";
    # ENOENT → reason "podman is not installed" (Runner's wording); non-zero → "podman --version failed: <out>"
  def self.guarantees -> Shotgun::Backend::GUARANTEES.keys   # all 12 (D3)
  def self.key_transport -> Shotgun::KeyTransport::PodmanSecret   # D2
  def self.record(sandbox:, workspace:) -> {"name" => NAME, "sandbox" => sandbox, "workspace" => workspace}  # D7; used by 03
end
```

### Companion stubs — `lib/shotgun/backend/podman/processes.rb`, `workspace.rb`, `render.rb`, `run.rb` (new)

Each one only reopens `module Shotgun::Backend::Podman`, with a header comment naming its contract group and the slice that fills it (03, 04, 05, 06). These exist so wave-2 Builders never edit `podman.rb`.

### Require — `lib/shotgun.rb`

`require_relative "shotgun/backend"` after `"shotgun/plan"`. `backend.rb` requires `backend/podman`.

### Plan carries the backend — `lib/shotgun/plan.rb`

- `Plan` struct (`:39-42`): add `:backend`.
- `Plan.for` signature (`:155-157`): add `backend: Shotgun::Backend.fetch!(Shotgun::Backend::DEFAULT)`.
- `:185`: `transport = backend.key_transport` (was `KeyTransport::DEFAULT`, D2). The doc comment at `:104` follows.
- Summary (`:280-281`): insert `"backend: #{backend.label}"` right after the profile line (open question 4).
- `Plan.new` (`:312-319`): `backend: backend`.

### CLI flag and pre-plan checks — `exe/shotgun`

- `VALUE_FLAGS` (`:51`): `"--backend" => :backend`. `FLAG_DEFAULTS` (`:58`): `backend: nil`. Both get a doc comment: host-side only (D15).
- `launch_command` (`:107-150`), before `Plan.for`: `backend = Shotgun::Backend.fetch!(opts[:backend] || Shotgun::Backend::DEFAULT)` inside the existing `begin`, so an unknown name takes the `Shotgun::Error` → `refused` path (open question 3). Then `Shotgun::Backend.available!(backend) unless ENV["SHOTGUN_NO_LAUNCH"]`; rescue `Backend::Unavailable` → `warn "shotgun: #{e.message}"`, `finish(events, opts[:session_id], launch_failed(e))` (open question 2). Pass `backend:` to `Plan.for`.
- `LAUNCH_FLAGS` (`:1167`): add `[--backend <name>]`. `help` (`:1182-1200`): `--backend <name>         the sandbox backend (default: podman; available: podman); the host's choice, never .pi-sandbox's`.

---

## Tests

- `test/shotgun/backend_test.rb` (new):
  - `fetch!("podman")` is `Podman`. `fetch!("bwrap")` and `fetch!("")` raise with the exact D15 message.
  - `name_of({})` is `"podman"`, and `name_of({"backend" => {"name" => "x"}})` is `"x"`.
  - `for_session!` on a record naming `"bwrap"` raises `Unavailable` with D9's exact message.
  - `Podman.availability` with an injected `run`: `"podman version 6.1.4\n"`, success → ok, version `"6.1"`; ENOENT → not ok, reason `"podman is not installed"`.
  - `Podman.guarantees == GUARANTEES.keys` (12). `Podman.key_transport == KeyTransport::PodmanSecret`. `Podman.record(sandbox: "shotgun-ab12cd34", workspace: nil)` is the exact hash.
- `test/shotgun/cli_backend_test.rb` (new):
  - The dry run, with and without `--backend podman` and with `--backend=podman`: second stdout line is `backend: podman (rootless)`, and the `would run:` lines are identical.
  - `--backend bwrap`: exit 2, D15 message, no record. With `--events`, the exit event is `reason: "refused"`.
  - PATH without podman (tmp dir holding only `git`/`sh` symlinks, like `test_running_ids_without_podman`), a repo whose `.pi-sandbox` sets `unmask`: exit 3, D17 message, no `[y/N]` on stderr, no record.
  - `.pi-sandbox` `backend = "podman"`: the existing unknown-key refusal (exit 2).
- Expected-output updates (pitch-requested, not gate): `plan_test.rb` `test_summary_order_and_consistency` (`:45-59`) gains the `backend:` line at index 1, and `test_named_image_flows_to_argv_summary_and_plan` (`:110-111`) indexes shift by one.
- **Gate (unmodified, must stay green):** every test listed in 00-overview "The D14 gate", in particular `cli_run_test.rb` (`:29`, would-run argv), `cli_lifecycle_test.rb` and `cli_state_test.rb` (the extra `podman --version` is answered by their fakes) and `runner_test.rb`.

---

## Deployment

Not applicable: a local CLI. Without the flag, behaviour is today's plus one summary line.
