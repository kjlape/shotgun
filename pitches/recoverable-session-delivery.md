---
status: draft
pitched: ~
started: ~
completed: ~
audited: ~
slices: ~
---

# Recoverable session delivery

## Problem

When an agent finishes, I want everything it did to come back to my repo, whether or not it remembered to commit and whatever branch it left checked out. Today only commits on the one branch the agent happened to leave checked out are delivered. The rest of the session is not.

Delivery already refuses to proceed when a session has uncommitted edits (see the archived warning pitch). That stops silent loss, but it is a dead end. The warning tells me to "resolve the uncommitted work in the affected workspace", but the workspace is sealed session storage that I cannot easily open from my machine. So I have three bad choices: dig into storage by hand, leave the session pending forever, or discard it. Because a dirty session blocks the whole batch, one session with a stray edit also holds back every finished, clean session beside it.

Two other kinds of work are still at risk:

- Commits on a branch the agent switched away from. Delivery follows whatever is checked out when the session ends, so work on another branch is not carried back and is not reported.
- Work the agent loses track of or leaves half-done, such as an interrupted merge, rebase or similar operation.

The cleanup command can then remove an undelivered session's storage on request, which makes that missed work permanent.

The job: after a session ends, one `shotgun deliver` should preserve all of its Git-visible work as reviewable branches I can inspect, merge or throw away. It should not depend on agent cooperation, and I should be able to retry safely if it stops partway.

## Appetite

**PROPOSED - needs human confirmation.** One cycle. Scope is limited to the delivery flow for git-mode sessions: preserving uncommitted changes as a labeled checkpoint, keeping other branches recoverable, and making cleanup respect what was preserved. No new commands for browsing or restoring sessions beyond the branches delivery creates.

## Solution

`shotgun deliver` keeps its role as the explicit, non-interactive way to collect ended sessions. Its promise changes from "collect the agent's commits" to "preserve the session's work". The same command still works unattended and needs no new flags for the common case.

### What a delivered session contains

For each ended session, delivery creates the review branch it creates today, holding the agent's commit history as the agent wrote it. On top of that:

- **Uncommitted changes become a checkpoint.** Staged and unstaged edits, deletions, and new files that are not ignored are captured as one extra commit at the tip of the review branch. Its message says plainly that it is an automatic checkpoint of unfinished work: not reviewed, not tested, not declared complete. The agent's own commits stay untouched beneath it, so I can drop the checkpoint and keep the rest.
- **Work on other branches stays recoverable.** If the agent created or committed to branches other than the one it ended on, they are kept as separate recoverable branches that sit under the session's name, so nothing depends on which branch was checked out at the end. They are never merged into the main review branch.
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
      also kept: shotgun/20261022-131500-7be2/experiment  (2 commits)
  delivered 3 branches (1 extra recoverable) to ~/dev/client-rails
```

Sessions with nothing to preserve finish silently, as they do today.

### A dirty session no longer blocks the rest

Because uncommitted work is now preserved rather than refused, it stops being a reason to hold back a batch. What still blocks is a session that cannot be inspected or captured reliably. That stays a clear, per-session error, never a silent "clean" result, and it keeps the session pending and its storage untouched.

### Delivery is retryable

If delivery stops partway (a failure, an interrupt, a branch name collision), nothing is lost and nothing is half-marked. Running it again picks up where it left off and never creates duplicates. A session counts as delivered only when everything it holds has been preserved or deliberately left out under the rules above. The final summary line says what "delivered" meant for each session.

### Cleanup respects preservation

Cleanup treats a session as disposable only when its work has been preserved, or when I explicitly choose to discard it. The warning I get before discarding an undelivered session names what would be lost (uncommitted work, other branches), not just that something is undelivered.

### What is deliberately not captured

Ignored files (build output, caches, dependencies) are not part of the checkpoint, matching the earlier warning behavior. Delivery says so rather than implying everything on disk was saved.

## Rabbit Holes

- **Don't make agent prompting the fix.** Telling agents to commit and stay on the right branch is worthwhile but cannot be what delivery's reliability rests on.
- **Don't mistake a checkpoint for a finished result.** Preserved unfinished work must be labeled as such everywhere it appears, so nobody merges it believing it is tested.
- **Don't try to resume or finish interrupted Git operations.** Reconstructing a half-done rebase or merge is a separate problem; report the state and preserve what is visible.
- **Don't expand into a session browser or restore tool.** Listing, diffing, or reopening session storage beyond the branches that delivery creates is adjacent work.
- **Don't chase ignored files.** Deciding which ignored files matter (a local config the agent generated, versus a dependency tree) needs a policy of its own.
- **Don't promise recovery of work deleted before capture.** History the agent rewrote or files it removed before the session ended are outside what delivery can preserve.
- **Don't weaken the sandbox boundary to read the session.** Capturing agent work must never run agent-written hooks, configuration or helpers on the host; a gain in recovery is not worth a new escape route.
- **Don't re-litigate the earlier delivery and warning pitches.** This revisits their exclusion of uncommitted files and of recovery, and nothing else in them.

## No Gos

- Does not change the user's checked-out branch or overwrite or move any existing branch.
- Does not push work to any remote.
- Does not let the sandbox write the host repo, and does not run agent-written hooks, configuration or helpers on the host.
- Does not capture ignored files or claim that every file in a session was saved.
- Does not finish, abort or repair interrupted Git operations.
- Does not mark preserved unfinished work as complete or tested.
- Does not add commands for browsing, restoring or reopening session storage.
- Does not recover work lost before capture or from storage that has already been removed.
- Does not deliver sessions that are still running.

## Open questions for the human

1. **Appetite.** Is one cycle the right bet, or should the checkpoint alone ship first, with other-branch recovery and cleanup changes in a second cycle?
2. **Checkpoint placement.** On top of the review branch (proposed), or on its own separate branch so the review branch always contains only agent-authored commits?
3. **Other branches.** Keep every extra branch the agent made, or only those with commits not already on the main review branch?
4. **Naming.** Is nesting extra branches under the session's name acceptable, given Git's rule that a name cannot be both a branch and a folder of branches?
5. **Ignored files.** Is "never captured, but reported" enough, or is there a small class (for example, new local config) that must be saved?
6. **Successful delivery.** Should a session whose only content is a checkpoint exit 0 like any other, or flag itself so automation can tell?
7. **Cleanup.** Should discarding an undelivered session stay a flag on the existing cleanup command, or should it require a stronger confirmation than today?
8. **Identity.** Whose name and email should the automatic checkpoint commit carry?
