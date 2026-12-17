# Recover other session branches: decisions

The pitch settles which branches are kept (only those with commits not already on the review branch or the session's base), the flat `shotgun/<id>-<name>` naming, the "also kept" summary line and footer shape, that a session counts as delivered only once its extra branches are kept or deliberately left out, that retries never duplicate or move a branch, and that the cleanup warning names the branches.

Everything below is left open by the pitch and changes what the user sees or is a significant design choice. All nine were answered by the human on 2026-12-17; each heading below records the decision, and the slice files carry the decided behavior directly.

Background a reader needs for several questions: the session clone is made by `git clone /host` and then `git switch -c shotgun/<id> <base>` (`lib/shotgun/session.rb:407-418`). So every clone starts with two local branches: the host's checked-out branch copied at launch (for example `master`, at `base`) and `shotgun/<id>` (at `base`). Delivery today fetches only the clone's `HEAD` (`lib/shotgun/deliver.rb:470-475`) and creates `shotgun/<id>` at it. "Review branch" below means that delivered `shotgun/<id>`.

Note on the pitch's example: its summary row says `checkpoint only` because the pitch was first written against a checkpoint-based predecessor that was cut (`pitches/archive/recoverable-session-delivery.md` Decision 1). The slices keep today's commit label (`3 commits`, with signature wording when signing) on the review row and use the pitch's `also kept:` row and footer shape as settled.

---

## Q1. Name for the clone's own `shotgun/<id>` branch when the agent switched away from it — DECIDED 2026-12-17: literal rule (a): `shotgun/<id>-shotgun/<id>`, no special case.

**Blocks:** `01-keep-extra-branches-on-delivery`

If the agent ends on another branch (say `experiment`), the review branch is created at `experiment`'s tip, and the clone's original `shotgun/<id>` branch becomes an "other branch". Under the flat rule its kept name would be `shotgun/<id>-shotgun/<id>`.

- **(a) Literal rule:** `shotgun/20261022-131500-7be2-shotgun/20261022-131500-7be2`. Predictable, no special case, cannot collide with another agent branch. Ugly.
- **(b) Fixed alias:** keep it as `shotgun/<id>-start` (or another fixed word). Readable, but can collide with an agent branch literally named `start`, which then needs Q2's rule.
- **(c) Strip the prefix:** treat `shotgun/<id>` as `<id>` → `shotgun/<id>-<id>`. Shorter, still collision-free in practice, but less obvious where it came from.

**Recommendation:** (a). It needs no special case and no collision rule, and the case only arises when the agent abandoned its starting branch with commits still on it.

## Q2. An extra branch's name already exists in the host repo, or git refuses it — DECIDED 2026-12-17: (a): fail the session like the review branch today: `session <id>: shotgun/<id>-<name> already exists at <sha12>; not moving it`; left undelivered, exit 2.

**Blocks:** `01-keep-extra-branches-on-delivery`

`shotgun/<id>-<name>` can already exist: from an earlier delivery of this session (retry), or by accident (a custom `--session-id foo` with an agent branch `bar` gives `shotgun/foo-bar`, which is also session `foo-bar`'s review branch). Git may also refuse the combined name (a directory/file clash such as an existing `shotgun/<id>-x/y` when keeping `shotgun/<id>-x`). Agent branch names are already valid refnames (the fetch validates them), so ordinary sanitising is not expected to be needed; prefixing with `shotgun/<id>-` keeps a valid name valid.

Same SHA as what we would create is settled by the pitch: it counts as kept (that is what makes retry idempotent). The open case is a **different** SHA or a refused name:

- **(a) Fail the session, like the review branch today:** one line `session <id>: shotgun/<id>-<name> already exists at <sha12>; not moving it`, nothing of the session is marked delivered (its other branches that landed stay), exit 2. The user deletes or renames the clashing branch and reruns.
- **(b) Pick a free name:** `shotgun/<id>-<name>-2`, `-3`, …. Always delivers, but a retry after a partial failure can create a second copy, which the pitch forbids ("never creates duplicates").
- **(c) Leave that branch out with a warning and still mark the session delivered.** Delivers the rest, but the work on that branch is then only in storage that cleanup treats as safe to remove.

**Recommendation:** (a). It matches today's review-branch rule (`deliver.rb:170-172`, `:315`), keeps retry idempotent, and never risks marking work delivered that was not kept.

## Q3. Which covered branches count as "skipped" — DECIDED 2026-12-17: (b): count only covered branches whose tip differs from `base`.

**Blocks:** `02-count-skipped-branches`

The pitch says the summary counts branches left out because their commits are all covered. Every clone carries the copied host branch (e.g. `master` at `base`) and, when the agent switched away, `shotgun/<id>`. Untouched, those are always covered.

- **(a) Count every covered branch other than the one checked out.** Nearly every session would say "1 skipped" (the copied host branch), which is noise.
- **(b) Count only covered branches whose tip differs from `base`.** Branches the agent made or moved but whose commits are already on the review branch or base. Untouched launch branches and new branches still at `base` are silent.
- **(c) Count only covered branches that were not in the clone at launch.** Needs a launch-time snapshot of the clone's branch list, which the session record does not have today (new record field).

**Recommendation:** (b). It reports only branches the agent actually did something with, and needs no new record data.

## Q4. Wording and placement of the skipped count — DECIDED 2026-12-17: (a): own line per session, only when non-zero, indented under its rows, exact text `skipped N branches already on shotgun/<id> or the base` (singular `branch` when N is 1).

**Blocks:** `02-count-skipped-branches`

The pitch says the summary says how many were skipped but its example shows no such line.

- **(a) Per session, under its rows, only when non-zero:** `      skipped 2 branches already on shotgun/<id> or the base`
- **(b) Appended to the session's review row:** `    shotgun/<id>  3 commits  "subject"  (2 branches skipped)`
- **(c) Only in the footer:** `  delivered 3 branches (1 extra recoverable, 2 skipped) to ~/dev/client-rails`

**Recommendation:** (a), worded however the human prefers. It stays next to the session it belongs to, like `also kept:`, and leaves the settled review row and footer untouched.

## Q5. What "already covered" is measured against — DECIDED 2026-12-17: (a): covered = reachable from the review tip or the recorded base SHA.

**Blocks:** `01-keep-extra-branches-on-delivery` (also the commit count shown on the `also kept:` row)

The session's base is a fixed SHA in the record (`lib/shotgun/session.rb:128-141`), so the host branch moving since launch does not change the result. The open case: an agent branch built on commits that are already in the host repo on some other branch (e.g. it ran `git switch -c feature-x origin/feature-x` to read code, or merged another host branch). Those commits are not on the review branch or the base, so the literal rule keeps the branch and counts those commits.

- **(a) Literal rule, as settled:** covered = reachable from the review branch tip or `base`. Branches built on other host branches are kept with their full count.
- **(b) Also treat commits already on any host branch at delivery time as covered** (`--not --branches` in the host repo). Less noise, but it amends the pitch's settled Decision 1, and depends on host state at delivery time, so two deliveries can disagree.

**Recommendation:** (a). It is the settled rule and is deterministic; revisit only if the noise shows up in real use.

## Q6. A session whose checked-out branch has no new commits but another branch does — DECIDED 2026-12-17: (a): no review branch; row text exactly `no commits on the checked-out branch`, `also kept:` rows beneath; footer counts only branches created.

**Blocks:** `03-deliver-a-session-with-work-only-on-other-branches`

Today a session whose `HEAD` has no commits past `base` is marked delivered silently with no branch (`deliver.rb:164-167`, `exe/shotgun:771-774`). With this pitch, its other branches may still hold work, so it must not be marked delivered silently. (Slice 01 keeps such a session undelivered with a failure line until slice 03 lands, so no work is lost in between.) What should the user see and get?

- **(a) No review branch; keep only the extras.** Print the session's row as e.g. `    shotgun/<id>  no commits on the checked-out branch` (wording open) with its `also kept:` rows beneath; the footer counts only the branches created.
- **(b) Create the review branch anyway at the clone's `HEAD`** (0 commits, same as `base`) so every delivered session has a `shotgun/<id>`; print `0 commits` on its row.
- **(c) No review row at all;** print the extra branches as top-level rows under the session id.

**Recommendation:** (a). It creates no empty branch and keeps the settled row/`also kept:` layout. The exact row wording is the human's call.

## Q7. Detached `HEAD` at session end — DECIDED 2026-12-17: (a): no special case for a detached `HEAD`.

**Blocks:** none (slice 01 implements the recommendation unless told otherwise)

Delivery already handles a detached `HEAD`: it fetches `HEAD` whatever it points at.

- **(a) No special case:** the review branch is created at the detached commit; every named branch is an extra-branch candidate under the usual rule.
- **(b) Same, plus a marker on the review row,** e.g. `(detached)`, so the user knows the review branch was not a named branch in the session.

**Recommendation:** (a).

## Q8. The cleanup warning: which branches, where, and what it says — DECIDED 2026-12-17: (a)+(i): name every non-HEAD branch whose tip is not `base`, read from the branch list only; on each undelivered row as `other branches: <comma-separated names>`; when unreadable `other branches: could not be read`. Prompt unchanged.

**Blocks:** `04-name-other-branches-in-clean-warning`

`shotgun clean` warns about undelivered sessions in two places: the listing's "undelivered" sections (`lib/shotgun/clean.rb:379-380`) and the y/N prompt (`clean.rb:448-452`). Neither reads the session's storage today.

Which branches to name:
- **(a) Every branch in the session except the checked-out one whose tip is not `base`,** read from the clone's branch list only (the same safe read path delivery uses, no objects copied into the host repo). Can name a branch whose commits are all covered.
- **(b) Exactly the branches delivery would keep.** Needs the clone's commits copied into the host repo (a fetch into a temporary ref) during `clean`, which today never writes the host repo.

Where and how:
- **(i) On each undelivered session's listing row:** `    <id>  2 hours ago  other branches: experiment, wip`
- **(ii) (i), plus the branch count in the prompt:** `Remove 1 volume (1 undelivered session: may lose uncommitted work, undelivered commits and 2 other branches)? [y/N]`
- **(iii) Names in the prompt itself** (long prompts with many branches).

When the branch list can't be read (podman missing, a poisoned clone): say so on the row (e.g. `other branches: could not be read`) or say nothing.

**Recommendation:** (a) with (i), and say `could not be read` rather than nothing, so a missing name is never mistaken for "no branches". Exact wording is the human's call.

## Q9. Machine-readable output — DECIDED 2026-12-17: (a): no JSON changes this cycle; slice 05 dropped.

**Blocks:** `05-report-kept-branches-in-json` (exists only if the answer is (b) or (c))

`shotgun deliver` has no `--json`. `shotgun sessions --json` prints each record's listing entry (`exe/shotgun:1100-1104`); `shotgun clean --json` prints each action's `to_json_h` (`clean.rb:43-45`).

- **(a) No JSON changes this cycle.** Supervisors keep reading branch names from git. Slice 05 is dropped.
- **(b) Record and expose them:** a delivered record gains `"extra_branches": [{"branch": "shotgun/<id>-<name>", "commits": 2}]` and `"skipped_branches": <n>` (so `sessions --json` shows them), and `clean --json`'s undelivered volume entries gain `"branches": [<names>]` (or `null` when unreadable).
- **(c) Only `clean --json` gains `"branches"`,** so a supervisor can see what a discard would lose; no record change.

**Recommendation:** (a), to stay inside the appetite; file an enhancement if an unattended supervisor needs it.

## Post-review decisions (2026-12-17)

Made after the review of the built cycle; all answered by the human.

- **Broken branch ref in the clone.** Delivery falls back to fetching `HEAD` only, lands the review branch, and leaves the session pending (not marked delivered). Stdout shows `other branches could not be read; session left undelivered` under the session's row; stderr shows `shotgun: session <id>: other branches could not be read; left undelivered`. Exit status is 2.
- **Footer.** It keeps counting branches created, so a session left pending after its review branch landed still counts in `delivered N branches`. Unchanged.
- **Signatures on extra branches.** In a signing session each extra branch is signature-checked and its verdict shown on its `also kept:` row, in the same wording as the review row. Display only: nothing is saved in the session record, in line with Q9 (no JSON or record changes).
- **Second branch at exactly the review tip.** It is not counted as skipped, because counting it would need an extra read of the clone.
