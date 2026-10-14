---
status: completed
completed: 2026-09-27
audited: ~
wave: 1
---

# Slice 01 — Grant the git capability via `git = true`

**Depends on:** none
**Parallel with:** none

**Done when:** `bundle exec rake` passes with new tests proving that a repo whose `.pi-sandbox` contains `git = true` (a) parses into an override with `git: true`, (b) is refused with a `Shotgun::Error` when the resolved profile is anything but `repo`, (c) produces an `Approval::Request` whose lines include `git: host repo read-only at /host, agent commits in a private clone at /workspace`, and (d) is refused at launch until the user approves (or `--yolo`). Approvals saved before this slice (`{"profile","paths"}` records) still match for repos that don't set `git`, so upgrading prompts nobody again. Mounts are unchanged in this slice; slice 02 changes them.

---

## Deliverables

### Override parsing — `lib/shotgun/override.rb`

Add `git` to `ALLOWED_KEYS`. It must be a TOML boolean; anything else raises `Shotgun::Error`. `Override::Override` gains a `git` field defaulting to `false`.

```ruby
Override = Struct.new(:profile, :paths, :git, keyword_init: true)

# In load: parsed[:git] must be true, false, or absent
#   raise Shotgun::Error, "#{FILENAME}: git must be true or false" otherwise
# Override.new(profile: profile, paths: paths, git: parsed[:git] || false)
```

`Override.resolve` keeps its `[profile, paths]` return and gains the profile check, so every caller (`Plan.for` and `shotgun detect`) rejects the combination:

```ruby
# @raise [Shotgun::Error] "#{FILENAME}: git = true needs the repo profile (resolved: #{profile})"
#   when override.git and the resolved profile != "repo"
def self.resolve(detected, override)
```

### Approval of the grant — `lib/shotgun/approval.rb`

`Approval.request` gains a `git:` keyword. The key goes into the record **only when true**, so records saved before this slice keep matching (`approved?` compares hashes exactly).

```ruby
Request = Struct.new(:repo, :profile, :detected, :paths, :git, keyword_init: true)
# to_record: base = {"profile" => profile, "paths" => paths}
#            git ? base.merge("git" => true) : base
# lines: append "git: host repo read-only at /host, agent commits in a private clone at /workspace" when git
# request(repo_dir, detected:, profile:, raw:, hosts:, git: false)
# still returns nil when nothing is beyond the default (git false, pin equal, no ~/ paths)
```

### Plan wiring — `lib/shotgun/plan.rb`

`Plan.for` passes `override.git` to `Approval.request`. Nothing else changes in this slice.

---

## Tests

- `Shotgun::OverrideTest#test_git_true_parses` — `git = true` yields `git: true`; absent yields `false`; `git = "yes"` and `git = 1` raise `Shotgun::Error`
- `Shotgun::OverrideTest#test_git_requires_repo_profile` — `git = true` with `profile = "compose"` (and with a detected `compose` fixture and no pin) raises `Shotgun::Error` naming the resolved profile; with `repo` it resolves normally
- `Shotgun::ApprovalTest#test_git_request_lines_and_record` — `git: true` adds the line and `"git" => true` to `to_record`; `approved?` is false until an exact-match record exists
- `Shotgun::ApprovalTest#test_legacy_record_still_approved` — a store holding `{"profile" => "compose", "paths" => [...]}` approves the same request built with `git: false`
- CLI (`test/shotgun/cli_approval_test.rb`, launch path with `SHOTGUN_NO_LAUNCH=1`): `shotgun <repo>` with `git = true`, no saved approval and no TTY prints the `git:` request line on stderr and exits 2 with "not approved"; with `--yolo` it launches; `shotgun detect <repo>` on a compose fixture with `git = true` exits 2 with the repo-profile error
- Fixtures: `test/fixtures/override_git/` (repo, `git = true`), `test/fixtures/override_git_compose/` (compose files, `git = true`)
