# No test proves a sandbox cannot reach a supervisor's state

**Severity:** low · **Where:** `lib/shotgun/paths.rb`, `test/shotgun/paths_test.rb`

The fleetd roadmap lists "no path to supervisor state" as a P1 bug-first repro that ships with headless launch mode. Headless launch shipped without it. Nothing today asserts that a launched sandbox cannot see a supervisor's config dir, key store or control sockets (for example `~/.config/fleetd`). Per the hard rule the sandbox never gets `$HOME`, so this should already hold. It is unproven by a test.

**Repro:** write a test that builds the `podman run` argv for a repo with a stand-in supervisor directory (a fake `~/.config/<supervisor>` with a key file and a socket path) and asserts no mount, whitelist entry or forwarded config exposes it, for every profile and for a headless launch. It should also assert that a `.pi-sandbox` `~/…` path pointing at the stand-in is refused or needs approval.

**Impact:** an unverified guarantee the fleetd integration relies on. No known escape.

**Fix direction:** a test-only change in `paths_test.rb` (or a small new test file); touch `paths.rb` only if the test finds a real hole. Source: [fleetd-integration-roadmap.md](../enhancements/fleetd-integration-roadmap.md), "Bug-first repros" item 1.

## Decision

Closed 2026-12-05 on `cycle/unattended-app-readiness` with a test-only change (D11 of the [unattended app readiness roadmap](../../enhancements/unattended-app-readiness-roadmap.md)); the test found no hole, so `paths.rb` is unchanged. `test/shotgun/supervisor_state_test.rb` points `$HOME` and `XDG_RUNTIME_DIR` at a tmpdir holding stand-ins for a supervisor's state: `~/.config/runner` (key file and a listening socket), `~/.local/state/runner`, `~/.config/fleetd`, herdr's `~/.config/herdr` and `~/.local/state/herdr` sockets, and a `herdr.sock` in the runtime dir. It asserts:

- the argv of every profile (`repo`, `compose`, `gui`, `gui-compose`), of git mode, and of headless launches (`--headless` with `SHOTGUN_NO_LAUNCH`) has no bind source that is, sits in or contains a stand-in, never mounts `$HOME`, and names no stand-in anywhere (env values included), while the harness forward still happens;
- the `gui` profile binds only the Wayland socket out of the runtime dir, not the dir;
- a `.pi-sandbox` entry for herdr's dirs, a socket under them, an ancestor (`~/.config`, `~/.local/state`) or a symlink to them is refused as a protected path (exit 2);
- an entry for `~/.config/runner`, `~/.local/state/runner` or `~/.config/fleetd` is an approval request, and a headless launch aborts on it (exit 75, `request_not_approved`) without saving anything.

Known limit, by design: Shotgun names only herdr in `Paths::PROTECTED_DIRS`. Other supervisors' dirs (a workflow runner's, fleetd's) stay out because nothing under `$HOME` is mounted without the user's approval, not because they are refused outright; a user can still approve one interactively. Protecting them by name would make Shotgun know about a specific supervisor, which the readiness roadmap's design rule rules out.
