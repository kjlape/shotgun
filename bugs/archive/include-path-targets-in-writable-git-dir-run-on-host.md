# A config `include.path` target in the writable .git leaves host git config editable

**Severity:** medium · **Where:** `lib/shotgun/git_dir.rb` (`GitDir.guards`)

`GitDir.guards` binds `.git/config` read-only, but git follows `include.path` and `includeIf.*.path` entries in it. When the target is a file in the repo or in the writable part of `.git` (for example `.git/extra.cfg`, or `.gitconfig-local` in the work tree), the agent can edit it. Host git then reads keys such as `core.fsmonitor`, `core.hooksPath` or a `filter.*.clean` driver from it, and runs what they name.

**Repro:** on the host, `git config include.path extra.cfg` and `touch .git/extra.cfg`. Inside the sandbox, write `[core] fsmonitor = <script>` into `.git/extra.cfg`. The next host `git status` runs it.

**Impact:** code runs on the host during normal git use, in any repo whose config includes a file the agent can write. Found while fixing `hooks-path-inside-repo-is-writable`, which reads includes only to find `core.hooksPath` and doesn't guard the include files themselves. Not fixed.

**Fix direction:** list include targets with `git config --file <config> --includes --list --show-origin`, resolve them like git does, and bind those that fall inside the repo read-only (creating missing ones), refusing the protected-path cases as `Paths` does; or have the post-session scan fingerprint them and warn.

## Decision

Fixed on `cycle/git-escape-hardening` (936ae5b). `guard_git_dir` now binds `include.path` / `includeIf.*.path` targets that fall inside the repo or the writable git dir read-only (nested includes followed, `includeIf` conditions not evaluated, missing targets created empty), and refuses targets that are or contain the repo root or git dir, reach `$HOME`, or hit a protected path. Raw values are read without `--includes`, so nothing from the repo runs. Five tests plus a `docs/profiles.md` paragraph.

Follow-up, filed separately: `config-worktree-include-path-targets-are-unguarded` (includes inside `config.worktree` are not scanned).
