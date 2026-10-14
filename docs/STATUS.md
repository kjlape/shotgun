# Status

**Last updated:** 2026-10-11

---

## What is Shotgun?

Shotgun is a Ruby CLI launcher that runs a coding agent inside a rootless Podman sandbox whose only writable host path is the repo. It detects a capability profile (`repo`, `compose`, `gui`, `gui-compose`) from repo files and builds the `podman run` argv.

See [ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full pipeline.

---

## Completed cycles (Shape Up)

| Pitch | Status | Link |
|---|---|---|
| [sandbox launcher](pitches/archive/shotgun-sandbox-launcher.md) | ✅ completed | [slices/archive/shotgun-sandbox-launcher/](slices/archive/shotgun-sandbox-launcher/) |
| [agent git commits](pitches/archive/agent-git-commits.md) | ✅ completed | [slices/archive/agent-git-commits/](slices/archive/agent-git-commits/) |
| [deliver uncommitted changes warning](pitches/archive/deliver-uncommitted-changes-warning.md) | ✅ completed | [slices/archive/deliver-uncommitted-changes-warning/](slices/archive/deliver-uncommitted-changes-warning/) |

### What's shipped from these cycles

- 4 auto-detected profiles (`repo`, `compose`, `gui`, `gui-compose`)
- Per-repo `.pi-sandbox` config (profile pin, path whitelist)
- One-time approvals for capabilities beyond detection
- `shotgun detect`, `shotgun run`, `shotgun deliver` CLI commands
- Nested Podman in compose mode (no host socket)
- `shotgun deliver` refuses the whole batch (exit 2) when any session has uncommitted changes

---

## In-progress cycle

| Pitch | Status | Slices audited? | Link |
|---|---|---|---|
| [sandbox image config](pitches/sandbox-image-config.md) | ⏳ in progress | ✅ 2026-09-28 | [slices/sandbox-image-config/](slices/sandbox-image-config/) |

### What's planned

| Slice | Goal |
|---|---|
| `01-image-key` | Parse `image` / `containerfile` keys from `.pi-sandbox` |
| `02-build-from-containerfile` | Build a per-repo image when `containerfile` is set |
| `03-approval-and-reprompt` | Approval gate for Containerfile builds, re-prompt on change |
| `04-scaffold-containerfile` | Generate a contract-correct starting Containerfile via `shotgun scaffold` |
| `05-wiring-docs-integration` | Final acceptance pass |

---

## Open bugs (tracked in `bugs/`)

6 sandbox escapes and edge cases tracked, each with Severity / Where / Repro / Fix direction. Fixed when closed.

| Filename | Severity | Issue |
|---|---|---|
| `git-commondir-redirect.md` | — | Submodule git commondir redirects |
| `nested-git-repo-in-workspace.md` | — | Nested git repo in workspace |
| `non-git-repo-can-be-git-inited.md` | — | Non-git repo git-init race |
| `selinux-private-label-breaks-parallel-sessions.md` | — | SELinux private-label conflicts |
| `writable-submodule-git-dirs.md` | — | Writable submodule git dirs |

---

## Open enhancements (tracked in `enhancements/`)

| Filename | What it is |
|---|---|
| `ask-when-detected-profile-changes.md` | Prompt if the auto-detected profile changed since last launch |

---

## Current branch / repo state

- **Branch:** `master` (clean, up-to-date with `origin/master`)
- **Ruby version:** ≥ 3.2 required
- **Runtime deps:** `toml-rb`
- **Test deps:** `minitest`, `rake`

---

## Quick links

- **Architecture:** [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- **Workflow:** [docs/WORKFLOW.md](docs/WORKFLOW.md)
- **Profiles:** [docs/profiles.md](docs/profiles.md)
- **AGENTS:** [AGENTS.md](AGENTS.md)
- **Rationale:** [idea.md](idea.md)
