# `:Z` relabel breaks concurrent sessions on SELinux hosts

**Severity:** low (SELinux only) · **Where:** `lib/shotgun/launch.rb:30`

The repo is mounted with `:Z`, which gives it a label private to one container.

**Repro:**
- Start two `shotgun` sessions on the same repo. The second relabels it, and the first loses access to `/workspace`.
- Start a worktree sandbox, then a session on the main checkout. The relabel of the main checkout's `.git` cuts the worktree sandbox off from its git directory (mounted `:z`).

**Impact:** breaks parallel agents on worktrees, the pitch's core workflow.

**Fix direction:** use `:z` (shared label), or skip relabeling when the path is already labeled `container_file_t`.
