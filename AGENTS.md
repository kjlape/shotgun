# AGENTS.md

Shotgun: a Ruby CLI that runs a coding agent in a rootless Podman sandbox whose only writable host path is the repo. It detects a capability profile (`repo`, `compose`, `gui`, `gui-compose`) from repo files and builds the `podman run` argv.

- **How it works, which file does what:** [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- **Build, test, commit, and planning conventions:** [docs/WORKFLOW.md](docs/WORKFLOW.md)
- **User-facing security guarantees per profile:** [docs/profiles.md](docs/profiles.md). Update it when you change what the sandbox can reach. `test/shotgun/profiles_doc_test.rb` checks some of its wording.
- **Why it's designed this way:** [idea.md](idea.md)
- **Known holes and planned work:** `bugs/`, `enhancements/`

## Feature work: pitch → slices (Shape Up)

1. **Pitch** (`pitches/<slug>.md`, `draft-pitch` skill). Covers Problem, Appetite, Solution, Rabbit Holes and No Gos. It describes *what* users can do and *why*, never *how*: no class names, internal paths or code. Frontmatter `status: pitched`.
2. **Slices** (`slices/<slug>/`, `draft-slices` skill, only from a `pitched` pitch). `00-overview.md` holds the dependency graph and waves. Wave 1 is the foundation, the middle waves run in parallel, and the last wave wires things together. Numbered `NN-<verb-phrase>.md` files are vertical end-to-end slices (at most 7 per cycle), each with exact file paths, pseudocode signatures, an observable "done when", and unit plus CLI tests. Drafting them sets the pitch to `status: in_progress`.
3. **Build** the slices in dependency order. When the cycle is done, mark the slices and the pitch completed.

Never cross a Rabbit Hole or implement a No Go. Flag it instead.

Keep [docs/STATUS.md](docs/STATUS.md) current: update it whenever a pitch changes status, a cycle is archived, or a bug is opened or archived.

## Building a cycle: Builder + Manager agent team

- **Manager** (`.pi/agents/Manager.md`) — reads the plan, dispatches Builders in dependency order via the `Agent` tool, steers them, verifies results, and merges into the cycle branch. Never edits product code itself.
- **Builder** (`.pi/agents/Builder.md`) — implements one slice or bug fix in its own git worktree on `cycle/<cycle>-<slice>`, commits, verifies, reports.
- **Bug Reporter** (`.pi/agents/Bug Reporter.md`) — writes up reported bugs as `bugs/<slug>.md` files with severity and dollar-scaled effort/value estimates.
- One slice or bug, one builder, one branch, one worktree. Builders never touch `master`; the cycle branch is the integration target and the human lands it.
- `bin/cycle start|builder|merge|drop|status` drives the branch/worktree topology. `bin/builders check` reports Builder-model availability. `bin/manager` runs pi as the Manager session so Builders appear in the FleetView.

## Bug tracking (`bugs/`)

Bugs are files named for the symptom (`bugs/<slug>.md`, shape in [docs/WORKFLOW.md](docs/WORKFLOW.md)). A bug fix is dispatched to a Builder like a slice; only the Manager moves the file to `bugs/archive/<slug>.md` after verifying the fix — the builder never archives its own bug. Never delete a bug file.

Quick start: `bundle install && bundle exec rake`. Entry point: `exe/shotgun`, then `lib/shotgun/plan.rb`.

Hard rule: never widen what the sandbox can see without a matching check in `lib/shotgun/paths.rb`. That means no `$HOME`, no host container socket, and nothing in `Paths::PROTECTED_DIRS`.
