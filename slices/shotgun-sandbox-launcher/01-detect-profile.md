---
status: completed
completed: 2026-09-26
audited: ~
wave: 1
---

# Slice 01 — Detect capability profile from repo files

**Depends on:** none
**Parallel with:** none

**Done when:** `bundle exec rake test` passes with unit tests covering every detection rule against fixture repo trees; `exe/shotgun detect ~/dev/fixture-compose` (a dir containing `docker-compose.yml`) prints `compose`, and a plain fixture prints `repo`; exit code is 0 and unknown/missing repo exits non-zero with a message.

---

## Deliverables

### Gem scaffolding — `shotgun.gemspec`, `Gemfile`, `Rakefile`, `lib/shotgun/version.rb`

Minimal gem: `shotgun` with a binstub at `exe/shotgun`, Minitest via `Rake::TestTask`. Runtime dep: `toml-rb` (added in slice 02). No other deps.

### Profile model & detection — `lib/shotgun/profile.rb`

Functional core: profile constants and pure detection heuristics over a description of a repo directory. No I/O here — takes a `RepoFacts` struct so tests never touch the real FS.

```ruby
module Shotgun
  PROFILES = %w[repo compose gui gui-compose].freeze

  RepoFacts = Struct.new(:has_compose_file, :has_gui_markers, :name, keyword_init: true)

  class Profile
    # Detect maps facts to a profile. Both compose+gui → "gui-compose"; neither → "repo".
    # @param facts [RepoFacts]
    # @return [String] one of PROFILES
    def self.detect(facts)
      # compose && gui → "gui-compose"; compose → "compose"; gui → "gui"; else "repo"
    end
  end
end
```

### Repo scanning — `lib/shotgun/scan.rb`

Imperative edge of the core: turns a real directory into `RepoFacts`. Bounded (does not walk recursively; checks root-level filenames and reads top-level manifests like `package.json`, `Cargo.toml`, `meson.build`, `*.desktop` presence in `data/` or root).

```ruby
class Shotgun::Scan
  COMPOSE_FILES = %w[compose.yml compose.yaml docker-compose.yml docker-compose.yaml].freeze

  # ScanRepo builds RepoFacts for dir.
  # @param dir [String]
  # @return [RepoFacts]
  # @raise [Shotgun::Error] if dir doesn't exist
  def self.repo_facts(dir); end
end
```

### Shared error & CLI subcommand — `lib/shotgun/error.rb`, `exe/shotgun`

Thin shell: `shotgun detect <repo>` prints the profile name, one line. Missing dir → exit 2 with `shotgun: no such directory: <path>` on stderr.

```ruby
# exe/shotgun
case command
when "detect" then puts Shotgun::Scan.repo_facts(dir) |> Shotgun::Profile.detect
end
```

---

## Tests

- `Shotgun::Profile.detect` maps each of the four fact combinations to the expected profile (assertions over all four `RepoFacts`)
- `Shotgun::Scan.repo_facts` detects `docker-compose.yml`, `compose.yaml`, and `.desktop`-bearing fixtures under `Dir.mktmpdir`
- `Shotgun::Scan.repo_facts` raises `Shotgun::Error` for a nonexistent directory
- CLI (via `Open3`): `exe/shotgun detect <fixture>` prints `compose` and exits 0
- CLI: `exe/shotgun detect /nonexistent` exits non-zero with a message on stderr
