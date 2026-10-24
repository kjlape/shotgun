---
status: completed
completed: 2026-10-23
audited: 2026-10-23
wave: 1
---

# Slice 01 — Hold Back Dirty Sessions

**Depends on:** none (the `cycle/concurrent-sessions` merge is an external prerequisite, see overview)
**Parallel with:** none

**Done when:** `bundle exec rake` passes with the new tests, and a CLI test with one clean and one dirty session shows `shotgun deliver` creating `shotgun/<clean id>`, marking only that record delivered, printing a held-back warning for the dirty id on stderr, leaving the dirty record's bytes and storage untouched, and exiting 2. A later run after the dirty work is committed delivers it.

---

## Deliverables

### Per-session preflight — `lib/shotgun/deliver.rb`

Functional core with IO: `preflight` stops raising `Blocked` and returns the clean sources plus the `Problem` list; `prepare` fetches and counts only the clean sources and hands the problems back to the caller (new `held:` collector, same style as `failures:`). `Blocked` is removed, or kept only if another caller needs it. Dirty and inspection-error problems stay distinct kinds; neither is ever treated as clean.

### Held-back lines — `lib/shotgun/deliver.rb`

Pure line builder replacing `blocked_lines`: one `shotgun: warning: session <id> has uncommitted changes; held back, not delivered.` per dirty session, a separate `shotgun: session <id>: cannot inspect workspace: <detail>; held back, not delivered.` per inspection error, then the shared summary (`held-back sessions keep their storage; rerun shotgun deliver after you resolve them.`). Ids and details go through `printable`.

### CLI flow and exit status — `exe/shotgun`

Imperative shell in `CLI.deliver`: deliver and mark clean sessions as today (including empty and gone records), print held-back lines to stderr after the footer, and return 2 whenever anything was held back, even if others delivered. "nothing to deliver" is printed only when nothing was held back either. A held-back record is never written. Combines with the cycle's `Failed` path into one exit code.

### Docs — `docs/profiles.md`, `docs/ARCHITECTURE.md`, `docs/STATUS.md`

Rewrite the "refuses the whole batch" and "all or nothing" bullets (`docs/profiles.md:116-126`, `:146-149`) to the per-session hold-back, and the Delivery diagram in `docs/ARCHITECTURE.md:34-55`; update the line at `docs/STATUS.md:34`. Check `test/shotgun/profiles_doc_test.rb` wording still passes.

---

## Tests

- Unit (`test/shotgun/deliver_test.rb`): replace `test_prepare_refuses_a_dirty_batch_before_fetching` and `test_prepare_collects_every_independent_problem` with tests that a mixed batch returns the clean item, reports dirty and inspection-error problems separately in record order, fetches only clean clones, looks up each volume once, and leaves no temp refs.
- Unit: held-back lines for dirty vs inspection error, with control characters in id and detail replaced.
- Unit: a held-back record classifies as `undelivered` in `Clean.classify` (cleanup treats it as undelivered).
- Error path: a poisoned clone (`commondir`) is held back as an inspection error while the clean session delivers (update `test_poisoned_clone_delivers_nothing`).
- CLI/acceptance (`test/shotgun/cli_deliver_test.rb`): the dirty+clean case in Done when; update `test_dirty_session_blocks_delivery`, `test_a_dirty_batch_is_refused_whole_then_delivered_once_resolved`, `test_uninspectable_sessions_are_reported_and_block_the_batch`, and `test_yolo_never_bypasses_a_refusal` to the new behavior; all-dirty batch prints no header, exits 2, creates no branch; retry after committing delivers it and exits 0.
- Integration (`test/shotgun/deliver_integration_test.rb`, when podman is present): a real volume with one dirty session is held back and untouched.

---

## Deployment

- **Order / rollout:** Not behind a flag; ships as the new default after `cycle/concurrent-sessions` is on master. Users who scripted on "exit 2 and nothing delivered" now see partial delivery with exit 2 and a summary.
- **Data:** none; session records are unchanged in shape.
- **Rollback:** revert the commit. Safe: no record or branch is created that the old code can't read.
- **Post-deploy verification:** `bundle exec rake` → green; `shotgun deliver` on a repo with one dirty session → exit 2, record `delivered` still false.
