---
status: completed
pitch: pitches/archive/recoverable-session-delivery.md
cycle_started: 2026-10-23
cycle_completed: 2026-10-23
audited: 2026-10-23
---

# Recoverable session delivery Slice Overview

**Context:** `shotgun deliver` today refuses the whole batch when any session is dirty or uninspectable: `Deliver.preflight` raises `Blocked` (`lib/shotgun/deliver.rb:167-183`), `prepare` never fetches (`deliver.rb:122-123`), and `CLI.deliver` prints `blocked_lines` and returns 2 (`exe/shotgun:252-255`). This cycle makes the held-back state per session: clean sessions deliver, dirty or uninspectable ones are held back whole with a reason and a safe way to look, and cleanup's discard warning names uncommitted work. It extends `lib/shotgun/deliver.rb`, `exe/shotgun` (`CLI.deliver`), `lib/shotgun/clean.rb`, and `docs/profiles.md`.

**Scope:** Delivery of git-mode sessions, the held-back message, and the clean warning wording. It does not capture or preserve uncommitted work, add commands, deliver dirty sessions' commits, or touch the other-branch problem (sibling pitch `recover-other-session-branches`).

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| `cycle/concurrent-sessions` merged to master (`Deliver::Failed`, `prepare(..., failures:)`, per-item `create_branches`, `failure_lines`) | Both cycles rewrite `prepare` and `CLI.deliver`; slice 01 is written against the merged shape and must not re-implement per-session isolation | outside this cycle (human lands it; built on `cycle/concurrent-sessions-verify-and-fix`, see `docs/STATUS.md:45`) | **assumption**, not yet on master; see Risks |
| `podman unshare ls` readable over a session volume | Peek hint command | `02-safe-peek-hint` | probed on an empty host-owned volume (podman 6.1.4); a subuid-owned volume with agent files is unconfirmed |
| `Shotgun::WorkspaceStatus.dirty?`, `Deliver.check_clone`, `Deliver.mountpoint` | Inspection already exists | already present | `lib/shotgun/workspace_status.rb:37`, `deliver.rb:66`, `deliver.rb:92` |
| New libraries, tools, config, migrations | none | n/a | none |

## Dependency Graph

```
01-hold-back-dirty-sessions
├── 02-safe-peek-hint               (after 01)
└── 03-name-uncommitted-work-in-clean   (after 01, parallel with 02)
```

## Parallelism Opportunities

### Wave 1 — Per-session hold-back (sequential)
- **01** `prepare` returns held-back problems instead of raising; clean sessions deliver; CLI reports them and exits 2; docs updated. This is also the wiring: it connects preflight, CLI output and exit status.

### Wave 2 — Message and cleanup (2 in parallel after Wave 1)
- **02** the held-back warning gains the workspace location and a host-safe look command (or says none is offered)
- **03** `clean`'s undelivered warning and confirm name uncommitted work

## Slice Audit

| Slice | Minimal | Sufficient | Notes |
|---|---|---|---|
| `01-hold-back-dirty-sessions` | Every deliverable maps to "clean delivers, dirty held whole, reasons separate, non-zero exit, retry"; no new commands | Builds on `Problem`/`Blocked` already in `deliver.rb:37-51`; needs only the prerequisite cycle | Includes the docs/profiles.md rewrite of the "refuses the whole batch" bullet so docs are never wrong between slices |
| `02-safe-peek-hint` | Only the hint lines and their safety test | Needs 01's held-back lines | Kept separate because it carries the one feasibility risk and the pitch's stop condition (omit command if unsafe) |
| `03-name-uncommitted-work-in-clean` | Wording only, no new flags or confirmation | Independent of delivery code; depends on 01 only for the "held back" vocabulary | Pitch says discard stays a flag with no stronger confirmation; none added |

**Verdict:** minimal and sufficient at 3 slices, well under a cycle. The pitch's "cleanup treats a held-back session as undelivered" needs no code: held-back records are never written `delivered`, so `Clean.classify` (`clean.rb:30-40`) already buckets them undelivered; slice 01 pins that with a test. No slice for a sibling-pitch concern.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| The concurrent-sessions cycle is unmerged and documents the opposite rule: its `prepare` comment says preflight is "deliberately all or nothing" so clean sessions don't hide dirty work behind a delivered mark (verify-and-fix branch, `deliver.rb` prepare comment) | `01` | This pitch's answer is that held-back sessions are never marked delivered and keep storage. Land that cycle first, then rewrite that comment and `docs/ARCHITECTURE.md` text it added. If it isn't merged, 01's Builder rebases onto it first | `git merge-base --is-ancestor cycle/concurrent-sessions master` before dispatching 01 |
| A held-back session ends marked delivered (pitch stop condition) | `01` | Test asserts record bytes unchanged and `delivered` false for every held-back kind, through CLI | `cli_deliver_test` held-back test passes |
| Peek hint unsafe or unreadable on a real subuid-owned volume | `02` | Hint uses only `podman unshare ls -lAb --` on the mountpoint (no Git, no agent files executed); if a Builder finds it unusable, ship without a command and say so (pitch Decision 5) | Manual check against one real session volume noted in the Builder report |
| Agent-controlled text (session ids, file names, error detail) reaching the terminal | `01`, `02` | Reuse `Deliver.printable`; shell-quote the mountpoint with `Shellwords` | tests with control characters in id/detail |
| Partial-failure exit and output now mix with the cycle's `Failed` lines | `01` | One exit path: 2 whenever held back or failed; held-back lines print after the footer | CLI test with one held-back + one failing + one clean |

### Wave checkpoints

- [ ] Before Wave 1: `cycle/concurrent-sessions` is on master and `bundle exec rake` is green
- [ ] After Wave 1: `bundle exec rake` passes; a dirty+clean batch delivers the clean one, warns on the dirty one, exits 2, leaves its record untouched
- [ ] After Wave 2: `bundle exec rake` passes, including `profiles_doc_test`; warnings carry a peek command (or the explicit no-command note) and `clean --all`'s warning names uncommitted work
- [ ] Final: "a batch containing one dirty and one clean session delivers the clean one, reports the dirty one with a reason and a safe way to look, and exits non-zero" is observable in `test/shotgun/cli_deliver_test.rb`

## Architecture Conventions

Functional core / imperative shell as in the repo: `Deliver` (`lib/shotgun/deliver.rb`) mixes host git/podman IO with pure line builders (`blocked_lines`, `header`, `line`, `footer`); `Clean` (`lib/shotgun/clean.rb`) keeps classification and wording pure with IO only in `remove`; `exe/shotgun` `CLI.deliver`/`CLI.clean` is the shell that writes records, prints and picks exit codes (`exe/shotgun:225`, `:285`). New wording goes in pure `Deliver`/`Clean` class methods taking plain data and returning lines, so tests assert exact strings; only the CLI writes records. Tests follow `test/shotgun/deliver_test.rb` (plain-directory clones, `wrap: []`) and `test/shotgun/cli_deliver_test.rb` (PATH podman shim; `unshare` execs its args). Hard rule from AGENTS.md: nothing here widens what the sandbox sees, and no host Git runs inside a session workspace.
