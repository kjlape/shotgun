---
status: completed
completed: 2026-09-27
audited: ~
wave: 3
---

# Slice 04 — Launch notice for pending agent work

**Depends on:** 02-session-workspace
**Parallel with:** 03-deliver-command

**Done when:** Launching `shotgun <repo>` when the repo has ended, undelivered session records prints `N completed sessions awaiting delivery — run \`shotgun deliver\`` (singular `session` for 1) right after `detected profile: …`. No line is printed when every record is delivered or still running, when there are no records, or when podman can't be asked. Launch never delivers, prompts or blocks because of it. `bundle exec rake` passes with the new tests.

---

## Deliverables

### Pending count — `lib/shotgun/session.rb`

Builds on slice 02's `all`, `pending` and `running_ids`.

```ruby
# @param dir [String] Session.dir(repo)
# @param running [#call] returns running ids; called only when some record
#   is undelivered, so repos without git sessions never shell out to podman
# @return [Integer] ended, undelivered sessions; 0 when dir is absent or
#   running raises Shotgun::Error
def self.pending_count(dir, running: -> { running_ids })
```

The session being launched isn't counted: its record is written after `Plan.for` (slice 02).

### Plan summary line — `lib/shotgun/plan.rb`

`Plan.for(repo_dir, args, running: -> { Session.running_ids })` computes `Session.pending_count(Session.dir(abs), running:)` and, when > 0, inserts the notice right after `detected profile: …`. The line is independent of `git = true`: records left from earlier git sessions still count if the key has since been removed.

### CLI output — unchanged mechanics

The line flows through the existing `plan.summary.each { |line| puts line }`.

---

## Tests

- `Shotgun::SessionTest#test_pending_count` — 2 ended undelivered + 1 delivered + 1 running + 1 malformed → 2; absent dir → 0; `running` raising `Shotgun::Error` → 0; `running` is not called when every record is delivered
- `Shotgun::PlanTest#test_pending_notice_line` — with 2 pending records (`HOME` in a tmpdir, `running: -> { [] }`) the notice is the second summary line; with 1 it reads `1 completed session awaiting delivery`; with 0 there's no such line
- CLI (`SHOTGUN_NO_LAUNCH=1`, `HOME` in a tmpdir, podman `ps` stubbed through a `PATH` shim): prepared pending records → the notice is printed; after rewriting them `delivered: true`, the same launch prints none
