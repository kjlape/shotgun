---
status: completed
pitch: pitches/archive/shotgun-sandbox-launcher.md
cycle_started: 2026-09-26
cycle_completed: 2026-09-26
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

## Orchestration Protocol (subagents)

Each slice is implemented by a dedicated subagent working in an isolated git worktree. The orchestrator provisions worktrees, dispatches agents wave-by-wave (parallel waves as concurrent subagents), merges in dependency order, and tears worktrees down.

### Worktree provisioning

Worktrees live in a gitignored `./worktrees/` dir inside this repo — one per slice. Each agent branch is forked from `master` and seeded with a single committed `.keep` file so the branch is never empty and the worktree can be created/removed cleanly.

Run once before the first agent, from the repo root:

```sh
printf 'worktrees/\n' >> .gitignore && git add .gitignore && git commit -m "gitignore ./worktrees"
```

Per slice `NN-slug`, provision its worktree and seed branch:

```sh
slug=NN-slug                       # e.g. 01-detect-profile
mkdir -p worktrees
branch=agent/${slug}
worktree=worktrees/${slug}

git worktree add -b "$branch" "$worktree" master
cd "$worktree" && touch .keep && git add .keep && git commit -m "seed ${slug}" && cd -
```

Every agent dispatch names its worktree path explicitly (`worktrees/<NN-slug>/`) so no two agents ever share a working copy, and parallel agents never see each other's uncommitted edits.

### Dispatch order

Follow the wave structure exactly — a subagent may only be dispatched once every slice it depends on is merged into `master`:

1. **Wave 1 (sequential):** dispatch one subagent for **01** in `worktrees/01-detect-profile/`. Merge to `master` before continuing — 02 and 03 both depend on the detection contract.
2. **Wave 2 (parallel):** dispatch two subagents concurrently — **02** in `worktrees/02-override-file/` and **03** in `worktrees/03-repo-profile-launch/` (each forked from post-01 `master`).
3. **Wave 3 (parallel, after 03 merges):** dispatch two subagents concurrently — **04** in `worktrees/04-compose-nested-engine/` (forked from post-01+03 `master`) and **05** in `worktrees/05-gui-wayland-profiles/` (forked from post-03 `master`).
4. **Wave 4 (sequential):** after 04 and 05 merge, dispatch one subagent for **06** in `worktrees/06-cli-wiring/` against the fully assembled tree.

### Per-agent instructions

Each subagent is told:
- its worktree path (work exclusively there; never touch `worktrees/` siblings or the main checkout);
- the slice file to implement (`slices/archive/shotgun-sandbox-launcher/<NN-slug>.md`), read in full before coding;
- the interfaces it must respect that were established by earlier waves (e.g. `Shotgun::Profile.detect` for 02–05, the argument-array assembly contract for 06);
- the done-when criteria from its slice file, which it must satisfy (tests green in its own worktree) before reporting back.

### Merge & teardown

After an agent reports success:

```sh
git merge --no-ff agent/NN-slug   # from repo root; run the slice's tests on the merged tree
git worktree remove worktrees/NN-slug
git branch -d agent/NN-slug       # only after the merge is confirmed good
```

On a failed merge or red tests, do **not** delete the worktree — fix forward in it or re-dispatch the agent with the failure details.

## Architecture Conventions

Functional core / imperative shell:

- `lib/shotgun/profile.rb` is the **functional core**: pure methods over file-system facts (lists of files, parsed TOML). Detection and override resolution never shell out. Fully testable against fixture trees built in `Dir.mktmpdir`.
- `lib/shotgun/launch.rb` is split: profile → podman-argument array assembly is pure and unit-tested; the PTY/process handling lives in `lib/shotgun/runner.rb` (imperative shell), covered by opt-in integration tests (`SHOTGUN_INTEGRATION=1`) that skip when Podman is unavailable.
- `exe/shotgun` is the thin binstub: argument parsing, human output, exit codes. No logic lives here.
- Testing convention per slice: Minitest (`Rake::TestTask`, `test/` mirroring `lib/shotgun/`) — unit tests for core + argument assembly, one CLI-level test (running `exe/shotgun detect` via `Open3` on fixture repos), integration tests only where a real Podman is required (03, 04, 05, 06).
