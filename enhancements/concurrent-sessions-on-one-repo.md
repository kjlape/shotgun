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
