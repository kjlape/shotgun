# A `core.hooksPath` inside the repo leaves host git hooks writable

**Severity:** medium · **Where:** `lib/shotgun/git_dir.rb` (`GitDir.guards`)

`GitDir.guards` mounts `.git/hooks` and `.git/config` read-only. When the config sets `core.hooksPath` to a path inside the work tree, though (the common `.githooks/` setup), host git runs hooks from that directory. That directory is in the writable `/workspace`. The read-only config pins the setting, not the files it points at.

**Repro:** on the host, `git config core.hooksPath .githooks` and `mkdir .githooks`. Inside the sandbox, write an executable `.githooks/pre-commit`. The next host `git commit` runs it.

**Impact:** code runs on the host during normal git use, in any repo that keeps its hooks in the tree. Found by the builder of the host-side git metadata scan on 2026-10-14. Not fixed.

**Fix direction:** read `core.hooksPath` (and `includeIf`/`include` targets) from the host-side config without running git. Then mount the resolved directory read-only when it lies inside the repo, or have the post-session scan (`GitTopology`) fingerprint it and warn on change.

## Decision

Fixed in 994a6c1 (2026-10-22). `GitDir.guard_git_dir` now reads `core.hooksPath` from each guarded git dir's `config` (following includes, running nothing from the repo) and binds the resolved directory read-only when it lies inside the repo. A missing directory is created first; a path that is the repo root or the git dir, or that reaches `$HOME` or a protected dir, raises. Tests are in `test/shotgun/git_dir_test.rb`.

Follow-ups, filed separately: `config-worktree-hooks-path-is-unguarded` (a `hooksPath` set in `config.worktree`) and `include-path-targets-in-writable-git-dir-run-on-host`. A `hooksPath` that is a parent of the repo gets no guard, since the agent can't write there.
