# Clean up ended sessions' volumes

**Priority:** P2 (keeps it running; not needed for a minimal integration; see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/session.rb`, `lib/shotgun/deliver.rb`

**Scenario:** README Known Limitation 6: session volumes outlive sessions and are never cleaned up. Unattended parallel use creates many more of them.

**Proposal:** list ended sessions' volumes, and prune the ones that are safe to remove: delivered or empty. Never prune a volume with undelivered work, or one a container still uses.

**Tests:** prune removes a delivered session's volume; refuses an undelivered one; refuses one with a running container; the integration helper's leftover-volume warning stays quiet.

**Open questions:** automatic pruning after a successful `deliver`, or explicit command only? Explicit is safer and fits "`deliver` stays human-initiated".
