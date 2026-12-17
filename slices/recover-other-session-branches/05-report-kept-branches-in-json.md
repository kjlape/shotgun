---
status: planned   # conditional: dropped if Q9 = (a)
completed: ~
audited: ~
wave: 4
est_loc: 50
axis: entry method (machine-readable output)
analogue: d92f52e (deliver records signature counts), 92 LOC; bottom-up ~35 × 1.5
pr: ~
commits: ~
blocked_by: [Q9]
---

# Slice 05 — Report Kept Branches in JSON

**Exists only if Q9 is (b) or (c).** Under (a) this slice is dropped and the overview's ship sequence ends at `03`.

**Depends on:** `03-deliver-a-session-with-work-only-on-other-branches`, `04-name-other-branches-in-clean-warning`
**Parallel with:** none

**Job:** When an unattended supervisor checks a session after delivery or before discarding it, it (system) can read the kept and at-risk branch names without running git, observed via ⟦Q9⟧ fields in `shotgun sessions --json` and/or `shotgun clean --json`.

**Done when:** ⟦Q9 (b)⟧ a CLI test shows a delivered session's `sessions --json` entry with `"extra_branches": [{"branch": "shotgun/<id>-experiment", "commits": 2}]` and `"skipped_branches": 1`, and `clean --json` showing `"branches": ["experiment"]` on an undelivered volume entry (`null` when unreadable). ⟦Q9 (c)⟧ only the `clean --json` part.

---

## Deliverables

### Record fields — `lib/shotgun/deliver.rb` (`delivered_record`, `:453-458`) — only under (b)

Merges `extra_branches` and `skipped_branches` into the delivered record, like `signatures` today. `Lifecycle.listing_entry` (`lib/shotgun/lifecycle.rb`) passes them through if it filters keys.

### Clean JSON — `lib/shotgun/clean.rb` (`Action#to_json_h`, `:43-45`)

Adds `"branches"` for volume entries with reason/kind "undelivered" (array, or `null` for `:unreadable`); other entries unchanged.

### Docs — `docs/ARCHITECTURE.md` (Session lifecycle, Cleanup)

Name the new fields.

---

## Tests

- Unit (`test/shotgun/deliver_test.rb`): `delivered_record` carries the fields (b).
- Unit (`test/shotgun/clean_test.rb`): `to_json_h` with branches, unreadable, and absent.
- CLI (`test/shotgun/cli_session_test.rb`, `test/shotgun/cli_clean_test.rb`): the Done-when JSON.

---

## Deployment

- **Order / rollout:** additive JSON keys; existing consumers ignore them.
- **Data:** records delivered before this slice have no `extra_branches`; readers treat absence as unknown, not empty.
- **Rollback:** revert; extra keys left in records are ignored.
- **Post-deploy verification:** `shotgun sessions --json | jq '.[0].extra_branches'` after a multi-branch delivery.
