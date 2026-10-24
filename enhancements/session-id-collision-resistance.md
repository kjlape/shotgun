# Make session ids collision-resistant

**Priority:** P1 (concurrent supervisors launch many sessions per second; see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/session.rb`

**Scenario:** found while verifying [concurrent-sessions-on-one-repo](archive/concurrent-sessions-on-one-repo.md). A session id is the launch second plus 16 random bits, so four launches in the same second collide about 1 in 10,000 times. A collision silently overwrites the first session's record and makes both share one volume and one `shotgun/<id>` branch name.

**Proposal:** make a collision impossible or loud:
- Widen the random part, and update the documented id format wherever it is stated (README, ARCHITECTURE).
- Or keep the format and create the record exclusively, so a clash is detected and the launch retries with a fresh suffix.
- Either way, a launch never reuses an existing id's record or volume.

**Tests:** inject a fixed suffix twice in the same second and assert the second launch does not overwrite the first record or share its volume; ids from many same-second launches are all distinct. Existing id-format tests and docs stay consistent with the chosen format.

**Open questions:** widen the id (changes a documented, user-visible format) or detect-and-retry (format unchanged, slightly more code)? Detect-and-retry is the additive choice.
