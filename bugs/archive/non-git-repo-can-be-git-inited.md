# A repo with no `.git` can be `git init`ed with hooks

**Severity:** low · **Where:** `lib/shotgun/git_dir.rb:53`

`GitDir.guards` returns no mounts when the repo has no `.git`, so the agent can create one with hooks and `core.fsmonitor`.

**Repro:** run `shotgun` on a plain directory. Inside the sandbox, `git init` and set `core.fsmonitor`. The next host git command in that directory runs it.

**Impact:** host code execution, but only if the user later runs git in a directory they didn't make a repo themselves.

**Fix direction:** the same post-session host check as [nested-git-repo-in-workspace](nested-git-repo-in-workspace.md): report any `.git` that wasn't there at launch.

## Decision

Fixed with the same post-session scan as nested-git-repo-in-workspace (`53c817a`): a top-level `.git` created in a plain directory is reported as `new: .git`. It warns rather than blocks.
