---
status: draft
pitched: ~
started: ~
completed: ~
audited: ~
slices: ~
---

# Recoverable session delivery — pitch stub

## Problem

Getting agent work back should not depend on the agent committing its edits or leaving the intended branch checked out. Uncommitted changes and work left elsewhere in a session can be missed by delivery and subsequently lost during cleanup.

## Appetite

TBD.

## Solution

Change the delivery contract from collecting agent commits to preserving session results. `shotgun deliver` should preserve existing commit history, capture remaining workspace changes as a clearly labeled checkpoint, and keep alternative or unfinished work recoverable without changing the user's checkout.

Delivery should be effortless, non-destructive, and retryable. Cleanup should not treat a session as disposable until its work has been preserved or explicitly discarded.

TBD: capture policy, recovery experience, ignored files, interrupted Git operations, and the meaning of successful delivery.

## Rabbit Holes

- Do not make correct agent prompting a prerequisite for reliable delivery.
- Do not confuse preserving unfinished work with declaring it complete or tested.
- Do not promise recovery of work permanently deleted before capture.

TBD: bound recovery scope and edge cases.

## No Gos

- Does not change the user's checked-out branch or overwrite existing branches.
- Does not push work to remotes.
- Does not let the sandbox write the host repo or execute agent-written hooks or configuration on the host.

TBD: remaining exclusions. This deliberately revisits the original commit-delivery pitch's exclusion of uncommitted workspace files.
