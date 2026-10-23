---
status: completed
pitch: pitches/archive/deliver-uncommitted-changes-warning.md
cycle_started: 2026-10-11
cycle_completed: 2026-10-11
audited: ~
---

# Warn About Uncommitted Changes During Delivery — Slice Overview

**Context:** `Shotgun::CLI.deliver` in `exe/shotgun` selects ended, undelivered sessions and calls `Deliver.prepare` in `lib/shotgun/deliver.rb` before marking empty sessions delivered or creating review branches. Today `prepare` checks clone redirects and fetches commits, but never checks the workspace, so both unfinished edits and dirty zero-commit sessions can disappear from pending bookkeeping. This cycle adds a read-only workspace inspector, a batch preflight before any fetch, and explicit stderr diagnostics while keeping the existing commit-delivery and pending-reminder contracts.

**Scope:** Inspect eligible session workspaces for ordinary Git-visible staged, unstaged, deleted, conflicted and nonignored untracked work; refuse the entire batch with exit 2 on dirtiness or inspection failure. Do not capture changes, repair workspaces, inspect nested repositories recursively, revisit delivered sessions, recover missing storage, add flags, change mounts or implement cleanup policy.

## Dependency Graph

```text
01-refuse-dirty-workspaces
└── 02-report-blocked-batches  (requires 01; completes reporting and integration)
```

## Parallelism Opportunities

### Wave 1 — Safe inspection and refusal (sequential)
- **01** Establishes `WorkspaceStatus.dirty?`, uses a trusted temporary Git context rather than the clone's executable configuration, and checks the entire eligible batch before fetching. A dirty single-session delivery exits 2 without changing branches, records or session contents; the first inspection problem blocks a multi-session invocation too.

### Wave 2 — Batch diagnostics and final wiring (sequential after Wave 1)
- **02** Collects every dirty session and inspection error, renders actionable diagnostics, proves blocked records still appear in existing pending reminders, and verifies refusal followed by successful delivery with real rootless Podman volumes. Updates the delivery documentation.

No independent middle wave is justified: both slices extend the same preparation/CLI boundary. Splitting inspection, orchestration and tests into parallel layers would either overlap edits or leave the first slice without observable command behavior. Each slice is an end-to-end increment; the second completes the pitch rather than adding a test-only layer.

## Architecture Conventions

- **Functional core:** `Deliver::Problem` values and refusal formatting in `lib/shotgun/deliver.rb` describe outcomes without performing I/O. Existing `Session.pending` and `Session.pending_count` remain the source of eligibility and reminders; no new record keys or persisted dirty status.
- **Imperative shell:** New `lib/shotgun/workspace_status.rb` reads the checked session clone through an injected command prefix, defaulting to `Deliver::UNSHARE` at the call site. Real volume reads and temporary inspection files are handled in the same `podman unshare` invocation; plain-directory tests use `wrap: []`. `podman unshare` grants file access, not a security sandbox: all commands/scripts are application-owned, never session-provided.
- **Orchestration:** `Deliver.prepare(repo_dir, records, mountpoint:, wrap:)` keeps its public success result `[items, empty]`. Its preflight resolves each mountpoint once, validates and inspects every existing clone, and must succeed before fetching into host temporary refs. `nil` mountpoints retain the existing gone-volume semantics, but no empty/gone record is returned for marking when another session blocks the batch.
- **CLI:** `Shotgun::CLI.deliver(argv)` remains noninteractive with exit 0 for existing clean success/empty paths and exit 2 for refusals. It renders typed batch problems before its generic `Shotgun::Error` rescue. A blocked batch prints no success header, footer or `nothing to deliver` on stdout.
- **Git trust boundary:** Run `Deliver.check_clone` before any reader of agent Git data. Inspection uses a disposable trusted Git directory, explicit session worktree, isolated configuration/environment and no helpers, not an ordinary `git -C session status`. Only trusted temporary metadata may be written. Existing host-user fetch, fsck, no-remotes and atomic branch creation remain unchanged.
- **Semantics:** Respect normal workspace `.gitignore` and local `info/exclude` rules without inventing a broader preservation audit. Ignore untracked ignored files; still detect tracked files matching ignore rules. Inspect top-level gitlink/index changes without executing nested Git; do not recursively inspect submodule/nested worktrees.
- **Safety and scope:** No new host mount or path exposure, so no change to `Paths::PROTECTED_DIRS`, approvals or profiles. Unsupported Git formats/settings that prevent a reliable safe check are inspection errors, never clean results. Do not turn this into a configurable Git compatibility framework or stronger concurrency/preservation promise.
- **Verification:** Follow `docs/WORKFLOW.md`: unit tests use temporary real Git repos; subprocess CLI tests reuse the Podman PATH shim; real volume coverage is gated by `SHOTGUN_INTEGRATION=1`. Update `docs/profiles.md`, `README.md` and `docs/ARCHITECTURE.md` because their current fetch-only/empty-session descriptions become inaccurate. Leave audit metadata unset for the separate audit step.
