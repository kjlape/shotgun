---
status: completed
completed: 2026-10-14
audited: 2026-09-28
wave: 3
---

# Slice 04 — `shotgun scaffold` writes a starting Containerfile

**Depends on:** 01-image-key + 02-build-from-containerfile (for `Images` contract constants and the default recipe source)
**Parallel with:** 03-approval-and-reprompt

**Done when:** `shotgun scaffold` in a fixture repo creates `sandbox/Containerfile` containing the default image's recipe with customization comments, adds/updates `containerfile` in `.pi-sandbox`, exits 0, prints what it created; running it twice fails rather than clobbering; it never prompts, builds, or launches; unit + CLI tests pass in `bundle exec rake`.

---

## Deliverables

### Scaffold command — `lib/shotgun/scaffold.rb` (new)

Pure decision + one file write + one config edit; the CLI wires IO.

```ruby
class Shotgun::Scaffold
  DEFAULT_REL_PATH = "sandbox/Containerfile"

  # @param repo_dir [String]  @param rel_path [String] target Containerfile path
  # @return [String] the Containerfile text: the default recipe (container/Containerfile,
  #   embedded as a frozen template constant here — NOT read from the installed image —
  #   with comment markers at the customizable parts: the apk/npm package lists)
  def self.containerfile_text

  # @raise [Shotgun::Error] when the target file already exists (never overwrite)
  # Writes the file (creating dirs), then adds `containerfile = "<rel_path>"` to
  # .pi-sandbox — appending to existing TOML, creating the file if absent; refuses to
  # touch it if `image` or another `containerfile` key is already set (Override.load's
  # rules apply).
  def self.run(repo_dir, rel_path: DEFAULT_REL_PATH)
end
```

### CLI — `exe/shotgun`

`shotgun scaffold [--file <path>]`: calls `Scaffold.run`, prints the created path and the config line it set. No prompt, no build, no approval side effects — the next `shotgun` launch treats it like any new Containerfile (slice 03's prompt).

---

## Tests

- `Shotgun::Scaffold::containerfile_text` passes `Shotgun::Images`' contract check (reuse the checker from slice 02 — proves pass-by-construction) and contains the customization comment markers
- `Scaffold.run` creates the file with dev-writable perms and appends `containerfile = "sandbox/Containerfile"` to an existing `.pi-sandbox` that has `profile` set (profile preserved)
- `Scaffold.run` raises `Shotgun::Error` when the target exists, and when `.pi-sandbox` already sets `image` (mutual-exclusion honored)
- `Scaffold.run` on a repo with no `.pi-sandbox` creates it containing only the containerfile line
- CLI: `shotgun scaffold` exits 0, prints both paths; second invocation exits non-zero with the exists error; a subsequent `shotgun --plan` shows the built-from line from slice 02's wiring
