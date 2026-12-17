# A user-chosen session id can collide with an extra branch name from another session

**Severity:** minor · **Where:** `lib/shotgun/session.rb:78` (`Session.branch_taken?`), `lib/shotgun/deliver.rb:272` (`check_target`)
**Estimated effort:** dollar
**Estimated value:** dollar

Extra branches are named `shotgun/<id>-<name>` and `<name>` may contain `/`. `Session.branch_taken?` checks only the exact ref `refs/heads/shotgun/<id>`, so it doesn't see these. Two collisions follow, both only reachable with `--session-id` (generated ids can't collide):
1. A kept extra `shotgun/foo-bar/baz` exists. A later `--session-id foo-bar` passes `branch_taken?`, runs, then fails at delivery because `shotgun/foo-bar` conflicts with the existing `shotgun/foo-bar/` directory ref.
2. A delivered session `foo-bar` owns `shotgun/foo-bar`. A later session `foo` whose agent made a branch `bar` wants the extra `shotgun/foo-bar` at a different commit, so `check_target` fails it with `already exists ... not moving it`.

**Repro:** deliver session `foo` with an agent branch `bar/baz`; then run `shotgun --session-id foo-bar` and deliver it. Not run; confirmed by reading the code.

**Impact:** a delivery that fails after the agent's work is done. The session stays pending and the work remains in the clone, and nothing on the host is overwritten. Rare: needs hand-picked ids and overlapping names.

**Fix direction:** make `branch_taken?` also refuse when any ref sits under `refs/heads/shotgun/<id>/` or is a prefix of the new branch path, or use a separator in extra names that ids can't form. Both are small design choices for the human.
