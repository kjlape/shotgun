# Per-launch resource limits

**Priority:** P3, hardening, deliberately behind the minimal integration (see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/launch.rb` (podman argv)

**Scenario:** an unattended agent runs away (fork bomb, memory leak, disk fill) and starves the host or other sessions.

**Proposal:** per-launch CPU, memory, pids and disk caps as podman flags, with defaults for headless mode.

**Tests:** the argv carries the flags; an integration launch that exceeds a cap is contained without affecting the host or another session (repro in `bugs/` first).

**Open questions:** per-session defaults depend on host sizing; start with explicit flags and no default outside headless.
