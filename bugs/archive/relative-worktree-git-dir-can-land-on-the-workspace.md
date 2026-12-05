# A relative worktree git dir can land on /workspace and break the launch

**Severity:** low · **Where:** `lib/shotgun/git_dir.rb:20` (`GitDir.mount`), `lib/shotgun/git_dir.rb:287` (`GitDir.common_dir`)

A linked worktree made with relative paths (`git worktree add --relative-paths`, or `worktree.useRelativePaths = true`) has a `.git` file like `gitdir: ../workspace/.git/worktrees/wt`. `GitDir.mount` translates that line against the sandbox root (`/workspace`, or `/host` in git mode), so where the common dir is mounted depends on the host layout, with `..` clamped at `/`. When the main checkout is a sibling named `workspace` (or `host`), the common dir is mounted at `/workspace/.git`, on top of the sandbox's own paths. Nothing checks the translated path.

Absolute `gitdir:` lines (git's default) and the usual layouts are fine: git mode, commits in the session clone and `deliver` back to a linked worktree all work end to end (`test/shotgun/deliver_integration_test.rb`, `test_git_mode_on_a_linked_worktree_clones_its_branch_and_delivers_back`). A relative path landing in an unrelated directory such as `/dev/<name>/.git` also works.

**Repro:**

```sh
git init -q q/workspace && echo 'git = true' > q/workspace/.pi-sandbox
git -C q/workspace add .pi-sandbox && git -C q/workspace commit -qm init
git -C q/workspace worktree add -q --relative-paths -b run "$PWD/q/wt"
shotgun --yolo q/wt sh -c 'echo OK'
# read-only: …/q/workspace/.git → /workspace/.git (git worktree)
# fatal: destination path '/workspace' already exists and is not an empty directory.
```

Outside git mode the same layout binds the common dir at `/workspace/.git`, the path the `.git` file pin also uses.

**Impact:** the launch fails (git mode: the clone can't be made; outside git mode: two binds on one path) with a confusing message. No escape: the mount is the same read-only or already-mounted common dir, never a new host path.

**Fix direction:** refuse, with a clear message, a translated common-dir path that is, sits inside, or contains a path the sandbox reserves (`/workspace`, `/host`, the state volume at `/home/dev/.pi`, and `/home/dev` itself as an ancestor). Moving the worktree, or recreating it with absolute paths, avoids it. Found 2026-12-05 while exercising D5 of the unattended app readiness roadmap.

## Decision

Fixed 2026-12-05 on `cycle/unattended-app-readiness`. `GitDir.mount` now refuses a translated common-dir path that is, sits in, or contains a path in `GitDir::RESERVED` (`/workspace`, `/host`, `/home/dev/.pi`), with a message naming the clash and the way out (move the worktree or recreate it with absolute paths). Refusing only narrows: no new host path is mounted. Tests: `git_dir_test.rb` (`test_relative_worktree_path_that_lands_on_a_sandbox_path_is_refused`, `test_sandbox_path_check_covers_ancestors_and_the_state_volume`). Verified by hand: the repro now exits 2 with that message before launch, and a relative-path worktree whose common dir lands elsewhere (`/dev/main/.git`) still launches, commits and delivers.
