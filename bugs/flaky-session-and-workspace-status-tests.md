# `SessionTest` and `WorkspaceStatusTest` fail intermittently

**Severity:** annoyance · **Where:** `test/shotgun/session_test.rb:90`, `test/shotgun/workspace_status_test.rb:99`

Builders saw these fail intermittently during the 2026-10-14 review-fix cycle. Each passed on rerun, and the failures weren't related to the changes under test:
- `SessionTest#test_pending_after_a_refused_delivery` failed 1 of 6 isolated runs.
- `WorkspaceStatusTest#test_split_index` failed once at `workspace_status_test.rb:105`: the dirty check didn't see the change.

**Repro:** run each test in a loop, e.g. `for i in $(seq 20); do bundle exec ruby -Itest test/shotgun/workspace_status_test.rb -n test_split_index || break; done`.

**Impact:** a red suite that isn't real erodes trust in a real red. These tests also guard delivery and dirty-workspace detection.

**Fix direction:** likely timing. For `test_split_index`, git's racy-index/mtime granularity: a write in the same second as the index isn't seen as dirty. Backdate the index mtime or sleep past the granularity in the fixture. For the session test, look for ordering or time dependence. Confirm both before fixing.
