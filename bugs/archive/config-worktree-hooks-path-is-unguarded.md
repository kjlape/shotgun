# A `core.hooksPath` set in `config.worktree` leaves host git hooks writable

**Severity:** medium · **Where:** `lib/shotgun/git_dir.rb` (`GitDir.guard_git_dir`, `hooks_path_guard`)

`hooks_path_guard` reads `core.hooksPath` only from a git dir's `config` (following includes). Under `extensions.worktreeConfig`, git also reads `config.worktree` for the main git dir and for each linked worktree, and a `core.hooksPath` set there overrides the one in `config`. `guard_git_dir` binds those files read-only, so the agent can't change the setting, but the directory it names is never bound. If it lies inside the repo, it stays writable in `/workspace`.

**Repro:** on the host, `git config extensions.worktreeConfig true` and `git config --worktree core.hooksPath .githooks`, then `mkdir .githooks`. Inside the sandbox, write an executable `.githooks/pre-commit`. The next host `git commit` runs it. The same applies to a linked worktree's own `worktrees/<name>/config.worktree`.

**Impact:** code runs on the host during normal git use, in repos that set the hooks path per worktree. This is the same escape as `hooks-path-inside-repo-is-writable`, through a config file that fix did not read. Found while reviewing that fix on 2026-10-22. Not fixed.

**Fix direction:** in `guard_git_dir`, where `worktree_config?` is already true, also read `core.hooksPath` from each `config.worktree` (the main git dir's and every `worktree_dirs` entry's) with the same `config_value` call, and run the result through the existing resolution and refusal rules. A linked worktree's value resolves against that worktree's own work tree. Add tests for the main dir and for a linked worktree.

## Decision

Fixed on `cycle/git-escape-hardening` (985b4db). `guard_git_dir` now also reads `core.hooksPath` from the main git dir's `config.worktree` and each linked worktree's, under `extensions.worktreeConfig`, using the existing resolution and refusal rules. Tests cover the main dir and a linked worktree; `docs/profiles.md` notes it. Verified with the full unit suite (0 failures).
