# Run and deliver integration tests move Podman's store through a temporary `HOME`

**Severity:** annoyance · **Where:** `test/shotgun/run_integration_test.rb:120`, `test/shotgun/deliver_integration_test.rb:37`
**Estimated effort:** dime
**Estimated value:** dollar

These tests give the CLI `{"HOME" => home}` to isolate host state. The real Podman the CLI launches inherits that `HOME` too. With `XDG_DATA_HOME` unset, rootless Podman then opens a fresh image store under the tmpdir. The prebuilt `localhost/shotgun-agent:latest` is not in that store, so Podman tries to pull it from `localhost` and the launch fails. This is the same defect as REVIEW.md finding 4, which was fixed only in `cli_image_integration_test.rb`.

**Repro:**
```sh
env -u XDG_DATA_HOME SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest \
  -e 'require "./test/shotgun/run_integration_test"; require "./test/shotgun/deliver_integration_test"'
```
This gives 9 runs and 5 failures, both on `master` (`d58078d`) and on `cycle/sandbox-image-config`. Each failing launch logs `pinging container registry localhost: ... dial tcp [::1]:443: connect: connection refused`. The failing tests:
- `test_git_mode_commits_land_in_the_session_volume_only`
- `test_deliver_lands_a_sandbox_commit_as_a_host_branch`
- `test_dirty_volumes_block_the_batch_until_resolved`
- `test_inspection_runs_nothing_from_hostile_clones`
- `test_deliver_waits_for_a_running_session_to_end`, which reports `timed out waiting for session container`

All of them pass when `XDG_DATA_HOME` is set explicitly.

**Impact:** the git-mode and deliver acceptance tests fail in the documented clean test environment unless the developer happens to export `XDG_DATA_HOME`. Any volumes or containers created under the temporary store also escape the helper's teardown, which runs Podman under the real `HOME`.

**Fix direction:** pass `podman_engine_env` (`test/integration_helper.rb`, added for finding 4) together with `HOME` on each CLI invocation at the lines above (`run_integration_test.rb:120`; `deliver_integration_test.rb:37, 42, 58, 80, 94, 106, 136, 153, 200, 216, 247`). Then rerun with `XDG_DATA_HOME` unset.

## Decision

Fixed in `9746748`. All 12 CLI invocations in `run_integration_test.rb` and `deliver_integration_test.rb` now pass `podman_engine_env` along with `HOME`. With `XDG_DATA_HOME` unset, the repro above went from 9 runs and 5 failures to 9 runs and 0 failures, and Podman no longer tries to pull from the `localhost` registry.
