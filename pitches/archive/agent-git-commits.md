---
status: completed
pitched: 2026-09-27
started: 2026-09-27
completed: 2026-09-27
audited: ~
slices: slices/archive/agent-git-commits/
---

# Shotgun: agent commits that land on host branches

## Problem

Shotgun's sandbox gives the agent a git that is both unsafe and useless. Today the repo, `.git` included, is mounted writable; only the hooks and config are pinned read-only. So the agent can already commit, move refs, and plant files straight into the host repo's git data, and the known-escape writeups show that each writable bit of `.git` is one more way to make host git run code. Yet none of that makes the agent's finished work easy to keep: there is no clean handoff, no branch the user knows to look at, and whatever the agent did to `.git` is mixed in with the user's own history.

Today, to keep an agent's completed work I have to reconstruct it by hand: read the dirty workspace, figure out what changed and why, and commit it myself on the host. That's the babysitting shotgun exists to eliminate. The obvious fix, trusting the agent's commits in the host `.git`, is exactly the road that produced a folder full of host-code-execution writeups. What's missing is a mode where the host repo is fully read-only to the agent and finished work still crosses the boundary, without opening a hole.

The job: when an agent finishes real work, it should exist as normal commits on branches I can use on the host (reviewable, mergeable, drop-able) while the sandbox can't write any of the host repo, its git data included.

## Appetite

One cycle. Scope is limited to commit delivery for the `repo` profile: the host repo becomes read-only to the agent, the agent works in a private clone of its own, and an explicit `shotgun deliver` command delivers completed commits to the host repo as new branches after the work is done. No push to remotes, no fetch of remote state, no working-tree reconciliation, no other profiles, and no change to launches that don't ask for git.

## Solution

Git access in the sandbox becomes a granted capability, off by default. A repo asks for it in the same file that asks for everything else:

```toml
# ./.pi-sandbox
git = true
```

Like a profile pin or extra paths, `git = true` beyond detection is a one-time, per-repo approval the user gives before launch — never silent, never global.

With the capability granted, the sandbox is laid out differently:

- **`/host` is the user's checkout, read-only.** The whole repo, working tree and git data alike. The agent can read history, branches and tags, and can see the user's uncommitted files, but it can't write, delete or plant anything in any of it. Every guarantee about host git holds by construction instead of by pinning individual files.
- **`/workspace` is the agent's own private clone,** in storage that belongs to this one session. It starts from the commit the user's checkout had at launch, on a branch named for the session. `git log`, `git diff`, `git branch` and `git commit` all work normally there, and none of it touches the host repo.

The trade-off is deliberate: in this mode the agent's edits no longer show up live in the user's checkout. The agent's work arrives only as commits, through delivery. Uncommitted files the agent leaves behind stay in the session's storage.

The agent's work stays invisible to host git until it's delivered. Delivery is a task that happens after the work, when the user asks for it: an explicit `shotgun deliver` command in the repo, run whenever the user wants to collect finished sessions — typically right after an agent finishes:

```
$ shotgun deliver
→ delivering agent work from 2 completed sessions:
    shotgun/20260927-084215-k3f9  3 commits  "Add slugs to route helpers"
    shotgun/20260927-114002-a81c  1 commit   "Fix flaky asset test"
  delivered 2 branches to ~/dev/client-rails
```

Starting a new agent session and collecting finished work are independent events, so launch delivers nothing. But a launch that notices pending work says so, so finished sessions can't silently pile up:

```
$ shotgun ~/dev/client-rails
→ detected profile: repo
  2 completed sessions awaiting delivery — run `shotgun deliver`
  read-only: ~/dev/client-rails → /host
  private clone: session 20260927-151730-9d2e → /workspace (branch shotgun/20260927-151730-9d2e)
  launching agent…
```

Delivery has these product guarantees:

- **Branches only.** Agent work lands as new branches, named by the session that produced them. Nothing is ever fast-forwarded into the branch the user has checked out, nothing is checked out for them — merging, cherry-picking, or dropping is the user's normal git decision.
- **Nothing executes.** The delivery mechanism runs host git with only host-approved configuration and hooks, exactly as any host git command would. Nothing the sandbox wrote in its private clone can change what host git runs during delivery.
- **Only finished sessions.** A session still running is never delivered, so work can't be half-collected.
- **Only the agent's commits.** A delivered branch is the history the agent added on top of where it started. A session with no commits of its own delivers nothing and says nothing. A session's work is delivered once; re-delivery of the same work doesn't happen.
- **Base is honest.** The agent's clone starts from the commit the host repo had checked out at launch. If the user's master has moved by delivery time, the delivered branch is still a normal mergeable branch — resolving that is regular git, not shotgun's problem.

Multiple parallel sandboxes are naturally safe: each session gets its own storage and its own private clone, and delivers its own uniquely named branch. Two sessions started in the same second still get different names, and delivery never overwrites a branch that already exists.

```
┌──────────────────── host ────────────────────┐
│  ~/dev/client-rails   (user's checkout)      │
│      │ read-only                             │
│  ┌───┼──────────────────────────────────┐    │
│  │ sandbox                              │    │
│  │   ▼                                  │    │
│  │  /host        the checkout, read-only│    │
│  │   │ clone at launch                  │    │
│  │   ▼                                  │    │
│  │  /workspace   private clone, this    │    │
│  │               session's own storage; │    │
│  │               agent commits here     │    │
│  └───┼──────────────────────────────────┘    │
│      │ after the session ends:               │
│  $ shotgun deliver                           │
│      ▼                                       │
│  shotgun/<session> branch in the checkout    │
│  → merge / cherry-pick / drop                │
└──────────────────────────────────────────────┘
```

## Rabbit Holes

- **Don't find one more bit of the host `.git` to make writable.** The existing writeups are the graveyard of that approach: every writable git bit is a new host-code-execution story. In git mode the invariant is simpler: nothing of the host repo is writable at all.
- **Don't fix the default mode's git holes here.** Launches without `git = true` keep today's mounts and today's known escapes, which are tracked as bugs. Git mode is the safe path; retrofitting the default is a separate change.
- **Don't try to prove who wrote a commit.** Marking or verifying agent authorship (trailers, signatures, rewriting on delivery) is out of scope. The branch name says which session a commit came from; that's enough for this cycle.
- **Don't let repo-served git configuration execute during delivery.** A delivery step that runs host git with the repo's config active would hand the agent the same escape the read-only mounts exist to block. The invariant is that delivery executes no more host code than the user's own `git fetch` from a local path — verified: that runs none of the source repo's config or hooks.
- **Don't sync the working tree.** The unit of delivery is commits, in both directions: the clone doesn't pick up the user's uncommitted files at launch, and the agent's uncommitted files don't come back. Uncommitted files in a workspace stay workspace-only state; inventing reconciliation for dirty trees (stashing, patching, conflict resolution on untracked files) is a separate problem that will eat the cycle.
- **Don't deliver into the checked-out branch.** Fast-forwarding or checking out anything for the user turns "agent work arrived for review" into "my repo changed under me." Branches only, always.
- **Don't fetch or push.** Fetching remote state at delivery time pulls credentials and transport configuration into the problem, and pushing published agent work without review. Delivery is host-local by design; remote participation is a separate pitch with a separate threat model.
- **Don't build merge UX.** If the base moved or the delivered branch conflicts, the user's existing git skills are the interface. Shotgun reports what arrived and where; it doesn't start resolving conflicts.
- **Don't grow the override file.** One `git = true` and one branch-naming convention are the entire surface. Custom branch prefixes or delivery policies are config-system creep.
- **Don't manage session storage.** Each session's storage outlives the session. Cleaning it up, resuming a session, or listing old ones is a separate problem.
- **Don't make `shotgun deliver` interactive or selective.** It delivers all completed, not-yet-delivered sessions for this repo, then exits. Per-session selection ("deliver only session X") and delivery policies are separate problems; if selection matters later, that's a new pitch.
- **Don't auto-run delivery inside the agent or at session teardown.** The sandbox can't touch host git — that's the invariant this whole pitch protects — so delivery must be a host-side launcher operation. Delivery runs when the user runs `shotgun deliver`, full stop.

## No Gos

- Does not let a git-mode sandbox write any part of the host repo, working tree or git data.
- Does not change what launches without `git = true` mount.
- Does not mark, sign or verify the authorship of agent commits.
- Does not push agent branches to any remote.
- Does not fetch from remotes on the host during delivery.
- Does not run host git hooks or repo-served git config that a normal host git command wouldn't.
- Does not fast-forward, check out, or otherwise move the user's branches.
- Does not deliver uncommitted workspace files.
- Does not grant git access without the user's one-time approval.
- Does not offer git mode on profiles other than `repo`.
