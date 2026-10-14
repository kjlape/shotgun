# A planted `commondir` points host git at an agent-controlled git dir

**Severity:** high · **Where:** `lib/shotgun/git_dir.rb:53`

`GitDir.guards` makes the existing `hooks` and `config` read-only, but the rest of `.git` stays writable, and git reads a `commondir` file to find where config and hooks live.

**Repro:**
- Normal checkout: inside the sandbox, build a git dir under `/workspace` with `core.fsmonitor` set in its config, then write its path to `.git/commondir`. The next host `git status` runs the fsmonitor. Confirmed on git 2.55.
- Linked worktree: rename `.git/worktrees/<name>` in the common dir aside, recreate it, and write a `commondir` pointing at an agent-controlled git dir.

**Impact:** code runs on the host during normal use of git, the same result the read-only `hooks`/`config` mounts were meant to prevent. A path that doesn't exist yet can't be blocked with a mount.

**Fix direction:** check on the host rather than mount: before or after a session, refuse (or warn) when `.git/commondir` exists in a main checkout, or when a worktree's `commondir`/`gitdir` no longer resolves to what it did at launch.

## Decision

Fixed in `70a544f` (`Shotgun::GitTopology.verify!`, called from `Plan.for` in every mode, git mode included). Before launch, shotgun refuses a main checkout with a `.git/commondir`. It also refuses a linked worktree whose `commondir` doesn't physically resolve back to the common dir holding its `worktrees/<name>` entry, or whose common dir has its own `commondir`. This also catches a variant confirmed on git 2.55: `worktrees/` symlinked into a planted git dir. The check reads files only and never runs git. `53c817a` also reports changed redirects after the session. Follow-up not fixed: with `core.hooksPath` pointing inside the repo, the top-level hooks live in the writable workspace.
