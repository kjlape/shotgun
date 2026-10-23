---
status: completed
pitch: pitches/archive/herdr-interface-spike.md
cycle_started: 2026-10-23
cycle_completed: 2026-10-23
audited: 2026-10-22
---

# Herdr as the interface layer — spike Slice Overview

**Context:** This cycle adds no product code. It runs real Shotgun sessions (`exe/shotgun`, `lib/shotgun/launch.rb`) inside herdr panes and writes down what herdr shows and allows. Findings and the repeatable probe scripts live in a new top-level `spikes/herdr-interface/` directory, which is not shipped and not part of the gem. The image today ships only pi (`container/Containerfile:11-15`, `lib/shotgun/harness.rb:36`), and config forwarding is vetted for pi only (`lib/shotgun/harness.rb:40-52`), so any non-pi agent needs a scratch image via the existing `containerfile`/`image` keys (`lib/shotgun/override.rb:13-24`).

**Scope:** Touches only `spikes/herdr-interface/` and the pitch frontmatter. It does not touch `lib/`, `container/`, `docs/`, `README.md`, or the sandbox's reachable paths.

**Bet approval:** No review record exists in `pitches/.reviews/`. The user explicitly asked to auto-approve `pitches/archive/herdr-interface-spike.md` and draft slices in the same session on 2026-10-22, so `stress-test-pitch` was bypassed with the user's approval. This is a recorded exception, not a passing review.

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| herdr on the host | every question needs a real herdr | `01-launch-agents-in-herdr` | already present: `herdr 0.9.1` at `/bin/herdr`. The research found 0.9.5 as latest, so the version gap is recorded in findings |
| podman and a built `localhost/shotgun-agent:latest` | launching sessions | `01-launch-agents-in-herdr` | podman present at `/bin/podman`; image build is a step of 01 |
| Host agent binaries (claude, codex, opencode, pi) | for comparing detection with host-side runs | none needed | already on PATH (`which` output, 2026-10-22) |
| Scratch image(s) with two non-pi agents | Q1, Q3 | `01-launch-agents-in-herdr` | planned, in `spikes/herdr-interface/images/`. Installability on alpine is an `assumption` |
| Auth for the non-pi agents inside the sandbox | Q1, Q3 | `01-launch-agents-in-herdr` | `assumption`: Shotgun forwards no non-pi credentials and has no env passthrough (`lib/shotgun/harness.rb:40-52`). See Risks |
| `spikes/herdr-interface/` directory and findings checker | Q1–Q6 results | `03-write-verdict` (checker), created by `01` | planned |

## Dependency Graph

```
01-launch-agents-in-herdr
├── 02-drive-and-observe     (needs 01's working sessions)
└── 03-write-verdict         (needs 01 + 02 findings; also answers Q5, Q6 itself)
```

## Parallelism Opportunities

### Wave 1 — Foundation (sequential)
- **01** Scratch images, launch sessions from herdr panes, answer Q1 (recognition) and record the herdr/image setup so others can repeat it

### Wave 2 — Observation (sequential, one operator)
- **02** Script start, prompt, wait and read; observe state reliability and session life. Answers Q2, Q3, Q4

### Wave 3 — Verdict (sequential)
- **03** Answer Q5 and Q6, write the recommendation, and check that every question has evidence

## Slice Audit

| Slice | Minimal | Sufficient | Notes |
|---|---|---|---|
| `01-launch-agents-in-herdr` | Image, launch notes and Q1 only; all trace to Q1 and "run real sessions" | Gives 02 working sessions to drive | Image work and launching merged: an image alone is a layer |
| `02-drive-and-observe` | Q2, Q3, Q4 all need the same running sessions, so one slice | Needs only 01's sessions | Three questions combined; each is minutes once sessions exist |
| `03-write-verdict` | Q5, Q6, the recommendation and the evidence check | Reads 01 and 02's findings | Q5 and Q6 need no session setup, so they live here rather than in a fourth slice |

**Verdict:** Three slices is the minimum for a spike with a distinct setup, observe, and conclude step. A single slice would hide the dependency on 01's auth outcome.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| Non-pi agents cannot authenticate in the sandbox without widening it (no credential forwarding exists) | `01`, `02` | Log in interactively inside the session (state is thrown away on exit). If that is impossible, record it as a finding and fall back to pi as the only live agent plus an unauthenticated start screen for the others. Never loosen mounts to make it work (pitch Rabbit Hole, `AGENTS.md` hard rule) | Findings state which agents were driven with real model calls |
| `HERDR_AGENT` hint with `podman run` is undocumented for this case | `01`, `02` | Test with and without the hint; `herdr agent explain` shows what was detected | `01` findings show both outcomes |
| Installed herdr (0.9.1) differs from latest (0.9.5) | all | Record versions; optionally repeat on the newer release | Findings name the version used |
| Claude Code and opencode may not install on the alpine/musl base | `01` | Try the other supported agent (codex is on the host); record which were tried | Two non-pi agents tried, or the reason fewer |
| Screen-based detection can type into an approval dialog | `02` | Send input only into a throwaway repo; never script `send-text` on "idle" without a check | No session ran against a real repo |
| Herdr's phone-home and integration installs touch the host config | `03` | Take a copy of herdr's and the agents' config dirs before the spike and diff after | Diff recorded in findings |

### Wave checkpoints

- [ ] After Wave 1: `spikes/herdr-interface/findings.md` has a Q1 section with commands and observed output; at least one session ran inside a herdr pane
- [ ] After Wave 2: Q2, Q3, Q4 sections exist with observed states and counts
- [ ] Final: `spikes/herdr-interface/check-findings` exits 0, and the verdict reads adopt as the optional interface layer, adopt for the build workflow only, or drop it

## Architecture Conventions

No functional-core / imperative-shell code is added. Everything lives under `spikes/herdr-interface/`: `findings.md` (the single deliverable), `images/` (scratch Containerfiles that only a spike session uses), `probe/` (small bash scripts that drive herdr's CLI and print JSON for the findings), and `check-findings` (the evidence checker). The repo's tests (`test/`, `bundle exec rake`) are untouched. `bin/` follows the same bash conventions as `bin/cycle` and `bin/manager`.
