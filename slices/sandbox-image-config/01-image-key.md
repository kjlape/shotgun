---
status: completed
completed: 2026-09-28
audited: 2026-09-28
wave: 1
---

# Slice 01 — parse image/containerfile keys and run a named image

**Depends on:** none
**Parallel with:** none

**Done when:** `bundle exec rake` passes with new unit + CLI tests proving: `.pi-sandbox` with `image = "quay.io/me/rust-dev:latest"` produces a `podman run … quay.io/me/rust-dev:latest` argv and a `image: quay.io/me/rust-dev:latest` summary line; setting both `image` and `containerfile` raises `Shotgun::Error` naming both keys; omitting both leaves argv and summary byte-identical to today's.

---

## Deliverables

### Config parsing — `lib/shotgun/override.rb`

Extend `Override.load` and the `Override` struct. Parsing stays pure; no podman here.

```ruby
Override = Struct.new(:profile, :paths, :git, :image, :containerfile, keyword_init: true)

ALLOWED_KEYS = %w[profile paths git image containerfile].freeze

# in load, after the git check:
image = parsed[:image]
raise Shotgun::Error, "#{FILENAME}: image must be a string" unless image.nil? || image.is_a?(String)
containerfile = parsed[:containerfile]
raise Shotgun::Error, "#{FILENAME}: containerfile must be a string" unless containerfile.nil? || containerfile.is_a?(String)
if image && containerfile
  raise Shotgun::Error, "#{FILENAME}: image and containerfile are mutually exclusive; pick one"
end
Override.new(profile: profile, paths: paths, git: git, image: image, containerfile: containerfile)
```

(Empty-string values are treated as absent: normalize `""` to `nil` so `image = ""` doesn't produce a broken argv.)

### Plan wiring — `lib/shotgun/plan.rb`

`Plan.for` passes the override's image into the launch and summary. `containerfile` is *parsed* here but not yet acted on beyond a clear "not supported yet" error if it's set without slice 02 — actually slice 02 lands before any user can reach that path in a shipped build, so in this slice setting `containerfile` alone simply parses fine and falls through with the default image (slice 02 replaces the fall-through).

```ruby
launch = RepoLaunch.new(..., image: override.image, ...)
# summary, right after the profile line:
*(["image: #{override.image}"] if override.image),
```

### Pull-if-missing — `lib/shotgun/images.rb` (new) + `exe/shotgun`

One imperative-shell module for podman image operations, shared by later slices.

```ruby
class Shotgun::Images
  # @param image [String]  @param runner [#call(symbol, *args) -> String] shell seam
  #   (defaults to Open3 capture3 of `podman`); raised as Shotgun::Error on failure
  # No-op when `podman image exists <image>` succeeds; otherwise `podman pull <image>`.
  def self.ensure_pulled(image, runner: method(:shell))
end
```

`exe/shotgun` calls `Shotgun::Images.ensure_pulled(plan_image)` only when the plan's launch image is set and only right before exec-ing the argv (after `Approval.check`), so a failed pull never runs after an unapproved prompt.

---

## Tests

- `Shotgun::Override::load` returns `image: "quay.io/me/rust-dev:latest", containerfile: nil` for a `.pi-sandbox` with only `image`
- `Shotgun::Override::load` raises `Shotgun::Error` mentioning both key names when `image` and `containerfile` are both set
- `Shotgun::Override::load` raises `Shotgun::Error` for `image = 1` and for `image = ""`… normalized to nil (assert the nil case, the type error case)
- `Shotgun::Plan::for` with `image` set: argv ends with the named image; summary includes `image: <name>` (inject/stub as `plan_test.rb` does today)
- `Shotgun::Plan::for` with no keys: argv and summary unchanged vs. a fixture without `.pi-sandbox` (regression guard)
- `Shotgun::Images::ensure_pulled` shells out to `podman pull` exactly once when the injected existence probe returns false; zero shells when it returns true
- CLI: `shotgun --plan` (or the plan-printing path used by `cli_test.rb`) in a fixture repo with `image = "localhost/foo:1"` prints `image: localhost/foo:1`
