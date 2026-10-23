---
status: completed
pitched: 2026-10-02
started: 2026-10-02
completed: 2026-10-11
audited: ~
slices: slices/archive/deliver-uncommitted-changes-warning/
---

# Warn about uncommitted changes during delivery

## Problem

After an agent finishes, users want to collect its work and know whether anything remains behind. Today, delivery can report success or nothing to deliver even when the session still contains uncommitted edits or new files. A session with both commits and unfinished edits can look just as fully delivered as a clean one.

That false reassurance matters at the next decision: reviewing what arrived, moving on to another task, or removing old session storage. Users and automation have no reliable signal that some work never reached their repo. Discovering the omission after removing the session's storage is too late.

## Appetite

One cycle. Scope is limited to detecting uncommitted work during explicit delivery, reporting it clearly, and keeping affected sessions pending; capturing that work, recovery tooling, and cleanup commands are separate work.

## Solution

Keep `shotgun deliver [<repo>]` as the non-interactive way to collect ended, not-yet-delivered git-mode sessions. Before delivering any of those sessions, check their workspaces for uncommitted work. No new flags or configuration are needed.

### What counts as uncommitted work

Warn for staged changes, unstaged changes to tracked files, tracked deletions, unresolved conflicts, and untracked files that are not ignored. Staging an edit does not make it delivered: only commits reach the host repo.

Ignored, untracked files do not block delivery. Build output and caches should not make otherwise clean sessions undeliverable. Tracked files still count even if they match an ignore rule. This is a warning about ordinary Git-visible workspace changes, not a guarantee that every file or every piece of history in the session has been preserved.

The check applies to the session's workspace, not the user's checkout. Uncommitted changes in the host repo do not block delivery. Existing restrictions on running sessions and unsafe session workspaces remain in force.

### A dirty session blocks the batch

If any eligible session has uncommitted work, deliver none of the sessions in that invocation, including clean sessions and the committed portion of dirty ones. Report every affected session, not just the first. Exit with the existing failed-delivery status, `2`, so automation cannot mistake the result for success.

For example, a batch containing one clean session and two dirty sessions reports a warning on stderr along these lines:

```text
$ shotgun deliver
shotgun: warning: session a1b2c3 has uncommitted changes; its work remains undelivered.
shotgun: warning: session d4e5f6 has uncommitted changes; its work remains undelivered.
shotgun: delivery blocked; no sessions were delivered. Session storage has been kept.
shotgun: resolve the uncommitted work in the affected sessions, then rerun shotgun deliver.
```

The message must identify the sessions, explain that delivery was blocked rather than partially successful, and make clear that their storage must not be removed if the user wants to keep the remaining work. It must not suggest that rerunning the command alone will fix the problem or that the user should commit unrelated changes in their host checkout.

All sessions in a blocked batch remain pending, and their storage is left untouched. In particular, a dirty session with no new commits is not silently marked delivered. Existing pending-session reminders continue to include these sessions. This protects the delivery bookkeeping boundary without adding a cleanup feature or promising protection from manual deletion.

Once the affected workspaces are clean, a subsequent delivery follows the existing commit-delivery behavior: new commits arrive as review branches, while clean sessions with no new commits finish without a warning. Existing host branches are never overwritten, and the user's checkout is unchanged.

### Failure is not evidence of cleanliness

If an existing workspace cannot be checked reliably, refuse the batch with an error identifying the session. Do not substitute a clean result or silently mark it delivered. Distinguish an inspection failure from a positive finding of uncommitted work so the user knows what needs attention.

The check must not execute agent-written hooks, configuration-driven helpers, or other session-provided code on the host. A safety warning cannot weaken the sandbox boundary it is meant to support.

## Rabbit Holes

- **Don't turn detection into recovery.** Automatically committing edits, exporting patches, reopening sessions, or reconciling workspaces changes the delivery contract. Recoverable session delivery is a separate pitch.
- **Don't land the clean portion of a dirty batch.** Partial progress looks helpful, but introduces retry and branch-conflict questions for sessions that still contain undelivered work. Block before delivery instead.
- **Don't audit every possible place work could hide.** Ignored artifacts, abandoned branches, unreachable history, and recursive inspection of nested repositories require a broader preservation policy. Keep this warning about ordinary Git-visible workspace changes.
- **Don't make agent cooperation a prerequisite.** Better instructions to commit before finishing are useful, but cannot replace a check at the point where the user collects the work.
- **Don't treat a session as trusted just to inspect it.** Running its hooks or configured helpers on the host would trade a missing-work warning for a sandbox escape.
- **Don't grow this into a session-management interface.** Selective delivery, force overrides, interactive commit prompts, and cleanup policies are adjacent features, not requirements for a clear refusal.
- **Don't turn this into historical loss recovery.** Reopening records already marked delivered or recovering deleted session storage is a separate problem; this cycle guards future delivery attempts.

## No Gos

- Does not automatically commit, discard, stage, or otherwise modify session workspace changes.
- Does not deliver uncommitted files or provide a recovery/export command.
- Does not deliver a running session or offer per-session selection or a force bypass.
- Does not warn about ignored, untracked files or certify that all session history has been preserved.
- Does not add cleanup commands, remove session storage, or prevent users from deleting it manually.
- Does not revisit already-delivered sessions or recover missing storage.
- Does not change the user's checkout, overwrite existing branches, or push work to remotes.
- Does not execute agent-written hooks, configured helpers, or other session-provided code on the host.
