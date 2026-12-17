---
status: completed
completed: 2026-12-17
audited: ~
wave: 3
est_loc: 60
axis: data variant (checked-out branch has no new commits)
analogue: 72f2c32 (recoverable-session-delivery 02), 39 LOC; bottom-up ~40 × 1.5
pr: ~
commits: ~
blocked_by: []   # Q6 decided 2026-12-17
---

# Slice 03 — Deliver a Session With Work Only on Other Branches

**Depends on:** `02-count-skipped-branches` (and through it `01`)
**Parallel with:** none

**Job:** When the agent ends a session on a branch with nothing new (for example it switched back to its starting branch) but committed to another branch, I (end user) still get that branch from `shotgun deliver` and the session is marked delivered, observed via the summary and `shotgun sessions` showing it `delivered`.

**Done when:** a CLI test with a session whose clone has `HEAD` at base and `experiment` with 2 new commits prints `    shotgun/<id>  no commits on the checked-out branch` then `      also kept: shotgun/<id>-experiment  (2 commits)`, and the footer counting only the branches created, creates `shotgun/<id>-experiment` and no `shotgun/<id>` review branch, marks the record delivered, and exits 0. `01`'s interim failure line (`has commits only on other branches; not delivered yet`) no longer appears. A session with no new commits anywhere is still marked delivered silently, as today.

---

## Deliverables

### Empty path keeps extras — `lib/shotgun/deliver.rb` (`prepare`, `:162-167`)

When `base..HEAD` is 0: compute `extras` (from `01`) before deciding; none kept → `empty` as today; some kept → an `Item` with `review: false` (no review branch is created). Removes `01`'s interim failure.

### Landing and rows — `lib/shotgun/deliver.rb`

`create_branches` skips the review `update-ref` for an item without a review branch. `Deliver.line` renders `    shotgun/<id>  no commits on the checked-out branch` for such an item; `header`'s session count includes it.

### CLI — `exe/shotgun` (`CLI.deliver_repo`)

Counts created branches correctly for the footer when an item has no review branch; marks the record delivered once its extras landed (same rule as `01`).

### Docs — `docs/profiles.md` delivery section

Replace "a session with no commits is marked delivered without a word" (`:198`) with the narrower rule: no commits on any branch.

---

## Tests

- Unit (`test/shotgun/deliver_test.rb`): HEAD at base + `experiment` with commits → an item with one extra and the no-review-branch shape; HEAD at base and every branch covered → `empty`; temp refs removed in both.
- Unit: the exact row text `no commits on the checked-out branch`.
- CLI (`test/shotgun/cli_deliver_test.rb`): the Done-when output, branches, delivered record, exit 0; `shotgun deliver --clean` then removes the volume only after the extra landed.

---

## Deployment

Not applicable — replaces an interim failure that never reaches master (the cycle branch lands whole).
