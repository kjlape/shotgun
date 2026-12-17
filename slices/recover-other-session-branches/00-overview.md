---
status: planned
pitch: pitches/recover-other-session-branches.md
cycle_started: 2026-12-17
cycle_completed: ~
audited: ~
---

# Recover Other Session Branches Slice Overview

**Context:** `shotgun deliver` lands only the clone's `HEAD`: `Deliver.fetch` copies `+HEAD` into one temp ref (`lib/shotgun/deliver.rb:470-475`), `prepare` counts `base..HEAD` (`deliver.rb:162-167`) and `create_branches` makes `shotgun/<id>` (`deliver.rb:305-330`). Branches the agent committed to and switched away from are never fetched, never reported, and are lost when `clean --all` or `deliver --clean` removes the volume. This cycle makes `deliver` keep each other branch that holds commits not on the review branch or the session's base as `shotgun/<id>-<name>`, report it under the session's row and in the footer, count the covered ones it skipped, mark the session delivered only once every such branch is kept, and makes `shotgun clean` name a session's other branches before discarding it. It extends `lib/shotgun/deliver.rb`, `CLI.deliver_repo` and `CLI.clean_plan` in `exe/shotgun`, `lib/shotgun/clean.rb`, and adds `lib/shotgun/session_refs.rb` (a safe read of a clone's branch list for `clean`).

**Scope:** Git-mode session delivery, its summary, and the clean warning. It does not merge or rank branches, add browse/restore commands, recover deleted or rewritten history, read tags, stashes or other non-branch refs, push, or move or check out any host branch.

**Open decisions:** nine product/design questions are recorded in [decisions.md](decisions.md) with options and a recommendation each. Slices carry `⟦Qn⟧` placeholders where an answer goes. Blocking map: `01` ← Q1, Q2, Q5 (Q7 confirm); `02` ← Q3, Q4; `03` ← Q6; `04` ← Q8; `05` ← Q9 (exists only if Q9 is (b) or (c)).

**Review exception:** no `pitches/.reviews/recover-other-session-branches.md` exists and no stress test was run. The author explicitly bypassed the stress test and approved the bet on 2026-12-17 ("mark pitched, slice now"); the pitch's Decisions section records it. No review is claimed to have passed.

## Calibration

| Metric | Value | Source |
|---|---|---|
| PRs sampled | 45 merge commits on `master`'s first-parent and cycle branches (no GitHub PR history used) | `git log --merges`, LOC = `git diff --numstat <m>^1 <m> -- lib exe container` |
| Passed screen / failed | 29 / 16 | 8 fail size, mostly cycle bundles or >300 slices (`8a6e8be` 876, `08be0ca` 1490, `6153939` 1043, `3fc32eb` 4137, `beac265` 1294, `28226ab` 360, `bfc5b9c` 378, `18f8f31` 366); 7 fail observable (0 source LOC: spike, test-only or doc merges); 1 mechanical (`9e3b227`, master into a cycle) |
| Median / p75 merged LOC (passing) | 71 / 145 | e.g. `b348747` 137 (hold-back slice), `72f2c32` 39 (peek hint), `85506f8` 16 (clean wording), `d92f52e` 92 (deliver signatures), `7cd1061` 229 |
| Inflation factor (passing) | not measured | merges don't expose first-commit sizes cheaply; review-fix merges (`cfe0b44`, `d799e00`) show follow-up work does happen |
| Inflation factor (failing) | not measured | |
| Fix-tail rate | ~25% of slice merges in the last delivery cycles had a review-fix merge within days (recoverable-session-delivery 02, concurrent-sessions) | branch names `*-review-*`, `*-fix-*` |
| Team norm | sizes established; inflation not established, so 1.5× default applied to bottom-up counts | |

Estimates below are bottom-up × 1.5, cross-checked against the closest deliver/clean analogue.

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| recoverable-session-delivery landed (held-back sessions, `held:`/`failures:` collectors) | Every slice extends that `prepare`/`deliver_repo` shape | outside this cycle | already present, `deliver.rb:142-191`, `exe/shotgun:714-818` |
| `git fetch` with `+HEAD:<tmp>/HEAD` and `+refs/heads/*:<tmp>/heads/*` in one call through the vetted `--upload-pack` | `01` reads every clone branch in the same safe path as today's HEAD fetch | `01` | probed 2026-12-17 on git 2.54.0 in a scratch repo: both refspecs land, `update-ref refs/heads/shotgun/X-feature/exp` from the temp ref works |
| `git ls-remote --symref --upload-pack '<wrap> git upload-pack --strict' <clone>/.git` | `04` lists a clone's branches and its `HEAD` target without copying objects | `04` | same probe: prints `ref: refs/heads/shotgun/X HEAD` and every `refs/heads/*`; under `podman unshare` is an **assumption** until checked against a real subuid-owned volume |
| Answers to Q1–Q9 in `decisions.md` | Placeholders in every slice | the human | **open** |
| New libraries, tools, config, migrations | none | n/a | none; session records gain no field unless Q9 is (b) |

## Dependency Graph

```
01-keep-extra-branches-on-delivery        04-name-other-branches-in-clean-warning
        │                                    (parallel with 01; no code dependency)
        ▼
02-count-skipped-branches
        │
        ▼
03-deliver-a-session-with-work-only-on-other-branches
        │
        ▼
05-report-kept-branches-in-json           (only if Q9 = b or c; also needs 04 for clean --json)
```

## Waves

- **Wave 1 (2 in parallel):** `01` (deliver keeps extra branches, end to end, with retry and partial-failure rules) and `04` (clean names a session's other branches). Disjoint functions; they share `exe/shotgun` (`deliver_repo` vs `clean_plan`/`clean_run`) and `docs/profiles.md` (delivery vs cleanup paragraphs), so expect a trivial merge.
- **Wave 2:** `02` (skipped count). Touches `01`'s extras computation and summary rows.
- **Wave 3:** `03` (session with work only on other branches). Touches `prepare`'s empty path and the same summary rows, so it follows `02`.
- **Wave 4 (conditional):** `05` (JSON), only if Q9 calls for it.

## Ship Sequence

| # | Slice | Est LOC | Analogue | Job step (when / actor / progress / observed via) |
|---|---|---|---|---|
| 1 | `01-keep-extra-branches-on-delivery` | ~150 | `b348747` 137 (hold-back slice: prepare + CLI + docs) | When a session ends with commits on a branch it switched away from, I (end user) can run `shotgun deliver` and get that work as `shotgun/<id>-<name>`, observed via the `also kept:` row, the footer count and `git branch` |
| 1 | `04-name-other-branches-in-clean-warning` | ~110 | `85506f8` 16 + `d92f52e` 92 (clean wording + a host-side read of session data) | When I'm about to discard an undelivered session with `shotgun clean --all`, I (end user) can see which other branches it holds, observed via the listing row |
| 2 | `02-count-skipped-branches` | ~40 | `72f2c32` 39 (one more summary line) | When a session's other branches are all covered, I (end user) see how many were left out, observed via the summary ⟦Q4⟧ line |
| 3 | `03-deliver-a-session-with-work-only-on-other-branches` | ~60 | `72f2c32` 39 | When the agent's checked-out branch has nothing new but another branch does, I (end user) still get that branch and the session is marked delivered, observed via the summary and `shotgun sessions` |
| 4 | `05-report-kept-branches-in-json` (conditional) | ~50 | `d92f52e` 92 (record gains verdict counts) | When a supervisor reads `shotgun sessions --json` / `clean --json`, it (system) sees kept and at-risk branch names without running git, observed via the JSON fields |

## Slice Audit

| Slice | Minimal | Sufficient | Right-sized | Floor (actor / axis / buys) | Notes |
|---|---|---|---|---|---|
| `01` | fetch all heads, decide kept extras, land them idempotently, gate the delivered mark, print `also kept:` + footer; docs | needs only the shipped predecessor; includes an interim guard so a session with work only on other branches is never marked delivered before `03` | ~150 ≤ 200 | end user after a multi-branch session / n/a (first) / the pitch's core job | The pitch's "deliberately left out" rule ships here; counting what was left out is `02` |
| `04` | one read of the clone's branch list, one pure listing note, docs | independent of `01`: reads branch tips, compares to `base` (Q8 (a)); uses `Deliver.check_clone` that already exists (`deliver.rb:71`) | ~110 | end user before `clean --all` / entry method (clean vs deliver) / parallel, droppable without losing `01` | New file `lib/shotgun/session_refs.rb` keeps it off `deliver.rb` so it can run beside `01` |
| `02` | a counter and one line | needs `01`'s extras computation | ~40 | end user reading the summary / business rule (covered branches) / droppable, reorderable after `01` | Kept separate: it is blocked by two open questions (Q3, Q4) that must not hold up `01` |
| `03` | `prepare`'s empty path and one summary variant | needs `01` (extras) and `02` (row layout settled) | ~60 | end user whose agent ended on an untouched branch / data variant / replaces `01`'s interim guard | Blocked by Q6 |
| `05` | JSON fields only | needs `01`–`04` | ~50 | supervisor (system) / entry method / droppable | Dropped if Q9 = (a) |

**Procedure departures:**
- Waves: AGENTS.md asks for a wave graph (foundation → parallel → wiring); the `draft-slices` skill forbids foundation/wiring waves. Waves here are only an ordering of vertical slices; there is no foundation or wiring slice, and each slice ships its own CLI behavior and docs.
- Slice 01 is not a walking skeleton: `shotgun deliver` already runs end to end.
- `01` and `04` both touch `exe/shotgun` and `docs/profiles.md` yet run in parallel (in different functions/paragraphs), against the skill's "shared files mean sequence". The Manager merges `04` after `01` and resolves any textual overlap.
- Calibration uses merge commits, not PRs, and does not measure inflation; 1.5× default applied.
- No stress-test review (see Review exception above).
- Slices are drafted before nine open decisions are answered, at the coordinator's direction; each is marked with `⟦Qn⟧` and must not be dispatched until its questions are answered.

**Verdict:** five slices (four if Q9 = (a)), each ≤150 LOC and observable on its own; minimal and sufficient for the pitch once the open questions are answered.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| Reading more of the agent-written clone runs agent code on the host (Rabbit Hole, No Go) | `01`, `04` | Extra branches ride the same single `git fetch` through `--upload-pack '<wrap> git upload-pack --strict'` after `check_clone`; `04` uses `git ls-remote` through the same upload-pack after `check_clone`. No host git ever runs with the clone as its repo; no clone config is read | Tests assert the fetch/ls-remote argv carry `--upload-pack` with `--strict` and that a poisoned clone (`commondir`) is held back / reported unreadable, never read |
| A session marked delivered while work on another branch was not kept, then `--clean` removes the volume | `01`, `03` | The delivered mark is written only after the review branch and every kept extra land; `01` treats "no commits on HEAD but extras" as a failure (left pending) until `03` | CLI test: an extra that fails to land leaves the record `delivered: false` and the volume in place under `deliver --clean` |
| An existing host branch moved or overwritten | `01` | `update-ref <ref> <sha> ""` (must not exist), as today; existing-at-same-SHA counts as kept | Test: pre-existing `shotgun/<id>-x` at another SHA is untouched |
| Agent-chosen branch names reach the terminal | `01`, `02`, `04` | `Deliver.printable` on every name; names are valid refnames (git validates on fetch) | Test with a non-ASCII and a long name |
| A clone with hundreds of branches makes delivery slow or the summary long | `01`, `04` | Accepted for this cycle (no cap in the pitch); flag if seen | Manual note in Builder report |
| Work in `git stash`, tags or detached commits not on any branch is not kept | all | Out of scope by the pitch ("branches"); not a regression | Documented in `docs/profiles.md` delivery section by `01` |
| `podman unshare git ls-remote` against a real subuid volume is unverified | `04` | Same wrapper as the fetch's upload-pack, which works today | Integration test in `04` against a real session volume |

### Ship checkpoints

- [ ] Before any dispatch: Q1–Q9 answered in `decisions.md`; placeholders replaced
- [ ] After wave 1: `bundle exec rake` passes; `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/deliver_integration_test.rb` shows a real session's extra branch landing as `shotgun/<id>-<name>`; `shotgun clean` lists the other branches of an undelivered session
- [ ] After wave 2: summary shows the skipped count per Q3/Q4
- [ ] After wave 3: a session with work only on another branch delivers and is marked delivered
- [ ] Final: "after a session ends, one `shotgun deliver` keeps the work the agent left on other branches as branches I can inspect, merge or throw away, whichever branch happened to be checked out at the end" is observable in `test/shotgun/cli_deliver_test.rb` and the deliver integration test
- [ ] Size review: fill each slice's `commits`, actual LOC and estimate ratio here

## Architecture Conventions

`Deliver` (`lib/shotgun/deliver.rb`) mixes host git/podman IO (`check_clone`, `fetch`, `prepare`, `create_branches`) with pure line builders (`header`, `line`, `footer`, `held_back_lines`); `CLI.deliver_repo` (`exe/shotgun:714`) is the shell that writes records, prints and picks exit codes. `Clean` (`lib/shotgun/clean.rb`) keeps planning and wording pure; `CLI.clean_plan` (`exe/shotgun:889`) supplies probes (`volume_exists:`, `state_dir:`, …) as lambdas. This cycle follows both patterns: new wording is pure class methods taking plain data and returning strings (tests assert exact text); new reads of the clone are injected as probes. Host git touches the clone only as an `upload-pack` source behind `check_clone` and `--strict`; everything after the fetch reads objects already in the host repo (`deliver.rb:9-24`). Tests follow `test/shotgun/deliver_test.rb` (plain-directory clones, `wrap: []`), `test/shotgun/cli_deliver_test.rb` and `test/shotgun/cli_clean_test.rb` (PATH podman shim whose `unshare` execs its args), and `*_integration_test.rb` with `sandbox_repo` teardown. Nothing here widens what the sandbox can see; `docs/profiles.md` changes only in its delivery and cleanup descriptions.
