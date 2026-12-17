---
status: completed
completed: 2026-12-17
audited: ~
wave: 1
est_loc: 110
axis: entry method (clean's discard warning vs deliver)
analogue: 85506f8 (recoverable-session-delivery 03, clean wording) 16 + d92f52e (signature read on delivery) 92; bottom-up ~75 × 1.5
pr: ~
commits: ~
blocked_by: []   # Q8 decided 2026-12-17
---

# Slice 04 — Name Other Branches in the Clean Warning

**Depends on:** none
**Parallel with:** `01-keep-extra-branches-on-delivery`

**Job:** When I'm about to discard an undelivered git-mode session with `shotgun clean` / `clean --all`, I (end user) can see which other branches it holds, observed via that session's row in the "undelivered" sections of the listing.

**Done when:** a CLI test with one undelivered session whose clone has `HEAD` on `shotgun/<id>` and branches `experiment` (moved past base) and `master` (at base) prints the undelivered row as `    <id>  <age>  other branches: experiment`, the same with `--all` in the "removed by --all" section, and `other branches: could not be read` for a session whose clone has a `commondir` redirect. No git command runs with the clone as its repository, and nothing is written to the host repo.

---

## Deliverables

### Safe branch listing — `lib/shotgun/session_refs.rb` (new)

Imperative shell, one job: list a clone's branches and its `HEAD` target without running anything the agent wrote.

```ruby
module Shotgun::SessionRefs
  # @param repo_dir [String] host repo (cwd for git; no repo needed)
  # @param clone [String] the volume's mountpoint  @param wrap [Array<String>]
  # @return [Hash] {head: "refs/heads/x" | nil (detached), branches: {"name" => sha}}
  # @raise [Shotgun::Error] when check_clone refuses or ls-remote fails
  def self.list(repo_dir, clone, wrap:)
    # Shotgun::Deliver.check_clone(clone, wrap: wrap)
    # git -C repo_dir ls-remote --symref --heads? --upload-pack "<wrap> git upload-pack --strict" <clone>/.git
    #   (parse "ref: refs/heads/x\tHEAD" and "<sha>\trefs/heads/<name>" lines; ignore everything else)
end
```

### Which branches to name, and the row note — `lib/shotgun/clean.rb`

`Action` gains an optional `branches` (Array<String>, or `:unreadable`, or nil when not asked); `to_json_h` is unchanged (no JSON changes this cycle). `session_plan`/`plan` take a `branches:` probe (`record → Array<String> | :unreadable`) and set it on undelivered volume entries only (kept "undelivered" and actions with reason "undelivered"). Pure selection, read from the clone's branch list only (no object fetch): every branch except `HEAD`'s target whose tip differs from `record["base"]`, sorted. `listing`'s two undelivered sections pass a note block that renders `other branches: <comma-separated names>` (or `other branches: could not be read`) with names through a `printable` equivalent. The y/N prompt (`Clean.confirm`, `clean.rb:448`) is unchanged (no branch count or names in the prompt).

### Probe wiring — `exe/shotgun` (`CLI.clean_plan`, `:889-973`)

Builds the `branches:` probe per backend: `backend.workspace_path(volume)` → `SessionRefs.list(repo, path, wrap: backend.workspace_reader)` → select per above; any `Shotgun::Error` or `SystemCallError` → `:unreadable`. Called only for undelivered sessions whose volume exists; delivered, running and never-started sessions are never read.

### Docs — `docs/profiles.md` (cleanup, `:128-131`, `:1066-1068`), `docs/ARCHITECTURE.md` (Cleanup, `:151-153`)

Say that clean names an undelivered session's other branches, read from its branch list through the same upload-pack path delivery uses, and that it never copies the session's commits into the repo.

---

## Tests

- Unit (`test/shotgun/session_refs_test.rb`, new; plain-directory clone, `wrap: []`): lists branches and `HEAD`'s target; detached `HEAD` gives `head: nil`; a clone with `commondir` or a symlink under `.git` raises before ls-remote runs; argv carries `--upload-pack` with `--strict`.
- Unit (`test/shotgun/clean_test.rb`): `listing` renders the Done-when note on undelivered rows in both sections, the unreadable note, and nothing on delivered/running rows; selection drops `HEAD`'s branch and branches at base; a probe is never called for delivered, running or never-started sessions; `to_json_h` keys unchanged.
- CLI (`test/shotgun/cli_clean_test.rb`, podman shim with plain-directory volume): the Done-when listing, with and without `--all`; host repo refs and objects unchanged (`git count-objects` and `for-each-ref` before = after).
- Integration (`test/shotgun/clean_integration_test.rb`): a real undelivered session with an extra branch is listed with its name under `clean --dry-run`; settles the overview's `podman unshare git ls-remote` assumption.

---

## Deployment

Not applicable — listing text only; no record, flag or data change. Rollback is a revert.
