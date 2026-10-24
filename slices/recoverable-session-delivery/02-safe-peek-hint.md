---
status: completed
completed: 2026-10-23
audited: 2026-10-23
wave: 2
---

# Slice 02 — Add Safe Peek Hint

**Depends on:** 01-hold-back-dirty-sessions
**Parallel with:** 03-name-uncommitted-work-in-clean

**Done when:** each held-back session's warning includes its workspace path and a `podman unshare ls -lAb -- <path>` command (shell-quoted), no suggested command runs Git in the workspace, and `bundle exec rake` passes. If a Builder finds no usable safe command on a real volume, the lines instead say no safe way to view is offered, and the Builder report says so.

---

## Deliverables

### Peek lines — `lib/shotgun/deliver.rb`

Pure builder extending the held-back lines from slice 01: for a dirty or inspection-error session whose mountpoint is known, add `shotgun:   to look at it: podman unshare ls -lAb -- <mountpoint>` plus a short note that file contents are read the same way, via `podman unshare cat -- <mountpoint>/<file>`, using `Shellwords` quoting. Never mentions `git`. `Problem` carries the mountpoint (the CLI already resolved it in preflight).

### Fallback line — `lib/shotgun/deliver.rb`

When no mountpoint is available, print `shotgun:   no safe way to look at it from here is offered` instead of a command (pitch Decision 5).

### Docs — `docs/profiles.md`

Add the hint and its rule (no Git on the host inside the workspace) to the held-back bullet.

---

## Tests

- Unit: lines for a held-back session include the quoted mountpoint, including a path with spaces and quotes; contain no `git` token.
- Unit: no mountpoint → fallback line, no command.
- CLI/acceptance: dirty session via the shim → stderr contains the `podman unshare ls -lAb --` line with the clone path.
- Integration (when podman is present): run the printed `ls` command against a real session volume and assert it exits 0; record the result in the Builder report (settles the overview assumption).

---

## Deployment

Not applicable — additive wording on stderr; revert the commit to roll back.
