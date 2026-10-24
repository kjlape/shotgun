# No test proves a sandbox cannot reach a supervisor's state

**Severity:** low · **Where:** `lib/shotgun/paths.rb`, `test/shotgun/paths_test.rb`

The fleetd roadmap lists "no path to supervisor state" as a P1 bug-first repro that ships with headless launch mode. Headless launch shipped without it. Nothing today asserts that a launched sandbox cannot see a supervisor's config dir, key store or control sockets (for example `~/.config/fleetd`). Per the hard rule the sandbox never gets `$HOME`, so this should already hold. It is unproven by a test.

**Repro:** write a test that builds the `podman run` argv for a repo with a stand-in supervisor directory (a fake `~/.config/<supervisor>` with a key file and a socket path) and asserts no mount, whitelist entry or forwarded config exposes it, for every profile and for a headless launch. It should also assert that a `.pi-sandbox` `~/…` path pointing at the stand-in is refused or needs approval.

**Impact:** an unverified guarantee the fleetd integration relies on. No known escape.

**Fix direction:** a test-only change in `paths_test.rb` (or a small new test file); touch `paths.rb` only if the test finds a real hole. Source: [fleetd-integration-roadmap.md](../enhancements/fleetd-integration-roadmap.md), "Bug-first repros" item 1.
