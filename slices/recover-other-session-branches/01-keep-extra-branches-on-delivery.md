---
status: completed
completed: 2026-12-17
audited: ~
wave: 1
est_loc: 150
axis: none (first slice)
analogue: b348747 (recoverable-session-delivery 01, prepare + CLI + docs), 137 LOC merged; bottom-up ~100 × 1.5
pr: ~
commits: ~
blocked_by: []   # Q1, Q2, Q5, Q7 decided 2026-12-17; see decisions.md
---

# Slice 01 — Keep Extra Branches on Delivery

**Depends on:** none (recoverable-session-delivery is on master)
**Parallel with:** `04-name-other-branches-in-clean-warning`

**Job:** When a git-mode session ends with commits on a branch the agent switched away from, I (end user) can run `shotgun deliver` and get that work as `shotgun/<id>-<name>` beside the review branch, observed via an `also kept:` row under the session, the footer's `(N extra recoverable)`, and `git branch`.

**Done when:** a CLI test with one session whose clone has `HEAD` on `shotgun/<id>` (1 commit) and a branch `experiment` (2 commits not on `HEAD` or base) prints

```text
→ delivering agent work from 1 completed session:
    shotgun/<id>  1 commit  "<subject>"
      also kept: shotgun/<id>-experiment  (2 commits)
  delivered 2 branches (1 extra recoverable) to <repo>
```

creates both branches at the clone's tips, leaves the host's checked-out branch and every pre-existing branch where they were, marks the record delivered, and exits 0. A second run prints `nothing to deliver` and creates nothing. A session where an extra branch can't be kept (target exists at a different SHA, or git refuses the name) is left undelivered and exits 2.

---

## Deliverables

### Fetch every clone branch in the one safe fetch — `lib/shotgun/deliver.rb`

`Deliver.fetch` (`deliver.rb:470-475`) gains a second refspec, `+refs/heads/*:<tmp>/heads/*`, beside `+HEAD:<tmp>/HEAD`, in the same `git fetch` through the same `--upload-pack '<wrap> git upload-pack --strict'` after `check_clone`. The temp prefix becomes a per-session namespace (`refs/shotgun-deliver/<id>-<pid>/…`), and every place that deletes the temp ref (`prepare`'s rescue and ensure, `create_branches`' ensure) deletes the whole namespace (`git for-each-ref --format=%(refname) <ns>` then `update-ref -d` each, or `update-ref --stdin`). No other git command ever reads the clone.

```ruby
Extra = Struct.new(:name, :sha, :commits, keyword_init: true)   # name: the clone's branch name
  def branch(id) = "#{Shotgun::Session.branch(id)}-#{name}"     # literal rule, no special case: the clone's own shotgun/<id> kept as extra is shotgun/<id>-shotgun/<id>
Item  # gains :extras (Array<Extra>, kept only), :tmp_ns
```

### Decide which branches are kept — `lib/shotgun/deliver.rb`

In `prepare`, after the review SHA is known: for each fetched `heads/<name>` except the one `HEAD` points at (compare by SHA *and* skip the symref target when `HEAD` is a branch; with a detached `HEAD` every branch is a candidate; no special marker or wording for a detached `HEAD`):

```ruby
def self.extras(repo_dir, tmp_ns, review_sha, base) # → Array<Extra>
  # commits = rev-list --count <tip> ^<review_sha> ^<base>   covered means reachable from the review tip or the recorded base SHA; nothing else counts (no host-branch check)
  # kept when commits > 0, sorted by name
```

Each kept extra's target is checked the way the review branch is today (`deliver.rb:170-172`): absent → will be created; present at the same SHA → already kept (retry); present elsewhere, or a name git refuses (`git check-ref-format`) → the session fails with `session <id>: shotgun/<id>-<name> already exists at <sha12>; not moving it` (for a refused name, the same line style with git's refusal in place of the sha), stays pending, exits 2; extras that already landed stay. Interim guard until `03`: a session whose `HEAD` has 0 commits but has kept extras is **not** put in `empty`; it is reported as a failure `session <id>: has commits only on other branches; not delivered yet` and stays pending (no work is lost; `03` replaces this).

### Land extras; mark only when all landed — `lib/shotgun/deliver.rb`

`create_branches` lands the review branch and then each extra with `update-ref refs/heads/<branch> <sha> ""`, each one's "already there at the same SHA" counting as landed, as today (`deliver.rb:305-330`). It yields the item only when the review branch and every extra landed; otherwise one failure line per branch that didn't, the item is not yielded (so not marked delivered), and branches that did land stay (a retry finds them at the same SHA). Never fast-forwards, never deletes or moves an existing host branch, never touches `HEAD` or the work tree.

### Summary rows — `lib/shotgun/deliver.rb`

Pure builders: `Deliver.also_kept_line(extra, id)` → `"      also kept: shotgun/<id>-<name>  (2 commits)"` (name through `printable`); `Deliver.footer(count, repo, extra: 0)` → `"  delivered 3 branches (1 extra recoverable) to <repo>"`, unchanged when `extra` is 0. The review row is today's `Deliver.line` unchanged (see decisions.md note on the pitch's stale `checkpoint only` label).

### CLI — `exe/shotgun` (`CLI.deliver_repo`, `:714-818`)

In the `create_branches` block: print the review row, then each `also_kept_line`; count created branches including extras and extras separately for the footer; mark the record delivered as today (`Deliver.delivered_record`). Failure lines and exit 2 go through the existing `report`. `deliver --clean` is unchanged: it removes only sessions this run marked delivered, so a session with an extra that failed keeps its volume.

### Docs — `docs/profiles.md` (`:145-201`), `docs/ARCHITECTURE.md` (Delivery, `:155-196`), `README.md` (deliver example, `:265`)

State that delivery also keeps other branches with commits not on the review branch or base as `shotgun/<id>-<name>`, never merges them, never moves an existing branch, and that tags, stashes and commits on no branch are not kept. Update the Delivery diagram's fetch and create_branches steps.

---

## Tests

- Unit (`test/shotgun/deliver_test.rb`, plain-directory clones, `wrap: []`): `prepare` returns an item with one kept extra (2 commits) for the Done-when clone; an extra fully contained in `HEAD` or in base is not kept; a branch at base is not kept; with a detached `HEAD` a named branch with new commits is kept; the clone's `shotgun/<id>` left behind with a commit is kept as `shotgun/<id>-shotgun/<id>`; no `refs/shotgun-deliver/*` ref remains after `prepare` + `create_branches`, success or failure.
- Unit: the fetch argv has exactly the two refspecs and the `--upload-pack` with `--strict`; a poisoned clone (`commondir`) is still held back before any fetch.
- Unit: `create_branches` with a pre-existing `shotgun/<id>-experiment` at the same SHA yields (idempotent); at another SHA does not yield, leaves that branch untouched, and reports the `already exists at <sha12>; not moving it` line; the review branch that did land stays.
- Unit: `also_kept_line` and `footer(…, extra:)` exact text; a control character in a branch name is replaced.
- Unit: HEAD with 0 commits and a kept extra is a failure line, not `empty` (interim guard).
- CLI (`test/shotgun/cli_deliver_test.rb`): the Done-when output, both branches at the right SHAs, host `HEAD` and `master` unchanged, record delivered, exit 0; rerun prints `nothing to deliver`. Partial failure: an extra that can't land → exit 2, record `delivered` false, and with `--clean` the volume is kept.
- Integration (`test/shotgun/deliver_integration_test.rb`): a real git-mode session runs `git switch -c experiment && git commit … && git switch shotgun/<id>`; `shotgun deliver` lands `shotgun/<id>-experiment`.

---

## Deployment

- **Order / rollout:** no flag; lands with the cycle branch. Users see an extra row and footer clause only on sessions that have extra branches.
- **Data:** no record change.
- **Rollback:** revert. Branches already created stay as ordinary branches; old code ignores them.
- **Post-deploy verification:** `bundle exec rake` and `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/deliver_integration_test.rb` green.
