# Delivery keeps a spurious extra branch holding the user's own commits when the host branch moves during launch

**Severity:** minor · **Where:** `lib/shotgun/plan.rb:245` (base read), `lib/shotgun/session.rb:412` (clone), `lib/shotgun/deliver.rb:233` (`Deliver.extras`)
**Estimated effort:** dollar
**Estimated value:** dollar

The session's base is read from the host HEAD when the plan is built, but the clone is made later, inside the container. If the host branch gets a commit in between, the clone's copy of that branch is ahead of the recorded base. Delivery counts those commits as uncovered and keeps the branch as `shotgun/<id>-<hostbranch>`, so the user's own commit shows up as the agent's work.

**Repro:**
1. Start `shotgun` on a repo; before the container's `git clone` runs (slow image pull, approval prompt), commit on the host branch.
2. The clone's `<hostbranch>` points at the new commit. The agent branch starts at the old base.
3. `shotgun deliver`: `extras` counts `tip ^review ^base` for `<hostbranch>`, finds the user's commit, and lands `shotgun/<id>-<hostbranch>`. Not run; confirmed by reading the code.

**Impact:**
- A stray extra branch (and an `also kept:` row) holding commits the user already has. Harmless to history: no host branch is moved. Noise and a wrong impression of agent output.
- In a signing session the commit is not agent-signed, so a signature note on that row would look wrong.

**Fix direction:**
- Treat a branch whose tip is already reachable from the host's current branches as covered, or let the setup command check out the recorded base and record the clone's own tip of the host branch. Either needs a design decision: the cycle's decisions say coverage is judged by review tip or base only.
