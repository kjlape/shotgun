---
status: completed
pitch: pitches/archive/herdr-state-broker.md
cycle_started: 2026-12-05
cycle_completed: 2026-12-05
audited: ~
---

# In-band agent state for herdr Slice Overview

**Context:** A session's lifecycle is machine-readable (`lib/shotgun/lifecycle.rb`, `Lifecycle::Events` at `lifecycle.rb:57`), but what the agent is doing inside it is not: herdr guesses from the pane's screen, and its own integrations can't report from a sandbox without its control socket (`spikes/herdr-interface/report.md`, Q5). This cycle adds a host-side state broker (`lib/shotgun/state_broker.rb`, new): a per-session directory under `~/.local/state/shotgun/agent-state/<id>/` holding one FIFO and a tiny `sh` reporter, mounted read-only into the sandbox (`Launch.podman_args`, `lib/shotgun/launch.rb:60`) after a dedicated check in `lib/shotgun/paths.rb`. The launcher (`CLI.attended_run`, `exe/shotgun:241`) reads the FIFO, accepts only `working`/`blocked`/`idle` lines, rate-limits and coalesces them, and emits each transition as a `state` event on `--events` and, when launched in a herdr pane, as `pane.report_agent` for that pane on herdr's socket (host side only). Each built-in agent (`lib/shotgun/agent.rb`) gets its state hooks wired from session-only config: Claude Code via `--settings`, Codex via a session `hooks.json`, pi via `-e <extension>`. Shotgun's own approval prompt reads as `blocked`.

**Scope:** The in-sandbox state channel, its host-side broker, herdr forwarding, the agents' hook wiring and the `state` event. It does not touch herdr itself, herdr's socket's reach (never mounted, never in env), resume/reattach, screen detection, or any other herdr method beyond `pane.report_agent`/`pane.release_agent`.

## Calibration

| Metric | Value | Source |
|---|---|---|
| PRs sampled | 0 PRs; recent cycle commits | `git log` on `cycle/unattended-app-readiness` (no PR flow: cycles land as branches) |
| Passed screen / failed | n/a | commits are not PRs; no review rounds or fix tails to screen |
| Median / p75 merged LOC (passing) | n/a | last cycle's slice actuals (non-test lib/exe/container): 192, 59, 53, 52, 30, 17 |
| Inflation factor (passing) | 1.5× (default) | last cycle's actual/estimate ratios ran 0.49–1.28× |
| Inflation factor (failing) | n/a | |
| Fix-tail rate | n/a | |
| Team norm | not established (<5 — 1.5× default used) | |

Estimates are bottom-up × 1.5 with `analogue: none (team norm not established)`.

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| herdr socket API `pane.report_agent` `{pane_id, source, agent, state ∈ idle\|working\|blocked\|unknown, seq?, message?}` and `pane.release_agent` `{pane_id, source, agent, seq?}`, newline-delimited JSON with one response line | host-side forwarding | `02-forward-reported-state-to-the-herdr-pane` | verified: `herdr api schema --json` (herdr 0.9.5, protocol 22) and the host's own `~/.pi/agent/extensions/herdr-agent-state.ts` |
| herdr pane detection: `HERDR_ENV=1`, `HERDR_SOCKET_PATH`, `HERDR_PANE_ID` in the launcher's env | turn forwarding on only inside herdr | `02-…` | verified: same guard in herdr's pi/claude/codex integrations; the spike saw 7 `HERDR_*` vars in a pane |
| A FIFO opened for write works on a read-only bind mount, across `--userns=keep-id` | the sandbox's only way in | `01-report-state-from-the-sandbox-to-events` | assumption (Linux `EROFS` applies to regular files/dirs/symlinks only); settled by slice 01's integration test |
| Claude Code `--settings <file>` merges hooks; `SessionStart`, `UserPromptSubmit` hooks fire | Claude Code hook wiring | `03-report-claude-code-state-through-hooks` | verified: `claude -p hi --settings '<json>'` in the default image with a fake key and a dead base URL logged `SessionStart`, `UserPromptSubmit`, `SessionEnd` |
| Codex hooks in `$CODEX_HOME/hooks.json` run only once trusted: `[hooks.state."<hooks.json path>:<event>:0:0"] trusted_hash = "sha256:…"` in config.toml | Codex hook wiring | `04-report-codex-state-through-hooks` | verified: untrusted hooks never ran (`codex exec`); the TUI showed "Hooks need review … Trust all", which wrote those keys. The hash input is not reverse-engineered: the hashes are recorded from codex 0.174.0 for our exact hooks.json (assumption that they are stable for that version; settled by slice 04's integration test) |
| pi `--extension, -e <path>`; events `session_start`, `agent_start`, `agent_settled` | pi wiring | `05-report-pi-state-through-an-extension` | verified: `pi --help` (0.87.1) and herdr's pi extension, which uses those events |

## Ship Sequence

| # | Slice | Est LOC | Analogue | Job step (when / actor / progress / observed via) |
|---|---|---|---|---|
| 1 | `01-report-state-from-the-sandbox-to-events` | 190 | none (team norm not established) | when a supervisor launches with `--events`, it sees `state` events the sandbox reported with `shotgun-state working`, observed via the events file |
| 2 | `02-forward-reported-state-to-the-herdr-pane` | 100 | none | when a user launches from a herdr pane, herdr receives `pane.report_agent` for that pane and a release at the end, observed via a fake herdr socket |
| 3 | `03-report-claude-code-state-through-hooks` | 45 | none | when Claude Code runs in a reporting session, its prompts and stops arrive as states, observed via `state` events from a real `claude -p` |
| 4 | `04-report-codex-state-through-hooks` | 50 | none | when Codex runs in a reporting session, its hooks report states without a trust prompt, observed via `state` events from a real `codex exec` |
| 5 | `05-report-pi-state-through-an-extension` | 60 | none | when pi runs in a reporting session, its turns arrive as states, observed via the dry-run argv and an extension test |
| 6 | `06-show-approval-waits-as-blocked` | 45 | none | when Shotgun waits for the user's y/N (or a headless launch needs approval), the pane and the stream say `blocked`, observed via the fake herdr socket and the events file |

AGENTS.md waves: wave 1 is `01`; wave 2 is `02`; `03`–`05` would be the middle wave but share `lib/shotgun/agent.rb` and `lib/shotgun/state_broker.rb`, so they are built in sequence; `06` is last and carries the README, ARCHITECTURE, roadmap and STATUS docs.

## Slice Audit

| Slice | Minimal | Sufficient | Right-sized | Floor (actor / axis / buys) | Notes |
|---|---|---|---|---|---|
| `01` | yes: channel, its path check, reader, events | yes | 190 ≤ 200 | supervisor / none / walking skeleton | the helper works for any command, so it is end-to-end without agent hooks |
| `02` | yes | with 01 | 100 | herdr user / entry method (herdr vs events) / droppable | |
| `03` | yes | with 01 | 45 | Claude Code user / data variant / droppable per agent | |
| `04` | yes | with 01 | 50 | Codex user / data variant / droppable | trust hashes recorded, not computed |
| `05` | yes | with 01 | 60 | pi user / data variant / droppable | |
| `06` | yes | with 02 | 45 | user at an approval prompt / business rule / reorderable | |

**Procedure departures:** No `pitches/.reviews/herdr-state-broker.md` exists and `stress-test-pitch` was not run: the caller's brief and the roadmap's decision D4 ("build both", 2026-12-05) record the bet and direct slicing. AGENTS.md asks for waves; they are given above next to the ship sequence. Calibration uses commits (no PR flow). Docs land with the slice that changes behavior; cross-cutting docs land with 06.

**Verdict:** Six vertical slices, each observable through the events file, a fake herdr socket or a real agent run; no wiring slice.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| A test inherits the developer's real `HERDR_*` env and reports into a live pane | 02, 06 | `test/test_helper.rb` deletes `HERDR_*` for the whole run; tests set a fake socket explicitly | grep of test env |
| An agent floods the FIFO | 01 | host drains continuously, drops lines over 16 bytes or not a known state, forwards at most one change per 0.2 s (latest wins) | unit + integration flood test |
| Codex trust hashes change with a codex upgrade | 04 | pinned codex version; integration test fails loudly; documented | `SHOTGUN_INTEGRATION=1` run |
| Claude Code rejects an unknown hook event and drops the whole `--settings` file | 03 | only events verified on 2.1.337 | integration test sees `working` |
| The sandbox reaching herdr's socket | all | never mounted or passed in env; `.config/herdr`/`.local/state/herdr` already protected (`lib/shotgun/paths.rb:68`); the state dir check refuses a dir that holds the herdr socket; integration test proves the sandbox cannot see it | `supervisor_state_test.rb`, broker integration test |

### Ship checkpoints

- [x] After slice 01: a real launch's `sh "$SHOTGUN_STATE" working` arrives as a `state` event; garbage, a 100 kB line and a 4000-line flood are dropped or coalesced (`state_broker_integration_test.rb`)
- [x] After slice 02: a fake herdr socket receives `pane.report_agent` tagged with the launcher's `HERDR_PANE_ID`, then `pane.release_agent`; the sandbox has no `HERDR_*`, nothing at the socket path, no unix socket file
- [x] After slices 03/04/05: real `claude -p`, `codex exec` (fake key/token, dead local URL) and `pi -p` (no credentials) report `idle` and, for Claude Code and Codex, `working`
- [x] Final: fake herdr receives `blocked` while Shotgun's y/N prompt waits (PTY test), and a headless approval-required launch writes `blocked` before `exit`
- [x] Size review (non-test lib/exe/bin LOC, actual vs est): 01 346/190 (1.82×: the broker's doc comments and the Paths check ran long), 02 132/100 (1.32×), 03 60/45 (1.33×), 04 133/50 (2.66×: includes the 75-line `bin/record-codex-hook-trust`, not foreseen), 05 87/60 (1.45×), 06 48/45 (1.07×). Total 806 vs 490 estimated; carry ~1.6× into the next cycle for security-path work.

### Build notes

- The state root moved from the drafted `~/.cache/shotgun/state` to `~/.local/state/shotgun/agent-state`: protecting a path under `~/.cache` would have newly refused `~/.cache` as a `.pi-sandbox` entry, while `~/.local/state` is already refused (it holds herdr's state), so protecting `.local/state/shotgun` narrows nothing.
- Codex runs hooks only once trusted, and its trust hash is undocumented (a brute-force of likely serializations failed; PreToolUse and PostToolUse with identical commands hash differently, so the event is part of it). The hashes are recorded from Codex 0.174.0 by driving its TUI's "Trust all" in a throwaway, networkless container; `bin/record-codex-hook-trust` repeats it. Flag: this pre-trusts shotgun's own hooks in a session-only home; a Codex upgrade needs a re-record.
- Codex itself emits OSC 7501 state sequences on its terminal (`state=blocked:app=codex:kind=permission`); herdr may read those from the pane. Not used.
- Slice 03's agent test landed below `private` and only ran from slice 04 on (moved; it passes).
- herdr's own 0.9.5 Claude/Codex integrations report only session identity, not state; pi's reports state. Shotgun reports state for all three with `source: "shotgun"`.

## Architecture Conventions

Functional core: `StateBroker` parsing/validation (`parse`), the coalescing rate limiter, herdr request building, and the agents' hook files are pure and unit-tested; the imperative shell is the FIFO reader thread and the herdr socket client, started and stopped by `exe/shotgun` around `Runner.run`. `Paths.state_dir` is the security check for the one new host path a sandbox sees (modelled on `Paths.mask_source`, `lib/shotgun/paths.rb:85`); `.local/state/shotgun` joins `PROTECTED_DIRS` so no `.pi-sandbox` entry can reach another session's channel. Agent wiring stays data in `Agent::Spec` (`lib/shotgun/agent.rb:22`); `Agent.command` gains the session-only flags only when the channel is on, so pi launches exactly as before otherwise.
