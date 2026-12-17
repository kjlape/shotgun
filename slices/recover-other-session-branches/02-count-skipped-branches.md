---
status: planned
completed: ~
audited: ~
wave: 2
est_loc: 40
axis: business rule (branches deliberately left out)
analogue: 72f2c32 (recoverable-session-delivery 02, one more summary line), 39 LOC; bottom-up ~25 × 1.5
pr: ~
commits: ~
blocked_by: [Q3, Q4]
---

# Slice 02 — Count Skipped Branches

**Depends on:** `01-keep-extra-branches-on-delivery`
**Parallel with:** none

**Job:** When a session's other branches hold nothing beyond the review branch or the base, I (end user) can see how many were left out on purpose, observed via the ⟦Q4⟧ line in `shotgun deliver`'s summary.

**Done when:** a CLI test with a session whose clone has `HEAD` on `shotgun/<id>` (1 commit), `experiment` (2 new commits), `merged-already` (moved, but every commit is on `HEAD`) and the copied `master` at base prints the review row, `also kept: shotgun/<id>-experiment  (2 commits)`, and ⟦Q4 line, recommended `      skipped 1 branch already on shotgun/<id> or the base`⟧, where the count follows ⟦Q3, recommended (b): covered branches whose tip differs from base⟧ (here 1: `merged-already`; `master` at base is not counted). A session with nothing skipped prints no such line.

---

## Deliverables

### Count — `lib/shotgun/deliver.rb`

`Item` gains `skipped` (Integer). `Deliver.extras` (from `01`) also returns the count of candidate branches with 0 uncovered commits that pass ⟦Q3⟧'s rule.

### Line — `lib/shotgun/deliver.rb`

Pure `Deliver.skipped_line(item)` → ⟦Q4⟧ text, nil when 0 (or the footer/row variant if Q4 picks (b)/(c)).

### CLI — `exe/shotgun` (`CLI.deliver_repo`)

Prints `skipped_line` after the session's `also kept:` rows (per Q4).

### Docs — `docs/profiles.md` delivery section

One sentence on what the skipped count means.

---

## Tests

- Unit (`test/shotgun/deliver_test.rb`): the Done-when clone gives `skipped == 1`; a branch at base and the untouched copied host branch are not counted (under Q3 (b)); an agent branch that equals `HEAD` is not counted twice.
- Unit: `skipped_line` exact text for 1 and 2, nil for 0.
- CLI (`test/shotgun/cli_deliver_test.rb`): the Done-when output; no skipped branch is created in the host repo.

---

## Deployment

Not applicable — summary text only.
