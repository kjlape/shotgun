# Let the caller forbid profiles in unattended launches

**Priority:** P3, hardening, deliberately behind the minimal integration (see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/plan.rb`, `lib/shotgun/profile.rb`

**Scenario:** a marker file in a repo (a `gtk` dependency, a `compose.yml`) makes detection pick `gui` or `compose` on an unattended launch, mounting the Wayland socket or enabling nested podman with seccomp unconfined and `/dev/fuse`.

**Proposal:**
- The caller can forbid profiles; at minimum `gui` and `gui-compose` (no GUI for unattended agents).
- Decide whether `compose` needs explicit opt-in for unattended launches.

**Tests:** a repo that detects `gui` fails a launch that forbids it, with the validation-refused exit code; a forbidden profile can't be reached by `.pi-sandbox` pinning either.

**Open questions:** whether `compose` is allowed in unattended launches by default. Until this ships, a supervisor should target repos without GUI markers.
