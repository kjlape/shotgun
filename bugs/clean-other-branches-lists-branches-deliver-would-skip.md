# `clean` names "other branches" that delivery would skip as already covered

**Severity:** minor · **Where:** `lib/shotgun/clean.rb:418` (`Clean.other_branches`), compare `lib/shotgun/deliver.rb:233`
**Estimated effort:** dollar
**Estimated value:** dollar

`Clean.other_branches` drops only the branch HEAD points at and branches sitting at the base. Deliver also skips branches whose commits are all on the review tip or the base. A leftover `shotgun/<id>` at an ancestor of HEAD, or any branch the agent merged back, is listed by clean as `other branches:` but would never be kept by deliver. The warning can suggest work that would be lost when none would be.

**Repro:** in a session, commit, then `git branch old HEAD~1`. `shotgun clean` shows `other branches: old`; `shotgun deliver` keeps nothing for it. Not run; confirmed by reading the code.

**Impact:** an over-cautious warning. The list is advisory and never deletes anything.

**Fix direction:** a known limitation, not an oversight. It follows decision Q8 in `slices/archive/recover-other-session-branches/decisions.md`: the row is list-only, with no fetch, so clean can't do deliver's coverage check. For the human to weigh: accept it, soften the wording ("branches not at the base"), or fetch to compute coverage (against the decision).
