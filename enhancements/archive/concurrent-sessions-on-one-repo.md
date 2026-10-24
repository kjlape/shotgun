# Concurrent sessions on one repo

**Priority:** P1 (gets the fleetd integration working; see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/session.rb`, `lib/shotgun/deliver.rb`

**Scenario:** a supervisor runs several sandboxes against the same repo at once. The README already says each gets its own session volume and branch; nothing tests it under real concurrency.

**Proposal:** verify, then fix whatever breaks:
- `shotgun/<id>` branch creation doesn't collide.
- Volume naming doesn't collide.
- `deliver` stays all-or-nothing per session.
- One failed delivery doesn't block the others.

**Tests:** an integration test that launches N sessions at once and delivers them all, including one forced to fail. Git index/ref races are the likely failure; see the archived racy-index bug.

**Open questions:** how large N must be to count as verified (start with 3–4).

## Decision

Landed on `master` 2026-10-23 (cycle `concurrent-sessions`). `deliver` lands each session independently; prepare failures, unexpected errors and failed delivered-mark writes are reported per session with session-prefixed lines, and N=4 concurrency tests cover it. Dirty or uninspectable sessions are held back per session (recoverable-session-delivery), not blocked as a batch.

Follow-ups: [session-id-collision-resistance](../session-id-collision-resistance.md) (same-second id collisions). The reviewer's duplicate-temp-ref case (same id and pid) was judged unlikely and not addressed.
