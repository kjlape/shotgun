# Architecture

Shotgun turns a repo directory into one `podman run …` command, then execs it. Almost everything is pure functions that build argv arrays. Only `Runner`, `Approval` (it prompts and writes a file), `GitDir.guards` (it creates missing hooks/config), the `Session` store and `Deliver` (host git and podman, for `shotgun deliver`) touch the outside world.

## Launch pipeline

`exe/shotgun` (the `Shotgun::CLI` module lives there, not in `lib/`) parses args and calls `Plan.for(repo, args)`. `Plan.for` in `lib/shotgun/plan.rb` is the whole pipeline in order:

```
Scan.repo_facts          repo files → RepoFacts (has_compose_file, has_gui_markers)
Paths.validate_repo      refuse /, $HOME, home ancestors, protected paths
Override.load            parse ./.pi-sandbox (TOML: profile, paths)
Profile.detect           RepoFacts → "repo" | "compose" | "gui" | "gui-compose"
Override.resolve         a pinned profile wins over detection
Paths.expand_and_validate  vet .pi-sandbox paths (repo-relative or ~/.dotdir only)
Approval.request         what .pi-sandbox asks for beyond detection (or nil)
Paths.mounts             ~/… entries → bind mounts under /home/dev
Harness.forwarding       vetted agent config → read-only mounts
GitDir.mount / .guards   worktree common dir; read-only hooks/config
  (git = true: GitDir.mount under /host, read-only; no guards;
   Session id/record, GitDir.head/identity, Session.setup_command)
→ Launch / ComposeLaunch / GUILaunch  build argv for the profile
→ summary lines           (+ Session.pending_count notice: ended, undelivered
                            sessions; silent when podman can't be asked)
```

The CLI then runs `Approval.check` (a saved approval, `--yolo`, or a y/N prompt), prints the summary, and calls `Runner.run(argv)`.

## Delivery (`shotgun deliver`)

Host-side only, never inside a sandbox. `CLI.deliver` in `exe/shotgun`:

```
Paths.validate_repo
Session.all → undelivered → Session.pending(running: Session.running_ids)
Deliver.prepare          phase 1, no branches: per session, volume mountpoint
                         (gone → empty), check_clone, fetch clone HEAD into
                         refs/shotgun-deliver/<id>-<pid>, count base..HEAD
                         (0 → empty), tip subject, refuse a shotgun/<id>
                         elsewhere; any error removes the temp refs
empty sessions           marked delivered silently
Deliver.create_branches  phase 2: update-ref shotgun/<id> <sha> "" (must not
                         exist); mark each record delivered as it lands
```

Rootless podman keeps a volume under `volumes/<name>/`, a 0700 dir owned by a subordinate uid, so the host user can't even stat the clone. Only the reading side enters podman's user namespace: `check_clone` runs its probe under `podman unshare`, and the fetch passes `--upload-pack 'podman unshare git upload-pack --strict'`. The fetching git runs as the plain host user, so every object and ref it writes into the host repo keeps the user's ownership. Tests pass `wrap: []` and a plain directory instead.

## Files

| File | Responsibility | Edit when… |
|---|---|---|
| `exe/shotgun` | CLI dispatch: `detect`, `run`, `deliver`, default launch, `--yolo`, exit codes (2 usage/refusal/failed delivery, 3 launch failure) | adding flags or subcommands |
| `lib/shotgun.rb` | require list | adding a module |
| `lib/shotgun/plan.rb` | pipeline orchestration and summary text | adding a pipeline step or summary line |
| `lib/shotgun/scan.rb` | detection heuristics: compose file names, GUI deps, `.desktop`, bundle and flatpak markers | changing what triggers a profile |
| `lib/shotgun/profile.rb` | `PROFILES`, `RepoFacts`, the facts → profile mapping | adding a profile |
| `lib/shotgun/override.rb` | `.pi-sandbox` parsing and validation | adding an override key |
| `lib/shotgun/paths.rb` | **security core:** home/protected checks, whitelist expansion, `PROTECTED_DIRS` | changing anything a mount can reach |
| `lib/shotgun/approval.rb` | approval requests, the prompt, the `~/.config/shotgun/approvals.json` store | changing what needs user consent |
| `lib/shotgun/harness.rb` | vetted list of host agent config forwarded read-only (with audit notes) | forwarding new agent config |
| `lib/shotgun/git_dir.rb` | linked-worktree common-dir mount; read-only hooks/config guards | git-related escapes |
| `lib/shotgun/launch.rb` | base `repo` argv: keep-id userns, `/workspace`, state volume, `-i`/`-t` | changing base mounts or flags |
| `lib/shotgun/compose_launch.rb` | nested-engine argv: uid/gid maps, fuse, tun, seccomp, `DOCKER_HOST`; `gui_compose_args` | nested Podman issues |
| `lib/shotgun/gui_launch.rb` | Wayland socket and optional X11 passthrough | GUI profile issues |
| `lib/shotgun/runner.rb` | spawns podman on the inherited TTY; `SHOTGUN_NO_LAUNCH` test hook | process and signal handling |
| `lib/shotgun/session.rb` | git mode (`git = true`): session ids, branch and volume names, host-side records under `~/.config/shotgun/sessions/`, pending/running sessions, the pre-agent clone script | changing git-mode sessions or delivery inputs |
| `lib/shotgun/deliver.rb` | `shotgun deliver`: clone redirect checks, fetch into temp refs through `podman unshare`, atomic `shotgun/<id>` branch creation, output lines | changing how agent commits reach the host |
| `lib/shotgun/slug.rb` | per-repo state volume name (`shotgun-<name>-<sha6>`) | — |
| `container/Containerfile` | agent image (`localhost/shotgun-agent:latest`): Alpine, podman, pi, `dev` user uid 65535 | changing the sandbox userland |
| `container/{storage,containers}.conf` | nested engine: vfs storage, slirp4netns networking | nested engine config |
| `container/entrypoint.sh` | starts the nested podman API socket when `DOCKER_HOST` is set | — |

## How profiles compose

Each profile layer inserts flags before the image name in the argv the layer below produced:

- `repo`: `Launch.podman_args`
- `compose`: `repo` with `--userns=keep-id` swapped for explicit `UID_MAPS`, plus devices, seccomp/unmask, and `DOCKER_HOST`
- `gui`: `repo` plus the Wayland env and socket mount
- `gui-compose`: `compose` plus the `gui` extras, deduplicated

Tests pin argv shape, so check flag ordering when you change these.

## Invariants (don't break these)

- The only read/write host mounts are the repo (`/workspace`, `:Z`), the named state volume (`/home/dev/.pi`), and `~/.dotdir` paths the user approved.
- In git mode the repo is bound read-only at `/host` and `/workspace` is a per-session named volume; nothing of the host repo is writable. The CLI writes the session record after approval and before launch.
- Host git touches a session volume only as the source of `git fetch` (upload-pack, `--strict`), after `Deliver.check_clone`, and only as the host user; delivery creates branches with an empty old value, so it never moves an existing one.
- No host container socket, ever. Compose talks only to the nested engine.
- `.pi-sandbox` lives in the writable workspace, so it's untrusted. Anything beyond detection goes through `Approval`.
- Every path, including forwarded config and symlink targets, is checked with `Paths.home_exposure` and `Paths.protected_hit`.
- UID 65535 has to match in three places: `Launch::AGENT_UID`, `ComposeLaunch::DEV_UID`, and the Containerfile. The comment block in `compose_launch.rb` explains why.
- Errors are raised as `Shotgun::Error` (`lib/shotgun/error.rb`). The CLI prints them as `shotgun: <msg>`.

## Other docs

- `docs/profiles.md`: user-facing guarantees and override syntax
- `idea.md`: the original design rationale (why nested Podman, why no host socket)
- `bugs/`: known sandbox escapes and bugs, with repro and fix direction
- `enhancements/`: proposed features
- `pitches/` and `slices/`: Shape Up planning history for the initial build
