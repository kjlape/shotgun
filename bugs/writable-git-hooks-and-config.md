# Writable `.git` lets the agent run code through host git

**Severity:** high · **Where:** `lib/shotgun/launch.rb:30`, `lib/shotgun/git_dir.rb:42`

The repo's `.git` is mounted writable. For a linked worktree, the main checkout's shared git directory is also writable (`:z` mount).

**Repro:** inside the sandbox, write `.git/hooks/pre-commit`, or set `core.fsmonitor` / `core.hooksPath` in `.git/config`. The next `git status` or `git commit` on the host runs it.

**Impact:** code runs on the host during normal use of git, the pitch's "undo button".

**Fix direction:** mount `.git/hooks` and `.git/config` read-only (and the equivalent paths in the common dir for worktrees).
