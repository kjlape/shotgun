---
pitch: pitches/archive/recoverable-session-delivery.md
pitch_sha256: 9cfa99320bd92b597910fe0b00c3335eb5d62de50ffacf807aa2620011e3c8a6
verdict: ready_for_betting
betting_decision: approved
rounds_completed: 2
---

# Pitch Review: Recoverable session delivery

## Bet

For the author running `shotgun deliver` after several agent sessions, a dirty session refusing the whole batch prevents finished work from arriving. Letting clean sessions deliver and reporting held-back ones with a safe way to look should end the blocking on first real use. The appetite is a quickie, well under a cycle.

## Evidence Ledger

| Claim | Status | Source and limits | Decision affected |
|---|---|---|---|
| A dirty or uninspectable session refuses the whole batch. | Supported | `lib/shotgun/deliver.rb` (preflight/blocked), `docs/STATUS.md`. | Core of the bet. |
| The workspace is hard to view from the host. | Inferred | Author report and warning text; unmeasured. | Why the peek hint is kept. |
| Frequency of dirty sessions; work ever lost. | Unknown | No data; tool is new. | Why the checkpoint was deferred, not built. |
| Agent-written git config/hooks make plain `git` in the workspace unsafe on the host. | Supported | `lib/shotgun/workspace_status.rb` header. | The peek hint must avoid host-side Git. |

## Constraint and Causal Diagnosis

Boundary: from ended sessions to branches in the repo. Capability (independent per-session delivery) → one dirty session no longer blocks others → author stops hand-sorting batches. The competing explanation (the real loss is unsaved work) is real but unmeasured; the smaller cut leaves that harm exactly as it is today and is explicit about it.

## Objections and Dispositions

| ID | Challenged claim and consequence | Smallest resolution | Disposition and reason |
|---|---|---|---|
| O1 | The peek hint may be infeasible or unsafe. | Safe-only hint; omit command if none exists. | Resolved: constraint written into the pitch. |
| O2 | No frequency or loss data. | Accept; reconsider only if loss appears. | Accepted risk: small, reversible change. |
| O3 | Sibling pitch assumed the checkpoint. | Flag; re-read before betting it. | Unresolved, outside this pitch; noted in its header. |

## Alternatives Considered

| Alternative | Outcome preserved or lost | Cost, risk, and evidence | Decision and reason |
|---|---|---|---|
| Do nothing | Batch stays blocked. | No cost; recurring annoyance. | Rejected: blocking is a supported harm. |
| Manual peek only | Eases looking, not blocking. | Documentation only. | Folded in as the hint. |
| Full checkpoint | Preserves dirty work. | New trust surface, feasibility unknown, no loss data. | Deferred to a future bet. |

## Scope Decisions

| Capability | Proposed cut | Value or protection lost | Keep / cut / test and reason |
|---|---|---|---|
| Per-session hold-back | none | none | Keep: core. |
| Non-zero exit when held back | none | none | Keep: stops a partial batch looking complete. |
| Peek hint | safe-only | none if omitted | Keep, conditional. |
| Cleanup warning names uncommitted work | none | none | Keep: protection. |
| Checkpoint, mid-op, ignored count, identity | defer | dirty work still needs hand recovery | Cut. |
| Deliver dirty session's commits, keep storage | cut | none | Cut: half-delivered state. |

**Valuable core retained:** clean sessions arrive without waiting for dirty ones, and the dirty ones are clearly reported and protected.

## Exit Gates

| Gate | Pass / fail / unresolved | Evidence or remaining gap |
|---|---|---|
| Value | Pass | Objective and user explicit. |
| Evidence | Pass | Blocking is supported; frequency unknown but accepted at this appetite. |
| Causality | Pass | Chain is direct for the blocking harm. |
| Alternatives | Pass | Do-nothing, manual, checkpoint all considered. |
| Scope | Pass | Each kept item serves the outcome or a protection. |
| Evaluation | Pass | Acceptance case plus the author's judgment, agreed as "because I said so". |
| Feasibility | Pass | Preflight already identifies each problem per session; the hint is conditional. |
| Risk | Pass, pending user acceptance | Listed in the pitch. |

## Verdict and Next Action

`ready_for_betting`: a quick, bounded, low-risk change. Next: the author decides whether to bet; if approved, run `draft-slices`.

## Human Betting Decision

Approved 2026-10-23 by the author, explicitly, for this saved revision (digest above). Whole-session hold-back confirmed as part of the approval.

## Outstanding Questions and Resume Notes

- Hold-back is whole-session: confirmed by the betting approval.
- No trigger agreed for reconsidering the checkpoint.
- Sibling pitch needs a re-read before it is betted.
