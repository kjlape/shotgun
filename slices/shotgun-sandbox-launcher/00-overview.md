---
status: planned
pitch: pitches/shotgun-sandbox-launcher.md
cycle_started: 2026-09-26
cycle_completed: ~
audited: 2026-09-26
---

# Shotgun: sandboxed launcher for agent work on client repos — Slice Overview

**Context:** Greenfield cycle. This repo currently contains only `idea.md` and the pitch; this cycle introduces the entire `shotgun` tool: a Ruby CLI (gem layout: `exe/shotgun` binstub, `lib/shotgun/`) that detects a capability profile from repo files, applies a checked-in `.pi-sandbox` override, and launches the agent process tree inside a rootless Podman container whose only writable host path is the repo (plus a per-project named volume). New files: `lib/shotgun/profile.rb` (detection + override), `lib/shotgun/launch.rb` (podman command construction), `lib/shotgun/runner.rb` (PTY exec — imperative shell).

**Scope:** This cycle touches profile detection, the override-file parser, and the four launcher profiles (`repo`, `compose`, `gui`, `gui-compose`) as podman invocations. It does not touch agent harnesses, container image builds/registries (images are assumed to exist or are a follow-up), resource caps, or any host-socket proxy.

## Dependency Graph

```
01-detect-profile
├── 02-override-file            (can start after 01)
└── 03-repo-profile-launch      (can start after 01, parallel with 02)
      ├── 04-compose-nested-engine   (requires 01 + 03, parallel with 05)
      └── 05-gui-wayland-profiles    (requires 03, parallel with 04)
            └── 06-cli-wiring        (requires 01 + 02 + 03 + 04 + 05)
```

## Parallelism Opportunities

### Wave 1 — Detection core (sequential)
- **01** the `Shotgun::Profile` model, detection heuristics over repo files, and a `shotgun detect` command that prints the detected profile — the contract every other slice builds on.

### Wave 2 — Override + first real launch (2 devs in parallel after Wave 1)
- **02** `.pi-sandbox` override file: profile pinning plus the explicit `paths` whitelist, applied on top of detection.
- **03** the `repo` profile launcher: rootless podman run with repo bind mount + named state volume + PTY, gated by integration tests against real Podman.

### Wave 3 — Heavier profiles (2 devs in parallel after 03)
- **04** `compose` profile: nested engine flags (fuse device, storage config) so the agent's compose stack can only bind-mount paths that exist inside the sandbox.
- **05** `gui` and `gui-compose` profiles: Wayland socket passthrough with the documented weaker guarantee.

### Wave 4 — Wiring (sequential, assembles everything)
- **06** the single `shotgun <repo> [args]` command: detect → override → launch, with the demo output format and error propagation.

## Architecture Conventions

Functional core / imperative shell:

- `lib/shotgun/profile.rb` is the **functional core**: pure methods over file-system facts (lists of files, parsed TOML). Detection and override resolution never shell out. Fully testable against fixture trees built in `Dir.mktmpdir`.
- `lib/shotgun/launch.rb` is split: profile → podman-argument array assembly is pure and unit-tested; the PTY/process handling lives in `lib/shotgun/runner.rb` (imperative shell), covered by opt-in integration tests (`SHOTGUN_INTEGRATION=1`) that skip when Podman is unavailable.
- `exe/shotgun` is the thin binstub: argument parsing, human output, exit codes. No logic lives here.
- Testing convention per slice: Minitest (`Rake::TestTask`, `test/` mirroring `lib/shotgun/`) — unit tests for core + argument assembly, one CLI-level test (running `exe/shotgun detect` via `Open3` on fixture repos), integration tests only where a real Podman is required (03, 04, 05, 06).
