# Delivery has no cap on extra branches an agent creates

**Severity:** minor · **Where:** `lib/shotgun/deliver.rb:233` (`Deliver.extras`), `lib/shotgun/deliver.rb:258` (`Deliver.skipped`), `lib/shotgun/deliver.rb:396` (`create_branches`)
**Estimated effort:** dollar
**Estimated value:** dollar

An agent can create any number of branches in its clone. `extras` and `skipped` each run host `git rev-parse` per fetched branch, plus a `rev-list` where the tip is not the review tip or base, so delivery spawns 2 to 3 host git processes per branch. It then creates one `shotgun/<id>-<name>` host branch per uncovered branch. Nothing limits the count.

**Repro:**
1. In a session, run `for i in $(seq 5000); do git branch b$i; git commit --allow-empty -qm x && git branch -f c$i; done` (or any loop that gives each branch a distinct commit).
2. `shotgun deliver`. Not run; confirmed by reading the code.

**Impact:**
- A slow deliver and a long list of host branches in the repo and in the summary. The agent already controls the clone, so this is self-inflicted noise rather than a boundary break. The host branches are plain refs the user can delete.
- Similar to the archived `deliver-signature-check-has-no-cap-or-timeout` bug. Its 60s signature-check timeout covers the review branch and every extra together, so many branches can't stretch it.

**Fix direction:**
- Cap the extras kept (for example 20), say how many were dropped, and count the rest as skipped. The cap and wording are a product decision for the human.
