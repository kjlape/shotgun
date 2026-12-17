---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 120
axis: workflow step
analogue: none (team norm not established)
pr: ~
commits: ~
---

# Slice 06 — Run the Launch Through the Backend

**Depends on:** 01-choose-the-backend-on-the-host
**Parallel with:** 02, 03, 04, 05

**Job:** When a developer adds a second backend, the CLI's launch path (prepare the image, hand in the key copy, bring up egress, run the sandbox, classify how it ended) asks only the plan's backend, so a new backend plugs in without touching the CLI. Observed via a before/after check: today `exe/shotgun` calls `Runner`, `Egress.start/pin/stop`, `Images.build/ensure_pulled` and `KeyTransport` directly (`:255-478`); afterwards `rg 'Runner\.|Egress\.(start|pin|stop)|Images\.(build|ensure_pulled)|KeyTransport' exe/shotgun` has no hit outside `stop`/`clean`/`signing` (03/04's), and the lifecycle CLI tests pass unmodified.

**Done when:**
- The `rg` above shows no hit in `launch_plan`, `run_session`, `attended_run` or `run_with_topology_review`. `with_signing_key`, `with_egress`, `resolve_image` and `pin_image` are gone from `exe/shotgun`, and their bodies now live in `Backend::Podman`.
- With fake podman, a launch issues the same podman commands in the same order as today: secret create → network create → proxy run → `run --name … --cidfile …` → proxy rm → network rm → secret rm. `cli_lifecycle_test.rb`, `cli_state_test.rb`, `supervisor_state_test.rb` and `cli_signing_launch_test.rb` pass with their assertions unmodified. That includes the `started` event's `container`/`container_id` and the `podman run exited 125` message (D7).
- `SHOTGUN_INTEGRATION=1 bundle exec rake` passes, including `egress_integration_test.rb`, `signing_acceptance_integration_test.rb`, `cli_image_integration_test.rb` and `unattended_acceptance_integration_test.rb`.

Implements D2 (launch half), D7 (fields and message kept), D12, D14. Covers Q1 rows 14–16, 43–45, 47, 60, 61, 64–67 and S4, S12. Judgment call (00-overview Slice Audit): the launch-time patches stay Podman's own steps behind the backend. They don't become `render` inputs.

---

## Deliverables

### Podman launch-time steps — `lib/shotgun/backend/podman/run.rb` (fills 01's stub)

Imperative shell. These are bodies moved from the CLI, unchanged.

```ruby
module Shotgun::Backend::Podman
  def self.sandbox_name -> String                                   # Shotgun::Runner.container_name
  # before the claim: pull a named image, or build+verify the approved containerfile and pin its id into argv
  def self.prepare_image(plan) -> Array<String>                     # today's CLI.resolve_image + pin_image (exe/shotgun:434-478); dry run: plan.argv
  # after the claim, around the run: key copy, then egress (same nesting as run_session today, S12)
  def self.with_session_resources(plan, id, argv) { |argv| } -> block value
    # signing && !dry run: KeyTransport.with_session(key_transport, id, plan.signing, repo: plan.repo_dir) { … }
    # egress on && !dry run: proxy = Egress.start(plan.egress, image: Launch::DEFAULT_IMAGE); yield Egress.pin(argv, proxy.address); ensure Egress.stop(proxy) warnings
  def self.run(argv, name:, cidfile:, info:) -> Integer             # Shotgun::Runner.run(argv, name:, cidfile:, info:)
  def self.classify(status, stop:, interrupted:) -> [reason, code]  # Shotgun::Lifecycle.classify
  def self.launch_failed_message(status) -> "podman run exited #{status}"   # D7 wording
end
```

### CLI launch path — `exe/shotgun`

- `launch_plan` (`:255-279`): `argv = plan.backend.prepare_image(plan)`; `container = plan.backend.sandbox_name`. The rest is unchanged. (`launch_fields(plan, container:)` is 03's: it records `container` and the `backend` object from the same name.)
- `run_session` (`:297-320`): `plan.backend.with_session_resources(plan, id, argv) do |argv| … end` replaces `with_signing_key { with_egress { … } }`. The rescues of `SigningRefused` and `Shotgun::Error` are unchanged.
- `attended_run` (`:325-360`): `plan.backend.classify(...)`, and `message: (plan.backend.launch_failed_message(status) if reason == "launch_failed")`. The `started` event keys stay `container`/`container_id` (D7).
- `run_with_topology_review` (`:455-465`): `plan.backend.run(argv, **runner)`. The `SHOTGUN_NO_LAUNCH` path still reaches `Runner.run`'s dry-run print through Podman's `run`, so the `would run:` line is unchanged.
- Delete `with_signing_key` (`:392-398`), `with_egress` (`:408-420`), `resolve_image` (`:434-450`) and `pin_image` (`:474-478`). No test calls them (`rg 'CLI\.(pin_image|resolve_image|with_egress|with_signing_key)' test` is empty). Their doc comments move with the bodies.

`lib/shotgun/runner.rb`, `egress.rb`, `images.rb`, `key_transport.rb` and `lifecycle.rb` are **not edited**.

---

## Tests

- `test/shotgun/backend_podman_run_test.rb` (new):
  - `prepare_image` returns `plan.argv` under `SHOTGUN_NO_LAUNCH`, and pins a built id into the tag's slot (stubbed `Images.build`).
  - `with_session_resources` under `SHOTGUN_NO_LAUNCH` yields argv unchanged and creates nothing.
  - With egress on (stubbed `Egress.start/stop`), it yields the pinned argv and stops the proxy when the block raises.
  - With signing (fake `podman:` runner via the transport), the secret is created before the block and removed after it.
  - `classify(125, stop: nil, interrupted: false) == ["launch_failed", 3]`.
  - `launch_failed_message(125) == "podman run exited 125"`.
- **Gate (unmodified, must stay green):** `runner_test.rb`, `cli_lifecycle_test.rb` (incl. `:317-327` egress bring-up and a stop before the container), `cli_state_test.rb`, `supervisor_state_test.rb`, `cli_signing_launch_test.rb` (`:173` exact `secret create` argv), `cli_containerfile_test.rb`, `images_test.rb`, `images_verify_test.rb`, `egress_test.rb`, `key_transport_test.rb`, `lifecycle_test.rb`, plus the full list in 00-overview. Integration: all of `SHOTGUN_INTEGRATION=1 bundle exec rake`.

---

## Deployment

Not applicable: the same podman commands, in the same order.
