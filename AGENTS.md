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

Quick start: `bundle install && bundle exec rake`. Entry point: `exe/shotgun`, then `lib/shotgun/plan.rb`.

Hard rule: never widen what the sandbox can see without a matching check in `lib/shotgun/paths.rb`. That means no `$HOME`, no host container socket, and nothing in `Paths::PROTECTED_DIRS`.
