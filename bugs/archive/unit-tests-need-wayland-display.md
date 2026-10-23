# Two unit tests fail unless `WAYLAND_DISPLAY` is set

**Severity:** papercut · **Where:** `test/shotgun/plan_test.rb:8`, `test/shotgun/cli_approval_test.rb:47`
**Estimated effort:** penny
**Estimated value:** dime

`PlanTest#test_profile_table` and `CliApprovalTest#test_saved_approval_launches_without_asking` reach the `gui` profile's Wayland check. Without `WAYLAND_DISPLAY` in the environment they fail with `gui profile: WAYLAND_DISPLAY is not set`.

**Repro:** `env -u WAYLAND_DISPLAY bundle exec rake` gives 1 failure (`cli_approval_test.rb:58`) and 1 error (`PlanTest#test_profile_table`). With `WAYLAND_DISPLAY=wayland-1` (this host's socket), there are none. Confirmed on `cycle/sandbox-image-config` at `97527f2`.

**Impact:** the documented `bundle exec rake` fails in a headless shell (CI, agent shells, ssh), even though the unit suite isn't meant to need a compositor.

**Fix direction:** have these tests set `WAYLAND_DISPLAY` (and `XDG_RUNTIME_DIR`, if it is checked) to a fixture socket path, or stub the check the way other gui unit tests do.

## Decision

Fixed on `cycle/git-escape-hardening` (bddeb22). The two tests now set a fake `WAYLAND_DISPLAY`/`XDG_RUNTIME_DIR` themselves. Verified: the unit suite passes with `WAYLAND_DISPLAY` both unset and set.
