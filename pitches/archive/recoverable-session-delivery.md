---
status: completed
pitched: 2026-10-23
started: 2026-10-23
completed: 2026-10-23
audited: ~
slices: slices/archive/recoverable-session-delivery/
---

# Recoverable session delivery

Sibling pitch: [recover-other-session-branches](recover-other-session-branches.md) covers work left on branches other than the one a session ended on. It was written to build on a checkpoint-based version of this pitch and must be re-read against this smaller one before it is betted.

## Executive Summary

**Decision requested:** approve a quick, bounded change to `shotgun deliver`.
**Expected outcome:** one session with stray uncommitted edits no longer holds back every finished, clean session, and the held-back one comes with a clear reason and a safe way to look at it.
**Appetite:** a quickie, well under a cycle.
**Principal risk:** this does nothing to make dirty work easier to *save*; if work is lost because agents leave it uncommitted, that is a separate, later bet.

## Problem

When several agent sessions end, I want the finished ones delivered to my repo in one `shotgun deliver`. Today, if any one session has uncommitted edits, delivery refuses the whole batch and delivers nothing. The refusal protects the dirty work from silent loss, which is right, but it also blocks every clean session beside it, and the message gives me no real way to see what the dirty session holds: its workspace is sealed session storage I cannot easily open from my machine.

## Business Outcome and Evidence

The outcome is usable capacity: finished agent work reaches my repo without me hand-sorting which sessions are safe.

Chain: clean sessions deliver independently → one dirty session stops costing me the whole batch → I stop babysitting batches.

| Claim | Status | Source and limits |
|---|---|---|
| A dirty or uninspectable session refuses the whole batch today. | Supported | Current delivery behavior and `docs/STATUS.md`. |
| The workspace is hard to look at from the host. | Inferred | The pitch author's report and the current warning text; not measured. |
| How often sessions end dirty, and whether work was ever lost. | Unknown | No count exists. The tool is new; accepted as unknown because the change is small and reversible. |

## Appetite

A quickie: well under a cycle. Scope is limited to the delivery flow for git-mode sessions and the cleanup warning. No capture of uncommitted work, no new commands.

## Solution

`shotgun deliver` keeps its role as the explicit, non-interactive way to collect ended sessions. One change: a session that cannot be delivered safely no longer stops the others.

### Clean sessions deliver; the rest are held back whole

A session that has uncommitted work, or whose workspace cannot be inspected reliably, is held back. Nothing of it is delivered: no branch is made, and its storage stays untouched and pending. Every other session delivers exactly as today. The held-back state is per session, never a silent "clean" result.

```text
$ shotgun deliver
→ delivering agent work from 3 completed sessions:
    shotgun/20261022-084215-k3f9  3 commits   "Add slugs to route helpers"
    shotgun/20261022-131500-7be2  1 commit    "Fix flaky asset test"
  delivered 2 branches to ~/dev/client-rails

shotgun: warning: session 20261022-114002-a81c has uncommitted changes; held back, not delivered.
shotgun:   to look at it: <safe way to view the files, see below>
shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them.
$ echo $?
2
```

Exit status is non-zero whenever any session was held back, even if others delivered, so a script or I notice. A session held back for an inspection problem is reported separately from one held back for uncommitted work, each with its reason.

### The warning tells me how to peek

For each held-back session, the message says where its workspace is and how to look at the files in it without running anything the agent wrote. The hint must not suggest running Git inside the session workspace on the host, because the agent controls that repository's configuration and hooks.

### Retry

Rerunning `shotgun deliver` re-evaluates held-back sessions. Once a session is resolved (its work committed or deliberately discarded), it delivers like any other. Nothing is half-marked: a held-back session is not recorded as delivered.

### Cleanup respects held-back work

Cleanup treats a held-back session as undelivered. The existing warning before discarding an undelivered session now names uncommitted work as what would be lost. Discarding stays a flag on the existing cleanup command, with no stronger confirmation.

## Success Signals and Stop Conditions

- **Baseline:** none. The tool is new and there are no counts. Collecting one is not part of this bet.
- **Success:** a batch containing one dirty and one clean session delivers the clean one, reports the dirty one with a reason and a safe way to look, and exits non-zero. Beyond that, the author judges it good enough ("because I said so"); that is the agreed signal, not a measured one.
- **Evaluation:** the author, on first real use.
- **Failure or stop:** if no safe way to look can be offered, ship the held-back message without a command and say so. If a held-back session ever ends up marked delivered, stop and fix before anything else.
- **Reconsidering the checkpoint:** no trigger is agreed. A checkpoint of uncommitted work is a possible future bet, not a promise.

## Key Assumptions and Risks

- Unknown how often sessions end dirty or whether work has been lost. Accepted: the change is small and does not make anything worse.
- This does not help the work itself get saved; held-back work still needs hand-recovery. Accepted for now.
- Delivering some sessions while holding others changes the earlier "refuse the whole batch" behavior; the exit status and the summary are what keep that from looking like a full success.

## Rabbit Holes

- **Don't capture uncommitted work.** A checkpoint commit, a worktree, an identity or signing rule, mid-merge handling and an ignored-file count are all deferred together.
- **Don't deliver a dirty session's commits while keeping its storage.** That creates a half-delivered state, and cleanup could then discard the uncommitted part.
- **Don't weaken the sandbox boundary to read the session.** The inspection and the peek hint must never run agent-written hooks, configuration or helpers on the host.
- **Don't expand into a session browser or restore tool.** The hint points at the files; it is not a new command.
- **Don't make agent prompting the fix.** Telling agents to commit is worthwhile but cannot be what delivery's reliability rests on.
- **Don't re-litigate the earlier delivery and warning pitches.** This revisits their whole-batch refusal and nothing else.
- **Don't absorb the other-branch problem.** That is the sibling pitch.

## No Gos

- Does not change the user's checked-out branch or overwrite or move any existing branch.
- Does not push work to any remote.
- Does not let the sandbox write the host repo, and does not run agent-written hooks, configuration or helpers on the host.
- Does not commit, copy or otherwise preserve uncommitted work.
- Does not mark a held-back session as delivered, or let cleanup treat it as safe to remove without an explicit discard.
- Does not add commands for browsing, restoring or reopening session storage.
- Does not deliver sessions that are still running.

## Decisions

Settled 2026-10-23.

1. **Smaller first cut.** Hold back dirty and uninspectable sessions; deliver the rest. The checkpoint and all its machinery are deferred, not promised.
2. **Hold-back is whole-session.** Confirmed with the betting approval.
3. **Exit status.** Non-zero when anything is held back.
4. **Cleanup.** Discarding stays a flag; its warning names uncommitted work.
5. **Peek hint.** Yes, safe-only; if no safe way exists, omit the command and say so.
6. **Split.** Other-branch recovery is its own pitch, betted only after this one has landed, and must be re-read against this version.
