# The agent can plant a nested git repo anywhere in the workspace

**Severity:** medium · **Where:** `lib/shotgun/git_dir.rb:53`

Only the repo's own `.git` is protected. The rest of `/workspace` is writable, so the agent can create `sub/.git` with its own hooks and `core.fsmonitor`.

**Repro:** inside the sandbox, `git init sub` and set `core.fsmonitor` in `sub/.git/config`. On the host, run any git command from inside `sub/`. It uses the nested repo and runs the fsmonitor.

**Impact:** host code execution, but only when the user runs git from inside the planted directory, so it needs a lure (e.g. a plausible-looking `vendor/` or `packages/` dir).

**Fix direction:** after the session, scan the workspace for `.git` directories or files that weren't there at launch and report them, or refuse the next launch until the user reviews them.

## Decision

Fixed as detect-and-report in `53c817a`. The CLI snapshots every `.git` dir, file or symlink and every bare repo in the workspace just before the session, then warns after it about anything new, changed (config, `commondir`, hooks) or removed. Nothing is pruned, so `node_modules/` and `vendor/` can't become hiding places. It warns rather than blocks. The snapshot isn't saved between launches, so a session whose shotgun process is killed goes unreported. Saving it is a follow-up.
