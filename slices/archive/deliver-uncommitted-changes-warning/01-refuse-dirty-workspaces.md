---
status: completed
completed: 2026-10-11
audited: ~
wave: 1
---

# Slice 01 — Refuse Delivery From Dirty Workspaces

**Depends on:** none
**Parallel with:** none

**Done when:** Subprocess tests of `shotgun deliver` exit 2 for a dirty session, including one with no new commits, and leave its JSON record, session index/worktree, host checkout and branches unchanged. A clean session containing only ignored untracked output still delivers normally. A clean session preceding a dirty one is not fetched or marked delivered. Config/helper canaries remain absent, and `bundle exec rake` passes.

---

## Deliverables

### Read-only workspace inspection — `lib/shotgun/workspace_status.rb`

New imperative-shell class that returns a Boolean only after a successful safe Git inspection; failures raise `Shotgun::Error` and cannot masquerade as cleanliness.

```ruby
class Shotgun::WorkspaceStatus
  # Caller must first run Deliver.check_clone with the same wrap.
  # @param clone [String] validated session volume mountpoint
  # @param wrap [Array of String] [] in unit tests, Deliver::UNSHARE in production
  # @return [Boolean] ordinary top-level Git-visible uncommitted work exists
  # @raise [Shotgun::Error] read/spawn/Git/setup/unsupported-format failure
  def self.dirty?(clone, wrap: [])
    # Open3.capture3(*wrap, application_owned_inspector, ..., clone)
    # Successful inspector output is exactly "clean\n" or "dirty\n".
    # Nonzero status, missing executable, or any other output => error.
  end
end
```

Use a disposable trusted Git directory, created and cleaned up within the same wrapped invocation that can read the volume. Do not implement a custom Git index/config parser. Keep the inspector application-owned (an embedded script is sufficient; no session script is executed).

Required implementation boundaries:

1. Copy only necessary inert repository metadata into the temporary directory: HEAD, refs/packed refs, index and split-index backing files when applicable, and local `info/exclude`/`info/attributes`. Read objects from the already-vetted clone using a trusted, explicit alternate or object-directory setting. Copy metadata as regular-file data only: refuse special files rather than letting a FIFO/device stall or redirect a reader; never follow agent-created metadata symlinks. Do **not** copy its config, config.worktree, hooks, remotes, modules, alternates, commondir or cache configuration into the trusted Git context. Reject unsupported formats with a clear inspection error instead of guessing.
2. Isolate Git's global/system config and attributes, clear inherited repository/config/index/alternate overrides, use an explicit trusted gitdir and explicit clone worktree, and disable hooks, fsmonitor (including copied fsmonitor index state), untracked-cache shortcuts, external diff/textconv and optional locking/cache writes. Disable lazy fetching (`GIT_NO_LAZY_FETCH=1`) and protocols in this inspection context; missing objects are errors, not a reason to contact a remote. Do not run Git discovery in the clone. A command-line `core.fsmonitor=false` override alone is not enough: filters, includes and worktree redirects also cross the trust boundary.
3. Read the clone config as data with Git's explicit-file, `--no-includes` parser outside repository discovery if interpretation settings are needed. Bound the initial inert allowlist to repository format/object format, `core.filemode`, `core.symlinks`, `core.ignorecase`, `core.autocrlf`, `core.eol` and `core.safecrlf`, validating their types/values before emitting trusted config. Never apply include paths, core.worktree, core.hooksPath, core.fsmonitor, filter commands/processes, diff helpers, submodule commands or arbitrary config to inspection. Never silently drop settings that determine whether files are ignored or normalized: include/includeIf, config.worktree/unsupported extensions, custom filter definitions, core.attributesFile or core.excludesFile that cannot be interpreted safely are inspection errors, not clean/dirty guesses. Ordinary `.gitignore`, `.gitattributes` and local `info/exclude`/`info/attributes` remain supported data. Avoid growing the allowlist into general Git-config support.
4. Use Git's machine-readable, NUL-delimited top-level status/untracked output with ignored files omitted. Account for staged edits, unstaged edits, deletions, conflict stages and nonignored untracked paths; do not parse filenames by lines. Normal workspace `.gitignore` and copied `info/exclude` are data, not executable configuration.
5. Never recurse into submodules/nested repositories or load their config. If status uses `--ignore-submodules=all`, additionally compare HEAD against the copied index with a no-helper cached raw diff so staged gitlink additions/updates/deletions still count. Nested worktree dirtiness alone is outside scope.
6. Run with stdin closed. Capture stderr rather than streaming agent-controlled bytes to the terminal. Leave original index bytes, shared index files, worktree contents, `.git/config` and hooks unchanged; cleanup only application-created temporary inspection files even on failure.

The exact temporary-directory script internals are private. Keep this a small inspector, not a general Git abstraction, container engine or recovery tool. Existing clones produced by `Session.setup_command` must remain supported.

### Require the inspector — `lib/shotgun.rb`

Require the new class before `shotgun/deliver`; no new command or user-facing configuration.

```ruby
require_relative "shotgun/workspace_status"
require_relative "shotgun/deliver"
```

### Block before preparing commits — `lib/shotgun/deliver.rb`

Extend the existing delivery orchestrator with a preflight over the eligible records; maintain success signatures and phase-two behavior.

```ruby
# Success shape and existing dependency injection stay unchanged.
def self.prepare(repo_dir, records, mountpoint: method(:mountpoint), wrap: UNSHARE)
  sources = preflight(records, mountpoint: mountpoint, wrap: wrap)
  # Only after all sources pass: existing fetch/count/subject/ref checks.
  # Use cached [record, clone] entries; clone == nil => existing empty case.
  # Existing temporary-ref cleanup and create_branches remain unchanged.
end

# Private in this slice; slice 02 extends it to aggregate typed problems.
def self.preflight(records, mountpoint:, wrap:)
  records.map do |record|
    clone = mountpoint.call(record.fetch("volume"))
    if clone
      check_clone(clone, wrap: wrap)
      if Shotgun::WorkspaceStatus.dirty?(clone, wrap: wrap)
        raise Shotgun::Error,
          "warning: session #{record.fetch('id')} has uncommitted changes; " \
          "delivery blocked; no sessions were delivered. Keep session storage " \
          "to preserve remaining work; resolve the session workspace changes, " \
          "then rerun shotgun deliver."
      end
    end
    [record, clone]
    # Wrap inspection/mount/check errors with the session id exactly once.
  end
end
```

This first increment may stop at the first problem, but must preflight before **any** fetch, empty-session return, record write or branch creation. Thus the existing `CLI.deliver` generic rescue already gives observable refusal with exit 2 and no stdout. Slice 02 replaces first-problem reporting with complete batch diagnostics.

A volume positively reported absent remains empty on a wholly clean invocation. An existing mountpoint with a missing/broken clone or failed check is an error. Do not change `Session`, `Clean`, eligibility, missing-volume behavior, base counting, current-HEAD delivery, branch collision handling or fetch security. Update the class/prepare comments to describe the new trusted inspection path.

### Inspection unit coverage — `test/shotgun/workspace_status_test.rb`

New real-Git tmpdir test class; construct files and indexes explicitly rather than relying on empty commits alone.

```ruby
class Shotgun::WorkspaceStatusTest < Minitest::Test
  # setup: temporary ordinary clone with tracked content and ignore rules.
  # dirty?(clone, wrap: []) has no Podman dependency.
  # snapshot: original index/config/worktree bytes before/after inspection.
end
```

### Preparation regressions — `test/shotgun/deliver_test.rb`

Extend existing injected-mountpoint tests to prove preflight precedes fetch and commit-count classification. Keep existing safe-fetch canary test passing after adding inspection.

### Single-session command acceptance — `test/shotgun/cli_deliver_test.rb`

Reuse `CliDeliverTest`'s PATH shim, temporary HOME and clone helpers for real subprocess refusal/success checks. No new production bypass or test flag.

### Existing integration compatibility — `test/shotgun/deliver_integration_test.rb`

Update the running-session fixture to remove `/workspace/.committed` before ending the container (after its readiness assertion). It is currently an untracked synchronization sentinel and must not inadvertently make the existing clean-delivery regression dirty. Do not commit it, ignore all untracked files or weaken the new check to accommodate a test artifact.

---

## Tests

- Unit: `WorkspaceStatus.dirty?` returns false for a clean clone and for ignored untracked output; returns true for staged/unstaged tracked edits, tracked deletions, nonignored untracked files, conflict stages and staged additions, with and without new commits. Include filenames containing spaces/newlines and tracked files matching an ignore rule.
- Unit: exercise `.gitignore`, `info/exclude`, executable-bit/line-ending defaults and split index if supported; compare original index/config/worktree bytes before and after both clean and dirty checks.
- Security unit: plant fsmonitor, hooksPath/hooks, clean/process filter and diff helper canaries, poisoned include/includeIf and core.worktree values, plus a nested repo's fsmonitor. Probe neither runs these nor reads the redirected worktree. A normalization-dependent unsupported setup may error, but must never look clean. Make canary fixtures demonstrably executable through an intentionally unsafe command before the safe check.
- Unit: corrupt index, unreadable metadata, missing Git/wrapper or failing Git subprocess raises `Shotgun::Error`; malformed command output is not accepted as clean. Unsupported metadata is an error, not an empty session.
- Unit: `Deliver.prepare` refuses a clean-plus-dirty batch before `fetch` is called (stub/spying assertion), returns no empty records and creates no temporary/branch refs; test a dirty zero-commit session and an existing invalid clone. Mountpoint lookup occurs once per record. Preserve absent-volume and branch collision tests.
- CLI: `shotgun deliver repo` with one dirty session exits 2, stderr identifies the session and says the batch is blocked/storage must be kept/resolve session work first; stdout is empty and the JSON record remains byte-for-byte unchanged with `delivered: false`.
- CLI: a dirty host checkout does not block a clean session; ignored session artifacts allow delivery; clean zero-commit/gone-only cases retain `nothing to deliver` and exit 0. Default repo and dropped `--yolo` behavior remain unchanged.
- Integration (`SHOTGUN_INTEGRATION=1`): existing `DeliverIntegrationTest` still passes through real `podman unshare`, including hostile source-config canaries and the corrected running-session synchronization fixture. Expanded real dirty-batch coverage belongs to slice 02.
- Gate: `bundle exec rake`, then `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/deliver_integration_test.rb` when Podman and the image are available; record an environment skip explicitly.
