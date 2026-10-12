---
status: completed
completed: 2026-10-11
audited: ~
wave: 2
---

# Slice 02 — Report Every Blocked Session and Preserve Retry Behavior

**Depends on:** 01-refuse-dirty-workspaces
**Parallel with:** none

**Done when:** `shotgun deliver` on a batch containing clean, dirty, empty and gone sessions exits 2, reports every dirty session and inspection error distinctly on stderr, and leaves every record and all existing session storage unchanged with no fetch or review-branch creation. After only the dirty session workspaces are resolved, rerunning creates the existing review branches and silently finishes clean empty/gone sessions. Real Podman tests prove the same boundary, pending-reminder tests still count blocked sessions, and `bundle exec rake` passes.

---

## Deliverables

### Aggregate preflight and pure diagnostics — `lib/shotgun/deliver.rb`

Extend the Wave 1 orchestrator to gather typed problems in input order before deciding whether the batch can proceed; format those outcomes without I/O.

```ruby
class Shotgun::Deliver
  Problem = Struct.new(:record, :kind, :detail, keyword_init: true)
  # kind: :dirty or :inspection_error; detail is nil for :dirty.

  class Blocked < Shotgun::Error
    attr_reader :problems
    # @param problems [Array of Problem] nonempty, ordered like pending records
    def initialize(problems)
      @problems = problems
      super("delivery blocked; no sessions were delivered")
    end
  end

  # Private. Existing prepare calls this before its first fetch.
  # @return [Array of [Hash, String or nil]] checked sources on success
  # @raise [Blocked] containing all discovered preflight problems
  def self.preflight(records, mountpoint:, wrap:)
    sources = []
    problems = []
    records.each do |record|
      begin
        clone = mountpoint.call(record.fetch("volume"))
        sources << [record, clone]
        next unless clone # positively absent: existing gone-volume case
        check_clone(clone, wrap: wrap)
        if Shotgun::WorkspaceStatus.dirty?(clone, wrap: wrap)
          problems << Problem.new(record: record, kind: :dirty)
        end
      rescue Shotgun::Error => e
        problems << Problem.new(record: record, kind: :inspection_error,
                                detail: e.message)
      end
    end
    raise Blocked.new(problems) unless problems.empty?
    sources
  end

  # Success API still returns [items, empty]; branch-phase errors unchanged.
  def self.prepare(repo_dir, records, mountpoint: method(:mountpoint), wrap: UNSHARE)
    # Wave 1 implementation using aggregate preflight above.
  end

  # @param blocked [Blocked]
  # @return [Array of String] fully prefixed stderr lines; no I/O
  def self.blocked_lines(blocked)
    # One line per problem:
    # dirty: "shotgun: warning: session ID has uncommitted changes; "
    #        "its work remains undelivered."
    # error: "shotgun: session ID: cannot inspect workspace: DETAIL"
    # Then shared summary and appropriate next steps (below).
  end
end
```

Do not stop collection at a dirty session, an unsafe `.git`, a corrupt index or a failed mountpoint lookup: attempt the independent check for every eligible record. Never run the inspector on a clone that failed `check_clone`. One problem per session is sufficient; inspection failure is not a positive dirty finding.

Required shared diagnostics:

```text
shotgun: delivery blocked; no sessions were delivered. Existing session storage has been kept.
shotgun: keep the session storage to preserve any remaining work; do not remove it yet.
```

For any dirty problems, add:

```text
shotgun: resolve the uncommitted work in the affected session workspaces, then rerun shotgun deliver.
```

For any inspection errors, add:

```text
shotgun: resolve the workspace inspection errors before retrying delivery.
```

Keep line order deterministic. Reuse terminal-control sanitization for inspection details/session identifiers before rendering; do not dump raw status output or filenames. No usage text, clean-status claim, success footer or suggestion to commit unrelated host changes. Avoid telling users that retrying alone resolves the issue, that storage is protected from manual deletion, or that all history has been preserved.

Continue using the existing `prepare`/`create_branches` cleanup for failures after a successful preflight. This cycle does not make branch creation transactional: existing partial-progress behavior on a later branch-creation failure remains unchanged.

### Dedicated refusal handling — `exe/shotgun`

CLI layer renders complete preflight problems without reaching any bookkeeping writes.

```ruby
def self.deliver(argv)
  # Existing argument handling, validate_repo, selection, prepare, writes
  # and branch creation stay in their current order.
rescue Shotgun::Deliver::Blocked => e
  Shotgun::Deliver.blocked_lines(e).each { |line| warn line }
  2
rescue Shotgun::Error => e
  # Existing handling, including footer for branches already created.
end
```

Place the specific rescue before the generic one in the existing `begin` block. No new flags, prompts, persisted error fields, custom eligibility logic or launch-time workspace inspection. `empty.each` must remain after `prepare` returns successfully, so clean empty and gone records in a refused batch also stay pending.

### Batch invariants and formatting unit tests — `test/shotgun/deliver_test.rb`

Extend injected mountpoint/real clone tests for aggregate preflight, no-fetch ordering, typed errors and pure output; preserve existing branch collision/cleanup tests.

### Pending-reminder regression — `test/shotgun/session_test.rb`

Exercise existing `Session.pending` and `Session.pending_count` with the unchanged records after a refused delivery. No changes to production `lib/shotgun/session.rb` or reminder wording are required.

```ruby
# After prepare raises Deliver::Blocked, no Session.write occurs:
# Session.pending(records, running: []) includes every blocked-batch record.
# Session.pending_count(dir, running: -> { [] }) == eligible_record_count.
```

### Batch command and retry acceptance — `test/shotgun/cli_deliver_test.rb`

Use the existing Podman shim and isolated HOME to test full command behavior, record-file snapshots, ignored artifacts, and successful retry without needing a real container. Preserve runtime branch-failure partial-progress coverage.

### Real rootless volume delivery — `test/shotgun/deliver_integration_test.rb`

Add acceptance scenarios through the existing CLI and `Shotgun::IntegrationTest`; use `sandbox_repo` for all launches so teardown owns volume cleanup. Do not create a production recovery/reopen command: tests may use application-owned `podman unshare` operations to resolve only their fixtures.

```ruby
class Shotgun::DeliverIntegrationTest < Minitest::Test
  # Launch one clean commit-producing session and one committed+dirty session.
  # End both, snapshot records/index/worktree, call CLI deliver => blocked.
  # Resolve fixture dirtiness explicitly inside its session volume using
  # trusted test code; rerun CLI deliver => existing review branches land.
  # Every object/ref written in the host repo remains owned by Process.uid.
end
```

Include a zero-commit dirty real-volume case and hostile-config inspection canaries. Keep source inspection in `podman unshare`, and host fetch/branch writes as the host user, including the existing ownership assertions. Assert volumes remain present after both refusal and successful delivery; removal is test teardown only.

### User-facing security guarantees — `docs/profiles.md`

Update the `repo` git-mode delivery bullets: inspection reads ordinary top-level Git-visible workspace state through a trusted configuration-isolated context, then commit fetch retains its existing redirect/fsck protections. Replace the inaccurate claim that the host reads the clone **only** as a fetch source. Add whole-batch refusal, exit 2, ignored-untracked exemption, session-storage/pending retention and distinct inspection errors. Qualify no-commit silent delivery as applying to clean workspaces only. Gone volumes retain existing behavior; no history/recovery/cleanup guarantee.

### Command documentation — `README.md`

Update `shotgun deliver` to distinguish dirty refusal from clean empty/gone success. Include representative stderr for two dirty sessions, the requirement to resolve work **in session workspaces** before retry, and the need to retain storage. Keep invocation syntax and flags unchanged; do not document a new recovery command.

### Delivery architecture — `docs/ARCHITECTURE.md`

Update the delivery pipeline to show batch preflight before fetch, empty-record marking and branch creation; add the inspector responsibility to the file table and replace the fetch-only invariant with the precise trusted-read boundary. Explain temporary inspection metadata lives outside original session metadata, rootless reads use unshare, and host writes retain the caller's ownership. Do not weaken redirect checks or add mounts.

---

## Tests

- Unit: `Deliver.prepare` with clean-commit, dirty-commit, dirty-zero-commit, clean-empty and gone records raises `Deliver::Blocked`; problems include both dirty records in order, no fetch runs and no temporary/review refs are created. All record inputs remain unchanged.
- Unit: mixed unsafe clone, corrupt index, mountpoint error and dirty workspace collects every independent problem and distinguishes `:inspection_error` from `:dirty`. Inspector is never called after a clone safety failure; no session name is lost or duplicated by nested error wrapping.
- Unit: `Deliver.blocked_lines` formats each problem and shared lines once, includes the right guidance for dirty-only/error-only/mixed batches, and removes terminal control bytes from untrusted details. Positive dirty findings are warnings; failed inspections never get that label.
- Unit: `Session.pending`/`pending_count` still include all eligible undelivered records after refusal and still exclude running/delivered sessions. No persistence schema change or cached dirtiness.
- CLI: newest-first batch containing one clean committed session, two dirty sessions (one zero-commit), a clean empty session and a missing volume exits 2; stdout empty; stderr lists both dirty IDs; snapshots prove all JSON files unchanged and all existing session data retained. A second unchanged invocation also refuses, never silently marking any record delivered.
- CLI: after explicitly resolving only fixture session workspaces, retry exits 0, committed sessions land at their clone HEAD, clean empty/gone sessions are silently marked delivered, temp refs are removed, ignored artifacts remain, and host HEAD/checkout/unrelated dirty host files remain unchanged. No branch is overwritten.
- CLI: a running dirty session and an already-delivered dirty session are neither inspected nor reported; only eligible sessions participate. `deliver` with no argument works from the repo and `--yolo` never bypasses refusal.
- CLI: existing volume with missing/broken `.git`, failed wrapped Git command and failed volume inspection exits 2 with session-specific inspection errors, no `nothing to deliver`, and unchanged records; positively absent volume in an otherwise clean batch retains the existing silent behavior.
- CLI: existing runtime branch-creation failure still reports already-landed branches and exits 2; preflight refusal must never produce that partial-success footer.
- Integration (`SHOTGUN_INTEGRATION=1`): real clean+dirty rootless-volume batch refuses with all storage/records/host branches unchanged; resolving the fixture then delivers both committed tips as host-owned review branches. Verify staged/unstaged or nonignored-untracked zero-commit refusal and ignored-only success using real unshare reads.
- Security integration: agent-planted fsmonitor/hooks/filter/include/worktree-redirect canaries never run during inspection or delivery; failures are typed errors, not clean fallback. Session index/config bytes remain unchanged and nested Git helpers are never executed.
- Gates: `bundle exec rake`; `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/deliver_integration_test.rb` with rootless Podman and the agent image. Document skipped integration runs as unverified, not successful.
