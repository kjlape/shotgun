---
status: draft
pitched: ~
started: ~
completed: ~
audited: ~
slices: ~
---

# Recoverable session delivery

Sibling pitch: [recover-other-session-branches](recover-other-session-branches.md) covers work left on branches other than the one a session ended on. It builds on this one.

## Problem

When an agent finishes, I want its work to come back to my repo whether or not it remembered to commit. Today only commits on the branch the agent left checked out are delivered, and uncommitted edits are not.

Delivery already refuses to proceed when a session has uncommitted edits (see the archived warning pitch). That stops silent loss, but it is a dead end. The warning tells me to "resolve the uncommitted work in the affected workspace", but the workspace is sealed session storage that I cannot easily open from my machine. So I have three bad choices: dig into storage by hand, leave the session pending forever, or discard it. Because a dirty session blocks the whole batch, one session with a stray edit also holds back every finished, clean session beside it.

A session can also end half-done, in the middle of a merge, rebase or similar operation, and that state is easy to lose track of.

The cleanup command can then remove an undelivered session's storage on request, which makes that missed work permanent.

The job: after a session ends, one `shotgun deliver` should preserve the work in its checked-out branch and workspace as a reviewable branch I can inspect, merge or throw away. It should not depend on agent cooperation, and I should be able to retry safely if it stops partway.

## Appetite

One cycle. Scope is limited to the delivery flow for git-mode sessions: preserving uncommitted changes as a labeled checkpoint, reporting sessions that ended mid-operation, no longer letting a dirty session block the batch, making delivery retryable, and having the cleanup warning name uncommitted work. No new commands for browsing or restoring sessions beyond the branch delivery creates.

## Solution

`shotgun deliver` keeps its role as the explicit, non-interactive way to collect ended sessions. Its promise changes from "collect the agent's commits" to "preserve the session's work". The same command still works unattended and needs no new flags for the common case.

### What a delivered session contains

For each ended session, delivery creates the review branch it creates today, holding the agent's commit history as the agent wrote it. On top of that:

- **Uncommitted changes become a checkpoint.** Staged and unstaged edits, deletions, and new files that are not ignored are captured as one extra commit at the tip of the review branch. Its message says plainly that it is an automatic checkpoint of unfinished work: not reviewed, not tested, not declared complete. It carries my own Git identity, unsigned; my signature is what will later mark work I have reviewed and approved, so an unsigned commit is by definition unreviewed. The agent's own commits stay untouched beneath it, so I can drop the checkpoint and keep the rest.
- **Interrupted Git operations are reported, not hidden.** If the session ended in the middle of a merge, rebase or similar, delivery preserves what it can as part of the checkpoint and says that the work was left mid-operation. It does not try to finish the operation.

Delivery never changes my checked-out branch, never moves a branch that already exists, and never pushes.

### Output

A session that carried more than commits says so, so I know what I am looking at:

```text
$ shotgun deliver
→ delivering agent work from 3 completed sessions:
    shotgun/20261022-084215-k3f9  3 commits                      "Add slugs to route helpers"
    shotgun/20261022-114002-a81c  1 commit + checkpoint          "Fix flaky asset test"
    shotgun/20261022-131500-7be2  checkpoint only                "shotgun checkpoint: unfinished work"
  delivered 3 branches to ~/dev/client-rails
```

Sessions with nothing to preserve finish silently, as they do today. A session whose only content is a checkpoint still succeeds like any other; the "checkpoint only" label is the signal.

### A dirty session no longer blocks the rest

Because uncommitted work is now preserved rather than refused, it stops being a reason to hold back a batch. What still blocks is a session that cannot be inspected or captured reliably. That stays a clear, per-session error, never a silent "clean" result, and it keeps the session pending and its storage untouched.

### Delivery is retryable

If delivery stops partway (a failure, an interrupt, a branch name collision), nothing is lost and nothing is half-marked. Running it again picks up where it left off and never creates duplicates. A session counts as delivered only when its checked-out branch and workspace have been preserved or deliberately left out under the rules above. The final summary line says what "delivered" meant for each session.

### Cleanup respects preservation

Cleanup treats a session as disposable only when its work has been preserved, or when I explicitly choose to discard it. Discarding stays a flag on the existing cleanup command. The warning I get before discarding an undelivered session names what would be lost (uncommitted work), not just that something is undelivered.

### What is deliberately not captured

Ignored files (build output, caches, dependencies) are not part of the checkpoint, matching the earlier warning behavior. Delivery says so, with a count, rather than implying everything on disk was saved.

## Rabbit Holes

- **Don't make agent prompting the fix.** Telling agents to commit is worthwhile but cannot be what delivery's reliability rests on.
- **Don't mistake a checkpoint for a finished result.** Preserved unfinished work must be labeled as such everywhere it appears, so nobody merges it believing it is tested.
- **Don't try to resume or finish interrupted Git operations.** Reconstructing a half-done rebase or merge is a separate problem; report the state and preserve what is visible.
- **Don't expand into a session browser or restore tool.** Listing, diffing, or reopening session storage beyond the branch that delivery creates is adjacent work.
- **Don't chase ignored files.** Deciding which ignored files matter (a local config the agent generated, versus a dependency tree) needs a policy of its own.
- **Don't promise recovery of work deleted before capture.** History the agent rewrote or files it removed before the session ended are outside what delivery can preserve.
- **Don't weaken the sandbox boundary to read the session.** Capturing agent work must never run agent-written hooks, configuration or helpers on the host; a gain in recovery is not worth a new escape route.
- **Don't re-litigate the earlier delivery and warning pitches.** This revisits their exclusion of uncommitted files and of recovery, and nothing else in them.
- **Don't absorb the other-branch problem.** Work on branches the agent switched away from is the sibling pitch; this one stays with the checked-out branch.

## No Gos

- Does not change the user's checked-out branch or overwrite or move any existing branch.
- Does not push work to any remote.
- Does not let the sandbox write the host repo, and does not run agent-written hooks, configuration or helpers on the host.
- Does not capture ignored files or claim that every file in a session was saved.
- Does not finish, abort or repair interrupted Git operations.
- Does not mark preserved unfinished work as complete or tested.
- Does not sign the checkpoint.
- Does not keep branches other than the one the session ended on (see the sibling pitch).
- Does not add commands for browsing, restoring or reopening session storage.
- Does not recover work lost before capture or from storage that has already been removed.
- Does not deliver sessions that are still running.

## Decisions

Settled 2026-10-23; the pitch stays `draft` until it is stress-tested and moved to `pitched`.

1. **Checkpoint placement.** On top of the review branch, one branch per session.
2. **Ignored files.** Never captured, but reported with a count.
3. **Successful delivery.** A checkpoint-only session exits 0; the summary line says "checkpoint only". No machine-readable flag for now.
4. **Cleanup.** Discarding stays a flag on the existing cleanup command. Its warning names what would be lost; no stronger confirmation.
5. **Identity.** The checkpoint carries the human's own Git identity, unsigned. Signing is reserved for work the human has reviewed and approved.
6. **Split.** Other-branch recovery is its own pitch, betted only after this one has landed.
