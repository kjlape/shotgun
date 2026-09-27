# A planted `commondir` points host git at an agent-controlled git dir

**Severity:** high · **Where:** `lib/shotgun/git_dir.rb:53`

`GitDir.guards` makes the existing `hooks` and `config` read-only, but the rest of `.git` stays writable, and git reads a `commondir` file to find where config and hooks live.

**Repro:**
- Normal checkout: inside the sandbox, build a git dir under `/workspace` with `core.fsmonitor` set in its config, then write its path to `.git/commondir`. The next host `git status` runs the fsmonitor. Confirmed on git 2.55.
- Linked worktree: rename `.git/worktrees/<name>` in the common dir aside, recreate it, and write a `commondir` pointing at an agent-controlled git dir.

**Impact:** code runs on the host during normal use of git, the same result the read-only `hooks`/`config` mounts were meant to prevent. A path that doesn't exist yet can't be blocked with a mount.

**Fix direction:** check on the host rather than mount: before or after a session, refuse (or warn) when `.git/commondir` exists in a main checkout, or when a worktree's `commondir`/`gitdir` no longer resolves to what it did at launch.
