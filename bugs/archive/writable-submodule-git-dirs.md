# Submodule git dirs stay writable, and new submodules can be planted

**Severity:** medium · **Where:** `lib/shotgun/git_dir.rb:53`

The read-only mounts cover the top-level `hooks` and `config` only. `.git/modules/*/config` and `.git/modules/*/hooks` stay writable.

**Repro:**
- Existing submodule: inside the sandbox, set `core.fsmonitor` in `.git/modules/<name>/config`. Host `git status` recurses into submodules by default and runs it.
- No submodule yet: add a gitlink plus a `.gitmodules` entry pointing at a planted git dir with its own fsmonitor. Not yet confirmed; host git may need `submodule init` first.

**Impact:** code runs on the host during normal git use, for repos that use submodules.

**Fix direction:** mount each `.git/modules/*/{hooks,config}` read-only as `GitDir.guards` does for the top level, recursing into nested modules. For newly added submodules, use the same host check as [nested-git-repo-in-workspace](nested-git-repo-in-workspace.md).

## Decision

Both halves fixed. Existing submodule git dirs (`.git/modules/**`, nested, and a linked worktree's own `modules/`) get read-only `hooks`/`config` binds in `GitDir.guards` (`bc853ac`). An integration test shows that writing `core.fsmonitor` from the sandbox now fails. Submodules planted during a session (a new git dir under `modules/` and the submodule's `.git` file) are reported by the post-session scan (`53c817a`). Gaps: a symlinked module dir that exists at launch is skipped by the guards, and modules nested inside a submodule's own linked worktrees aren't guarded.
