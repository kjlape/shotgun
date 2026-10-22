# `SessionTest` and `WorkspaceStatusTest` fail intermittently

**Severity:** annoyance · **Where:** `test/shotgun/session_test.rb:90`, `test/shotgun/workspace_status_test.rb:105`
**Estimated effort:** dime
**Estimated value:** dollar

Two unit tests fail now and then and pass on rerun, with no code change in between:
- `SessionTest#test_pending_after_a_refused_delivery`
- `WorkspaceStatusTest#test_split_index`, which fails at `:105` with `Expected false to be truthy`: the dirty check didn't see the change.

**Repro:** run each test alone in a loop with `PATH=/home/linuxbrew/.linuxbrew/bin:$PATH WAYLAND_DISPLAY=wayland-1`:
```sh
for i in $(seq 30); do bundle exec ruby -Itest test/shotgun/session_test.rb -n test_pending_after_a_refused_delivery >/dev/null 2>&1 || echo fail; done
for i in $(seq 30); do bundle exec ruby -Itest test/shotgun/workspace_status_test.rb -n test_split_index >/dev/null 2>&1 || echo fail; done
```
On 2026-10-14, on `cycle/sandbox-image-config` (`97527f2`), this gave 3/30 failures for the session test and 1/30 for `test_split_index`. Builders also hit both during that day's parallel cycle.

**Impact:** a red suite that isn't real erodes trust in a real red. These tests also guard delivery and dirty-workspace detection, so a real regression could be dismissed as "just the flake".

**Fix direction:** both look timing-dependent. `test_split_index` is likely git's racy-index window: a file written in the same timestamp tick as the index can look clean. Backdate the index mtime, or bump the file's mtime past it, in the fixture. For the session test, look for ordering or time dependence in how the records are written and counted.

## Open Questions

- The session test's failure message wasn't captured: 40 more runs didn't reproduce it. Capture it before fixing.
- `test_split_index`: confirmed as a real product bug, not a fixture issue. See [copied-index-hides-racy-same-size-edits-from-delivery](copied-index-hides-racy-same-size-edits-from-delivery.md). Fixing that should fix this flake, so don't fix the test by backdating the fixture.

## Decision

Two causes. `WorkspaceStatusTest#test_split_index` was the racy-index bug (see `copied-index-hides-racy-same-size-edits-from-delivery`), fixed in `473def6`: 1/150 failures before, 0/600 after. `SessionTest#test_pending_after_a_refused_delivery` was a test-ordering problem: `Session.all` sorts by `started` at one-second resolution, so records created in the same second tied. The test now passes explicit `started` values derived from each id; product code is unchanged because ties are inherent. 11/150 failures before, 0/400 after.
