---
status: completed
completed: 2026-10-13
audited: 2026-09-28
wave: 2
---

# Slice 02 — build a per-repo image from a repo Containerfile

**Depends on:** 01-image-key
**Parallel with:** none

**Done when:** a repo with `containerfile = "sandbox/Containerfile"` and a pre-existing approval-less path stubbed to approved builds a tagged image named from the repo slug and launches with it; a Containerfile that breaks the contract (wrong uid, wrong user, wrong workdir) fails at launch with an error naming which expectation broke; unit + CLI tests pass in `bundle exec rake`.

---

## Deliverables

### Build + contract check — `lib/shotgun/images.rb`

```ruby
# Per-repo tag: deterministic, one image per repo (No Go: no per-branch/per-profile images).
#   localhost/shotgun-<repo slug>:repo     (Slug supplies the slug; see lib/shotgun/slug.rb)
def self.repo_image(repo_dir) -> String

# Reads the Containerfile, checks the contract, builds, returns the image name.
# @param repo_dir [String]  @param rel_path [String] containerfile key as written
# @param runner shell seam as in ensure_pulled
# @raise [Shotgun::Error] when the file is missing, unreadable, or breaks the contract —
#   message names the expectation, e.g.
#   "sandbox/Containerfile: must run as user 'dev' with uid/gid 65535 (found: USER app)"
def self.build(repo_dir, rel_path, runner: method(:shell)) -> String
```

Contract check reads the Containerfile *text* (cheap, before any build): requires `USER dev`, uid/gid 65535 matching `Launch::AGENT_UID`, `WORKDIR /workspace`, and an `ENTRYPOINT` present. It does **not** require the default recipe line-for-line — the contract, not the recipe, is the guarantee. Check before build so a broken file fails with the named expectation instead of a podman error. Build command: `podman build -t <repo_image> -f <abs path> <repo_dir>` (context is the repo root so `COPY` of repo files works).

### Plan wiring — `lib/shotgun/plan.rb`

When `override.containerfile` is set, `Plan.for` resolves `Shotgun::Images.build(...)` into `launch.image` (build happens before argv construction; approval gating from slice 03 wraps this in the next step of the pipeline) and adds a summary line `image: <repo_image> (built from sandbox/Containerfile)`. A build failure raises `Shotgun::Error` — no launch, no partial state.

---

## Tests

- `Shotgun::Images::repo_image` is stable for the same repo and differs across two fixture repos
- `Shotgun::Images::build` raises `Shotgun::Error` naming the expectation for each broken fixture: `USER app`, no `WORKDIR /workspace`, missing `ENTRYPOINT`
- `Shotgun::Images::build` raises `Shotgun::Error` when the containerfile path doesn't exist
- `Shotgun::Images::build` invokes the injected runner with `podman build -t localhost/shotgun-<slug>:repo -f <abs> <repo>` and returns the tag on runner success
- `Shotgun::Plan::for` with `containerfile` set and a stubbed build: argv ends with the per-repo tag; summary contains the built-from line
- CLI: `shotgun --plan` on a fixture with a contract-passing Containerfile and a stubbed build seam prints the built-from summary line
- Integration (`SHOTGUN_INTEGRATION=1`): full slice deferred to 05; here only a marked test that `podman build` succeeds on a copy of `container/Containerfile` (proves the contract check doesn't reject the real default recipe)
