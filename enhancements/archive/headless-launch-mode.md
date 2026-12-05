# Headless launch mode: abort instead of prompting

**Priority:** P1 (gets the fleetd integration working; see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/approval.rb`, `lib/shotgun/cli.rb`

**Scenario:** a script, CI job or supervisor launches `shotgun <repo>` with nobody at the terminal. If the repo's `.pi-sandbox` requests a non-detected profile or a `~/…` path, or the detected profile widened since the last launch, the launch would prompt. Today it refuses with no TTY, but with no distinct exit code or machine-readable reason, so the caller can't tell "needs a human" from "broken".

**Proposal:**
- A headless mode in which any request needing approval aborts with a dedicated exit code and a machine-readable reason. No default-yes.
- Only requests already recorded in `approvals.json` proceed.
- `--yolo` is unavailable in headless mode.

**Tests:**
- A headless launch of a repo whose `.pi-sandbox` pins a non-detected profile, or a `~/…` path, aborts with the dedicated code.
- `--yolo` combined with headless is rejected.
- A launch with every request already approved proceeds.

**Open questions:**
- Flag (`--headless`) or inferred from no TTY? A flag is explicit and testable; inference is surprising.
- Share its exit code table with [machine-readable-session-lifecycle.md](machine-readable-session-lifecycle.md), which owns the stable codes.

**Related repros to write first:** headless abort; no widening path from any unattended input; no path to supervisor state (roadmap, "Bug-first repros").

**Decision (2026-10-24):** shipped as an explicit `--headless` flag on `shotgun` and `shotgun run` (no TTY inference). A request needing approval aborts with exit 75 and one JSON line on stderr; `--yolo` with `--headless` is a usage error (exit 2); only requests already in `approvals.json` proceed. Exit code 75 and the JSON line are to be folded into the stable exit-code table owned by [machine-readable-session-lifecycle.md](machine-readable-session-lifecycle.md) (built 2026-12-05). The "no path to supervisor state" repro was split out into `bugs/supervisor-state-unreachable-repro.md`.
