---
status: draft
pitched: ~
started: ~
completed: ~
audited: ~
slices: ~
---

# Warn about uncommitted changes during delivery — pitch stub

## Problem

`shotgun deliver` can report success or nothing to deliver while uncommitted agent work remains in the target session workspace. Users may assume all work was delivered and later remove the session's storage.

## Appetite

TBD.

## Solution

During `shotgun deliver`, check the target session workspace for uncommitted changes. If any are present, emit a warning identifying the affected session and exit non-zero so both users and automation know work remains undelivered.

Uncommitted work must not silently become eligible for ordinary cleanup merely because delivery found no new commits or delivered the committed portion.

TBD: whether committed work still lands when the check fails, behavior across multiple sessions, which changes count, and warning wording.

## Rabbit Holes

- Do not turn a warning check into automatic committing or workspace reconciliation; recoverable session delivery is a separate pitch.
- Do not make the check depend on agent cooperation.

TBD: remaining scope risks.

## No Gos

- Does not automatically commit, discard, or modify uncommitted changes.
- Does not deliver a running session.
- Does not execute agent-written hooks or configuration on the host.

TBD: remaining exclusions.
