---
status: completed
completed: 2026-09-26
audited: ~
wave: 4
---

# Slice 06 — Wire the full `shotgun <repo>` command

**Depends on:** 01-detect-profile, 02-override-file, 03-repo-profile-launch, 04-compose-nested-engine, 05-gui-wayland-profiles
**Parallel with:** none

**Done when:** `bundle exec rake test` passes end-to-end unit tests over the resolve-and-plan pipeline; the transcript from the pitch reproduces against a fixture repo (`detected profile:` / `mounting:` / `agent state:` / `approvals: off` / `launching agent…` lines in order); with `SHOTGUN_INTEGRATION=1`, `exe/shotgun ~/dev/fixture` launches the agent in the correct profile for each of four fixtures (one per profile) with no manual flags; every failure path exits non-zero with a single actionable message.

---

## Deliverables

### Resolve-and-plan pipeline — `lib/shotgun/plan.rb`

Functional core: the single entry point the CLI uses. Sequences scan → detect → override → path validation → argv assembly, returning a plan (argv + human summary lines) or raising an error. This is where profile dispatch lives.

```ruby
Plan = Struct.new(:profile, :argv, :summary, keyword_init: true)

class Shotgun::Plan
  # Runs: Scan.repo_facts → Profile.detect → Override.load → Override.resolve
  # → Paths.expand_and_validate → dispatch to Launch.podman_args /
  # ComposeLaunch.compose_args / GUILaunch.gui_args / ComposeLaunch.gui_compose_args
  # → builds summary lines in pitch order.
  # @param repo_dir [String]  @param args [Array<String>] argv to run inside
  # @return [Plan]
  # @raise [Shotgun::Error] on any validation failure
  def self.for(repo_dir, args); end
end
```

### CLI final shape — `exe/shotgun`

`shotgun <repo> [args…]` becomes the default (no subcommand): resolve plan, print summary lines, exec. Subcommands `detect` (print resolved profile only) and `run` (plan + explicit argv, kept for tests) remain. Exit codes: 0 success, 2 usage/validation, 3 runtime (podman failed) — podman's own message is surfaced, not swallowed.

```ruby
plan = Shotgun::Plan.for(repo_dir, args) # rescue Shotgun::Error → exit 2
plan.summary.each { |line| puts line }
exit Shotgun::Runner.run(plan.argv) rescue exit(3)
```

### Acceptance fixtures — `test/fixtures/`

Four fixture repo trees (repo / compose / gui / gui-compose, plus one with a `.pi-sandbox` pin and one with a bad override) used by both unit and integration tests.

---

## Tests

- `Shotgun::Plan.for` produces the right profile and argv shape for all four fixtures plus the override-pinned fixture (table test)
- `Shotgun::Plan.for` summary lines appear in the pitch's order and include the mounting/agent-state values actually used in `argv` (consistency test)
- `Shotgun::Plan.for` propagates override errors (bad `.pi-sandbox`) and path-validation errors with messages that name the offending path
- CLI (via `Open3`): `exe/shotgun <fixture>` prints the pitch transcript exactly (snapshot-style test on fixture output) and `exe/shotgun <bad-override-fixture>` exits 2 with the parser message
- Integration (`SHOTGUN_INTEGRATION=1`): each of the four fixtures launches and reaches a working state — repo: agent echo exits 0; compose: nested service port reachable; gui: window client connects to compositor; gui-compose: both; exit code of podman propagates through `exe/shotgun`
