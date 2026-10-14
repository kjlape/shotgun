---
status: completed
completed: 2026-09-26
audited: ~
wave: 2
---

# Slice 02 — .pi-sandbox override file (profile pin + explicit paths)

**Depends on:** 01-detect-profile
**Parallel with:** 03-repo-profile-launch

**Done when:** `bundle exec rake test` passes covering override parsing and precedence; `exe/shotgun detect <fixture-with-override-saying-compose>` prints `compose` even though the repo's files would detect `repo`; an override with `paths = [...]` and a forbidden entry (e.g. `~`) produces a clear error. No container is launched in this slice.

---

## Deliverables

### Override model & parser — `lib/shotgun/override.rb`

Functional core: minimal TOML surface (via `toml-rb`) — exactly `profile` (string) and `paths` (array of strings). Anything else is an error, per the pitch's "don't turn the override file into a config system."

```ruby
class Shotgun::Override
  Override = Struct.new(:profile, :paths, keyword_init: true)

  # Parses ./.pi-sandbox. Missing file → Override.new(profile: nil, paths: []), no error.
  # Unknown keys, unknown profile values, or malformed TOML → Shotgun::Error with a
  # descriptive message naming the offending key.
  # @param repo_dir [String]
  # @return [Override]
  def self.load(repo_dir); end

  # Single precedence function: override wins over detection; both compose+gui extra
  # paths and an override compose pin compose.
  # @return [Array<String, Array<String>>] [resolved_profile, extra_paths]
  def self.resolve(detected, override); end
end
```

### Path validation — `lib/shotgun/paths.rb`

Functional core: expand `~` (via `ENV["HOME"]`, never shell), reject `$HOME` itself or any ancestor of `$HOME` — the pitch's "never $HOME" No Go. Relative paths resolve against the repo root.

```ruby
class Shotgun::Paths
  # Expands and validates extra host paths.
  # @param repo_dir [String]  @param raw [Array<String>]
  # @return [Array<String>] absolute whitelisted paths
  # @raise [Shotgun::Error] on "$HOME", "", or paths outside the allowed classes
  #   (repo-relative or dotted-home entries like "~/.bundle")
  def self.expand_and_validate(repo_dir, raw); end
end
```

### CLI update — `exe/shotgun`

`shotgun detect <repo>` now applies the override: prints the resolved profile, and with `--paths` prints the resolved whitelist, one path per line, after a `paths:` line. Invalid override file → exit 2 with the parser's message.

---

## Tests

- `Shotgun::Override.load` parses a valid `.pi-sandbox` (`profile = "compose"`, `paths = ["~/.bundle", "tmp/"]`) from a fixture dir
- `Shotgun::Override.load` raises on unknown keys (e.g. `memory = "4g"`) and unknown profile values, message names the key
- `Shotgun::Override.resolve` proves precedence: detection `repo` + override `compose` → `compose`; no override → detected value unchanged
- `Shotgun::Paths.expand_and_validate` rejects `paths = ["~"]` and empty entries; expands `~/.bundle` against `ENV["HOME"]` and `tmp/` against the repo root
- CLI: `exe/shotgun detect` on a repo whose files detect `repo` but whose `.pi-sandbox` pins `compose` prints `compose`
- CLI: `exe/shotgun detect --paths` on an invalid override exits 2 and prints the reason
