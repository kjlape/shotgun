---
status: completed
pitched: 2026-12-17
started: 2026-12-17
completed: 2026-12-17
audited: ~
slices: slices/archive/recover-other-session-branches/
---

# Recover other session branches

Depends on [recoverable-session-delivery](recoverable-session-delivery.md) having landed (it did, 2026-10-23). It reuses that pitch's definition of a delivered session, its summary output and its cleanup warning.

## Problem

Delivery follows whatever branch is checked out when a session ends. If the agent created or committed to another branch and then switched away, that work is not carried back and is not reported. The cleanup command can then remove the session's storage on request, which makes the missed work permanent.

The job: after a session ends, one `shotgun deliver` should keep the work the agent left on other branches as branches I can inspect, merge or throw away, whichever branch happened to be checked out at the end.

## Appetite

One cycle, started only after recoverable-session-delivery has landed. Scope is limited to git-mode sessions: keeping extra branches recoverable, counting what was skipped, and having the cleanup warning name those branches. No new commands for browsing or restoring sessions beyond the branches delivery creates.

## Solution

Alongside the review branch, delivery keeps every other branch the agent made that holds commits not already on the review branch or the session's base. Each is a separate recoverable branch named after the session and sitting beside the review branch (`shotgun/<id>-<name>`), because Git cannot have a branch that is also a folder of branches. Branches whose commits are all already covered are not kept; the summary says how many were skipped. They are never merged into the review branch.

```text
    shotgun/20261022-131500-7be2  checkpoint only                "shotgun checkpoint: unfinished work"
      also kept: shotgun/20261022-131500-7be2-experiment  (2 commits)
  delivered 3 branches (1 extra recoverable) to ~/dev/client-rails
```

A session counts as delivered only when those branches have also been kept or deliberately left out under this rule. Retrying never creates duplicates or moves a branch that already exists. The cleanup warning before discarding an undelivered session also names these branches.

Delivery never changes my checked-out branch, never moves an existing branch, and never pushes.

## Rabbit Holes

- **Don't merge or rank the extra branches.** Deciding which one is "the real result" is the human's job.
- **Don't expand into a session browser or restore tool.** Listing or diffing session storage beyond the branches delivery creates is adjacent work.
- **Don't chase rewritten or deleted history.** Branches the agent deleted or rewrote before the session ended are outside what delivery can preserve.
- **Don't weaken the sandbox boundary to read the session.** Reading extra branches must never run agent-written hooks, configuration or helpers on the host.

## No Gos

- Does not change the user's checked-out branch or overwrite or move any existing branch.
- Does not push work to any remote.
- Does not let the sandbox write the host repo, and does not run agent-written hooks, configuration or helpers on the host.
- Does not merge extra branches into the review branch.
- Does not add commands for browsing, restoring or reopening session storage.

## Decisions

Settled 2026-10-23. Betted as written on 2026-12-17: the author chose to skip the stress test and move it to `pitched`.

1. **Which branches.** Only those with commits not already on the review branch or the base; the summary counts the skipped ones.
2. **Naming.** Flat sibling names, `shotgun/<id>-<name>`.
3. **Sequencing.** Betted only after recoverable-session-delivery has landed.
