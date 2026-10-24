# Machine-readable launch and session lifecycle

**Priority:** P1 (gets the fleetd integration working; see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/cli.rb`, `lib/shotgun/session.rb`, `lib/shotgun/runner.rb`

**Scenario:** a supervisor starts several sandboxes and needs to know which is which, whether each is still running, how it ended, and how to stop it. Today the answers are human-oriented output.

**Proposal:**
- JSON output on launch: session id, container id, volume name, branch name, profile, mounts, exit status.
- List sessions with their state; stop/kill by session id.
- Stable exit codes: approval needed, validation refused, podman failure, agent exited. The approval-needed code is shared with [headless-launch-mode.md](archive/headless-launch-mode.md).
- The caller may supply the session id, so a supervisor can correlate sessions with its own records.

**Tests:** JSON shape and exit codes under `cli_*_test.rb`; a caller-supplied id appears in the volume name, branch name and listing; a duplicate id is refused.

**Open questions:**
- Who mints session ids. Caller-settable preferred, with Shotgun generating one when omitted.
- Whether stop/kill need to work on sessions started by an earlier shotgun process (needs durable state, not just the live process).
