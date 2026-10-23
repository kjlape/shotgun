---
status: completed
pitch: pitches/archive/agent-git-commits.md
cycle_started: 2026-09-27
cycle_completed: 2026-09-27
audited: ~
---

# Agent Commits That Land on Host Branches — Slice Overview

**Context:** Today the repo is bound read-write at `/workspace` (`lib/shotgun/launch.rb`), `.git` included; `GitDir.guards` (`lib/shotgun/git_dir.rb`) pins only `hooks/` and `config` read-only, so an agent can commit or plant refs straight into the host `.git` (see `bugs/git-commondir-redirect.md`). This cycle adds a granted `git = true` capability in `.pi-sandbox` (`lib/shotgun/override.rb`, `lib/shotgun/approval.rb`) that switches the `repo` profile to a different layout: the host checkout is bound **read-only at `/host`**, and `/workspace` is a **per-session named volume** holding the agent's private clone. Session records live on the host under `~/.config/shotgun/sessions/` (a `PROTECTED_DIRS` entry the sandbox can't reach). A new host-side `shotgun deliver` command (`exe/shotgun`, new `lib/shotgun/deliver.rb`) fetches each ended session's commits into the host repo as `shotgun/<id>` branches.

**Scope:** This cycle touches the override/approval/plan pipeline, `Launch.podman_args` (a workspace-volume variant), a new session module, a pre-agent clone step, and the new `deliver` command. It does not touch launches without `git = true` (their mounts, guards and known holes stay exactly as they are), the compose/gui profiles (`git = true` is rejected there), push/fetch to remotes, working-tree reconciliation, commit authorship marking, session-volume cleanup, or merge UX.

## Dependency Graph

```
01-git-capability-grant
└── 02-session-workspace
    ├── 03-deliver-command        (can start after 02, parallel with 04)
    └── 04-launch-pending-notice  (can start after 02, parallel with 03)
```

## Parallelism Opportunities

### Wave 1 — Git capability grant (sequential)
- **01** Parses `git = true` from `.pi-sandbox`, rejects it on any profile but `repo`, and folds it into the one-time approval request without expiring existing approvals.

### Wave 2 — Session storage (sequential)
- **02** With the capability granted: binds the host checkout read-only at `/host`, mounts a fresh per-session volume at `/workspace`, clones `/host` into it at the launch-time `HEAD` on branch `shotgun/<id>`, labels the container with the session id, and writes the host-side session record (`id`, `volume`, `branch`, `base`, `delivered`).

### Wave 3 — Delivery and notice (2 devs in parallel after Wave 2)
- **03** Implements `shotgun deliver`: considers only ended, undelivered sessions, delivers `base..HEAD` of each clone as a new `shotgun/<id>` branch (atomic create, never overwrite), marks records delivered, and reports partial progress on failure.
- **04** Makes launch print "N completed sessions awaiting delivery — run `shotgun deliver`" when ended, undelivered records exist.

## Architecture Conventions

Functional core / imperative shell as in the rest of the codebase: pure decisions (`Override` parsing, `Approval.request` contents, session id/record shape, which sessions are pending, deliver planning) live in `lib/shotgun/` classes with injected paths and injected "running session ids"; imperative work (podman volume inspect, `podman ps`, host git, prompts) happens in the CLI dispatch and thin runners.

Security invariants for git mode:
- Nothing of the host repo is writable: the checkout and, for a linked worktree, its common git dir are bound `ro`. `GitDir.guards` is not used in git mode because nothing it guards is writable. Every host path bound is already checked by `Paths.validate_repo` / `GitDir.mount` (no `$HOME`, nothing in `Paths::PROTECTED_DIRS`), per the AGENTS.md hard rule.
- Session records live under `~/.config/shotgun/`, which the sandbox can never mount, so the agent can't forge `base`, `delivered`, or a volume name.
- The session volume is agent-controlled. Host git touches it only through `git fetch <path>` into a temporary ref, after the clone's `.git` is checked to be a real directory with no `commondir` or `objects/info/alternates` redirect.

New files follow the existing naming: `lib/shotgun/<module>.rb` + `test/shotgun/<module>_test.rb`, CLI tests in `test/shotgun/cli_*_test.rb`. `docs/profiles.md` gains a git-mode section in slice 02, since that slice changes what the sandbox can reach.
