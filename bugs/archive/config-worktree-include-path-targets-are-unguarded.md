# Includes inside `config.worktree` leave host git config writable

**Severity:** medium · **Where:** `lib/shotgun/git_dir.rb` (`GitDir.include_guards`)

`include_guards` scans only the git dir's `config` (and each submodule's). Under `extensions.worktreeConfig`, git also reads `config.worktree` for the main git dir and each linked worktree, and an `include.path` / `includeIf.*.path` there is followed too. A target inside the repo or the writable part of `.git` stays writable in the sandbox.

**Repro:** on the host, `git config extensions.worktreeConfig true` and `git config --worktree include.path extra.cfg`, then `touch .git/extra.cfg`. Inside the sandbox, write `[core] fsmonitor = <script>` into `.git/extra.cfg`. The next host `git status` runs it.

**Impact:** code runs on the host during normal git use, in repos that set includes per worktree. Same escape as `include-path-targets-in-writable-git-dir-run-on-host`, through the config file that fix did not scan. Found while building that fix on 2026-10-22. Not fixed.

**Fix direction:** seed `include_guards`' queue with each `config.worktree` that `hooks_path_sources` already enumerates (the main dir's and every linked worktree's), resolving relative targets against that file's directory as it already does. Add tests for the main dir and a linked worktree.

## Decision

Fixed on `cycle/bug-sweep-2026-10-23` (7e99b9a). `include_guards` now also scans each `config.worktree` (the main git dir's and every linked worktree's, under `extensions.worktreeConfig`). Two tests fail without the change; `docs/profiles.md` updated.
