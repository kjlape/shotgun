---
status: completed
pitch: pitches/archive/sandbox-image-config.md
cycle_started: 2026-10-13
cycle_completed: 2026-10-14
audited: 2026-09-28
---

# Sandbox image configuration — Slice Overview

**Context:** Today every repo runs the same `Shotgun::Launch::DEFAULT_IMAGE` (`localhost/shotgun-agent:latest`). `.pi-sandbox` (`lib/shotgun/override.rb`) currently accepts only `profile`, `paths`, `git`; `Plan.for` (`lib/shotgun/plan.rb`) builds a `RepoLaunch` whose `image` is always nil and lets `Launch.podman_args` substitute the default. This cycle adds two optional, mutually exclusive keys — `image` (run a named image, pulling it if missing) and `containerfile` (build a per-repo image from a repo Containerfile behind a per-repo approval that re-prompts on content change) — plus a `shotgun scaffold` command that drops a contract-correct starting Containerfile. The image contract it must satisfy is fixed by `container/Containerfile`: user `dev`, uid/gid 65535, `WORKDIR /workspace`, `ENTRYPOINT /usr/local/bin/shotgun-entrypoint`.

**Scope:** This cycle touches `lib/shotgun/override.rb`, `lib/shotgun/plan.rb`, `lib/shotgun/approval.rb`, a new `lib/shotgun/images.rb`, `exe/shotgun`, a new `lib/shotgun/scaffold.rb`, and docs. It does not touch `container/Containerfile` (the default image is unchanged), `paths.rb` (no new host reach), compose/gui arg builders (they already honor `RepoLaunch#image`), or anything in the Rabbit Holes / No Gos (no publishing, digest pinning, scanning, per-branch images, build caching, or capability grants via Containerfile).

## Dependency Graph

```
01-image-key
├── 02-build-from-containerfile      (can start after 01)
      ├── 03-approval-and-reprompt   (requires 01 + 02)
      └── 04-scaffold-containerfile  (requires 01 + 02, parallel with 03)
            └── 05-wiring-docs-integration (requires 02 + 03 + 04)
```

## Parallelism Opportunities

### Wave 1 — config + image key (sequential)
- **01** `.pi-sandbox` gains `image`/`containerfile` keys (parsed, mutually exclusive); a named `image` flows through `Plan.for` into the launch and the summary line, and is pulled before launch when missing.

### Wave 2 — building (sequential after 01)
- **02** `containerfile` key builds a per-repo image via podman and enforces the image contract with a named-expectation failure message.

### Wave 3 — trust + convenience (two devs in parallel after 02)
- **03** per-repo approval of the Containerfile, remembered until its content changes, with a changed-instructions re-prompt.
- **04** `shotgun scaffold` writes a commented, buildable Containerfile and sets the `containerfile` key.

### Wave 4 — wiring (sequential, assembles Wave 3)
- **05** docs updates, end-to-end integration matrix, and the final acceptance pass.

## Architecture Conventions

Functional core / imperative shell as in the existing code: pure decision functions live in `lib/shotgun/*.rb` classes with shell-out side effects (podman pull/build) kept behind small, injectable seams the way `Plan.for` injects `running:` and `Approval.check` injects `store:`/`input:`/`output:`. `Override` stays a dumb data struct extended with `image`/`containerfile` fields; every new config key is validated at load time in `Override.load` with a `Shotgun::Error` naming the key. New podman interactions live in one new file, `lib/shotgun/images.rb`; approval bookkeeping extends `Shotgun::Approval` (its store records gain a `containerfile` entry only when a Containerfile is granted, exactly like the `git` key, so old approvals keep comparing equal). The Containerfile contract constants (uid/gid 65535, user dev, workdir /workspace) live in `Shotgun::Images` and are referenced by the scaffold, never duplicated.

## Build reconciliation (2026-10-13)

- Build order is 01 → 02 → 03 → 04 → 05. Wave 3 is serialized because both slices own `exe/shotgun`; file ownership takes precedence over the proposed parallelism.
- The existing CLI has no `--plan` command. Use its `SHOTGUN_NO_LAUNCH=1` planning path for CLI assertions; this must not pull or build images. Slice 05 adds the requested help output.
- `Plan` currently returns argv, not a launch object. Image/build metadata is an additive Plan contract; the CLI must not recover it by parsing argv.
- The default recipe uses three companion files (`storage.conf`, `containers.conf`, `entrypoint.sh`). Slice 04's single-file scaffold must embed these contents in the template rather than copy nonexistent repo files. Preserve the default recipe's behavior without editing `container/`.
- Unit verification uses a clean Ruby environment to avoid mise shims and unrelated native-extension warnings: `env PATH=/home/linuxbrew/.linuxbrew/bin:/usr/bin:/bin GEM_HOME=/home/linuxbrew/.linuxbrew/lib/ruby/gems/4.0.0 GEM_PATH=/home/linuxbrew/.linuxbrew/lib/ruby/gems/4.0.0 WAYLAND_DISPLAY=wayland-0 XDG_RUNTIME_DIR=/run/user/1000 bundle exec rake`. Baseline: 246 runs, 1380 assertions, zero failures/errors, 14 integration skips. Rootless Podman and the default image are available.
- Existing open bugs are outside this cycle; no fixes or closures are implied.
- Human decision: retain the weaker text-only image-contract preflight for this cycle; it does not establish actual built-image uid/gid or executable entrypoint correctness. Follow-up: `enhancements/verify-built-image-contract.md`. Final docs must state this limit rather than imply post-build verification.
