---
status: completed
pitch: pitches/archive/byo-cli-coding-agent.md
cycle_started: 2026-12-05
cycle_completed: 2026-12-05
audited: ~
---

# Bring your own CLI coding agent Slice Overview

**Context:** Today the agent is hard-wired to pi: `Harness::AGENT = "pi"` (`lib/shotgun/harness.rb:35`) picks the one vetted forward list, `Plan.for` always forwards it (`lib/shotgun/plan.rb:111`), git mode's setup command defaults to it (`lib/shotgun/session.rb:240`), and the image's `CMD ["pi"]` (`container/Containerfile`) is the only agent installed. This cycle adds a small agent table (`lib/shotgun/agent.rb`, new) with pi, Claude Code and Codex; a `--agent` flag (`exe/shotgun` `take_flags`) and a `.pi-sandbox` `agent` key (`lib/shotgun/override.rb`, approval-gated via `lib/shotgun/approval.rb`); per-agent read-only forward lists in `Harness::VETTED`; a session-only writable agent home (podman `--tmpfs …,U`) plus onboarding/trust seeding and a binary check run in a small in-sandbox wrapper; per-agent egress hosts in `lib/shotgun/egress.rb`; and Claude Code and Codex in the default image.

**Scope:** Agent selection, forwarding, sandbox-local state, egress hosts, default image, docs. It does not touch profiles, masking, delivery, the approval store format for existing keys, or how pi launches.

## Calibration

| Metric | Value | Source |
|---|---|---|
| PRs sampled | 0 PRs; 6 recent cycle commits | `git log` on `cycle/unattended-app-readiness` (no PR flow: cycles land as branches) |
| Passed screen / failed | n/a | commits are not PRs; no review rounds or fix tails to screen |
| Median / p75 merged LOC (passing) | n/a | recent non-test lib/exe/container sizes: 25, 63, 207, 274, 503 |
| Inflation factor (passing) | 1.5× (default) | |
| Inflation factor (failing) | n/a | |
| Fix-tail rate | n/a | |
| Team norm | not established (<5 — 1.5× default used) | |

Estimates are bottom-up × 1.5 with `analogue: none (team norm not established)`; the recent commits above are cited as size sanity checks.

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| `@anthropic-ai/claude-code@2.1.337` (npm; native musl binary placed by its `install.cjs`; needs `libgcc libstdc++`) | `claude` in the default image | `06-ship-claude-code-and-codex-in-the-default-image` | verified: built in a scratch image, `claude --version` → `2.1.337 (Claude Code)` |
| `@openai/codex@0.174.0` (npm; static musl binary) | `codex` in the default image | `06-…` | verified: `codex --version` → `codex-cli 0.174.0` |
| `bubblewrap` (apk) | Codex's own sandbox; without it Codex warns and uses a bundled copy | `06-…` | verified: `codex exec --sandbox workspace-write` ran a command inside a repo-profile sandbox |
| podman `--tmpfs <dir>:…,U` (chown to the container user) | session-only writable agent home owned by dev | `02-forward-claude-code-sign-in` | verified on podman 6.1.4: dir owned `dev`, writable |
| `CLAUDE_CONFIG_DIR` puts `.claude.json` inside the config dir | onboarding/trust seed lands in the session-only home | `02-…` | verified: `.claude.json` written there by a real `claude -p` run |
| Claude Code skips onboarding/trust with `hasCompletedOnboarding` + `projects["/workspace"].hasTrustDialogAccepted` | interactive start without first-run screens | `02-…` | verified: seeded TUI went straight to the prompt; unseeded showed the theme picker |
| Codex hosts `chatgpt.com`, `auth.openai.com`, `api.openai.com` | egress allowlist | `05-allow-agent-hosts-under-egress` | sourced: OpenAI network recommendations (help.openai.com/articles/9247338); assumption for completeness |
| Claude Code hosts `api.anthropic.com`, `platform.claude.com` | egress allowlist | `05-…` | sourced: code.claude.com/docs/en/network-config |

## Ship Sequence

| # | Slice | Est LOC | Analogue | Job step (when / actor / progress / observed via) |
|---|---|---|---|---|
| 1 | `01-launch-an-agent-chosen-with-a-flag` | 150 | none (team norm not established) | when a user (or supervisor) passes `--agent claude`, the sandbox runs `claude` instead of pi, observed via the dry run's `agent: claude (--agent)` line and argv |
| 2 | `02-forward-claude-code-sign-in` | 120 | none | when the user runs `--agent claude`, Claude Code starts signed in without first-run screens, observed via `forwarding (read-only): ~/.claude/.credentials.json …` and an `agent home` line |
| 3 | `03-forward-codex-sign-in` | 75 | none | when the user runs `--agent codex`, Codex starts signed in with the workspace trusted, observed via the summary and argv |
| 4 | `04-pick-the-agent-in-pi-sandbox` | 70 | none | when a repo commits `agent = "claude"`, the user is asked once and later launches use Claude Code, observed via the approval prompt line |
| 5 | `05-allow-agent-hosts-under-egress` | 50 | none | when `--egress` is on with `--agent codex`, Codex's hosts pass the proxy, observed via `egress allow (codex): …` |
| 6 | `06-ship-claude-code-and-codex-in-the-default-image` | 30 | none | when the user builds the default image, `claude` and `codex` run in the sandbox with read-only credentials, observed via integration tests |

AGENTS.md waves: wave 1 is `01`; `02`–`05` would be the middle wave, but they share `harness.rb`, `plan.rb` and `profiles.md`, so they are built in sequence; `06` is last.

## Slice Audit

| Slice | Minimal | Sufficient | Right-sized | Floor (actor / axis / buys) | Notes |
|---|---|---|---|---|---|
| `01` | yes | yes | 150 ≤ 200 | user/supervisor picks an agent / none / — | pi path unchanged |
| `02` | yes | with 01 | 120 | Claude Code user / data variant / droppable per agent | |
| `03` | yes | with 01 | 75 | Codex user / data variant / reorderable after 02 | reuses 02's state-dir mechanism |
| `04` | yes | with 01 | 70 | repo owner / entry method / droppable | |
| `05` | yes | with 01 | 50 | egress user / business rule / droppable | |
| `06` | yes | with 02, 03 | 30 + tests | default-image user / workflow step / last | integration tests live here because they need the image |

**Procedure departures:** No `pitches/.reviews/byo-cli-coding-agent.md` exists and `stress-test-pitch` was not run: the caller's brief recorded the bet (unattended app readiness roadmap decision D1, 2026-12-05) and directed slicing directly. Docs are updated in the slice that changes behavior, with the README/ARCHITECTURE/roadmap/STATUS rows landing with slice 06. Calibration uses commits, not PRs (no PR flow in this repo).

**Verdict:** Six vertical slices, each observable through the dry run or a real launch; no wiring slice.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| A sandbox token refresh rotates the host's refresh token | 02, 03 | documented limit; never write tokens back | profiles.md "Agent credentials" limits |
| Host settings name hooks/plugins at host paths | 02 | documented; they fail inside | profiles.md |
| Image grows ~800 MB with two native agents | 06 | documented; custom images may omit them | `podman images` size |
| Codex interactive trust screen not exercised by tests (TUI) | 03 | trust is seeded in config; verified headless `codex exec` | manual |

### Ship checkpoints

- [x] After slice 01: `SHOTGUN_NO_LAUNCH=1 exe/shotgun --agent claude <repo>` prints `agent: claude (--agent)` and argv ends in the wrapper running `claude`
- [x] After slice 02: dry run lists `~/.claude/.credentials.json` forwarded and the `--tmpfs /home/dev/.claude` home
- [x] After slice 06: `SHOTGUN_INTEGRATION=1 bundle exec rake` runs `claude --version`/`codex --version` in the sandbox
- [x] Final: `shotgun --headless --agent claude <repo> -- claude -p …` answers from inside the sandbox
- [x] Size review (non-test lib/exe/container LOC, actual vs est): 01 192/150 (1.28×; the flag parsing and git-mode plumbing ran larger), 02 59/120 (0.49×), 03 53/75 (0.71×), 04 52/70 (0.74×), 05 30/50 (0.6×), 06 17/30 (0.57×). Total 403 vs 495 estimated.

### Build notes

- `.codex` joined `PROTECTED_DIRS` in slice 02 (one line with `.claude`), not 03.
- While building, three existing `plan_test.rb` tests (profile change, egress flags) were found below `private` and never ran; moved above it (`45ca548`), all pass.
- Verified live (real credentials, default image rebuilt): `--headless --egress --agent claude <repo> -- claude -p …` answered; `--egress --agent codex <repo> -- codex exec …` answered; both through the proxy with `defaults = false`. Refused (not needed): `github.com` (plugin marketplaces), Codex's `ab.chatgpt.com` and `*.oaiusercontent.com`.
- Not exercised by tests: Codex's interactive TUI with the seeded trust (headless `codex exec` verified); Claude Code's interactive start with the seed was verified manually (no theme picker, no trust dialog).

## Architecture Conventions

Functional core: `Shotgun::Agent` (new) is data plus pure argv builders (`args`, `command`), like `Mask`/`Egress`. `Harness` stays the single vetted forward list and audit comment. `Plan.for` orchestrates; `exe/shotgun` parses flags. Every host path forwarded is checked by `Harness.binds_for`/`check_target` against `Paths.home_exposure`/`protected_hit`; the agents' host dirs join `Paths::PROTECTED_DIRS` (the matching `paths.rb` check the hard rule requires). Sandbox-only paths (tmpfs home, side path for Codex's config) touch no host path.
