---
status: completed
completed: 2026-10-13
audited: 2026-09-28
wave: 3
---

# Slice 03 — approve the Containerfile, re-approve when it changes

**Depends on:** 01-image-key + 02-build-from-containerfile
**Parallel with:** 04-scaffold-containerfile

**Done when:** the first launch with `containerfile` set prompts once showing the instruction list and saves an approval; a second unchanged launch builds silently; editing the Containerfile re-prompts showing the changed lines; a launch that declines raises without building; unit + CLI tests pass in `bundle exec rake`.

---

## Deliverables

### Content digest + change report — `lib/shotgun/images.rb`

```ruby
# Stable digest of the Containerfile's exact bytes (SHA-256 hex).
def self.digest(text) -> String

# @return [Array<String>] instruction lines of the containerfile (comment/blank stripped),
#   used for the first-approval prompt
def self.instructions(text) -> Array<String>

# @return [Array<String>] unified-diff-style "+/-" lines between approved and current text
def self.changes(old_text, new_text) -> Array<String>
```

### Approval record extension — `lib/shotgun/approval.rb`

Follow the `git` key precedent exactly: the record key appears **only** when a Containerfile is granted, so existing approvals keep comparing equal.

```ruby
Request gains: containerfile: {path:, digest:}   (nil when not granted)
to_record: base.merge("containerfile" => {"path" => ..., "digest" => ...}) only when set
lines: prepends "build sandbox image from: <path> (N instructions)"
       — or, on a content change, the "+/-" change lines instead
# change detection: Approval.request is told the approved digest (from the store, via a
#   load_store lookup) and the current digest; when they differ the request carries
#   current_text + approved_text so `lines` can show Shotgun::Images.changes(...)
```

`Approval.check` prompts on first grant and on digest mismatch (the old record is replaced on yes — the save path already replaces). No-TTY + unapproved raises, same as today.

### Plan wiring — `lib/shotgun/plan.rb`

`Plan.for` builds the request including the containerfile entry; build (`Images.build`) happens only after `Approval.check` returns approved — so `exe/shotgun` moves the build call after approval, with the plan carrying `containerfile: {path, digests}` for the shell to act on. Ordering: request → approve → build → launch. A changed-but-approved-then-declined file never builds.

---

## Tests

- `Shotgun::Images::digest` is stable and differs when a byte changes
- `Shotgun::Images::instructions` skips comments and blanks
- `Shotgun::Images::changes` returns `+ RUN apk add chromium`-style lines for an appended instruction and `-`-style for a removed one
- `Shotgun::Approval::Request#to_record` includes `containerfile` only when granted (existing records unchanged — assert an old-format record still passes `approved?`)
- `Approval.request` marks the request as changed when store digest ≠ current digest
- `Approval.check` prints instruction lines on first grant and change lines on mismatch; `save` replaces the old digest on yes; declined → `Shotgun::Error`, store unchanged
- CLI: scripted stdin (`cli_approval_test.rb` pattern) — first run prompts with instruction count, second run is silent, edit + run re-prompts with the `+` line
