# Shotgun

A Ruby CLI that launches an LLM coding agent (e.g. Pi) inside a **rootless Podman sandbox** whose only writable host path is the repository itself. The sandbox enforces a strict path whitelist and never exposes a host container socket — so even if the agent tries to escalate, the only thing it can touch is the repo.

## Table of Contents

1. [At a Glance](#at-a-glance)
2. [Core Security Model](#core-security-model)
3. [Capability Profiles](#capability-profiles)
4. [Quick Start](#quick-start)
5. [Using the Tool: Step-by-Step](#using-the-tool-step-by-step)
6. [Safe Leverage Patterns](#safe-leverage-patterns)
7. [Git Mode (Optional)](#git-mode)
8. [Customizing via `.pi-sandbox`](#customizing-via-.pisandbox)
9. [Supervising Sessions](#supervising-sessions)
10. [Integration & Testing](#integration--testing)
11. [Architecture](#architecture)
12. [Known Limitations](#known-limitations)
13. [Contributing](#contributing)

---

## At a Glance

```
shotgun launch
  ┌─────────────────────────────────────────────────────────┐
  │  repo files scanned → capability profile detected        │
  │  ──────────────────────────────                         │
  │  repo / compose / gui / gui-compose                    │
  │                                                         │
  │  Podman sandbox launched (rootless, no host socket)       │
  │  ─────────────────────────────────────────────────────── │
  │  • /workspace  ← repo (read/write)                      │
  │  • /home/dev/.pi ← agent state (named volume)           │
  │  • Agent config ← read-only forward                    │
  │  • No $HOME, no docker.sock, no sibling repos           │
  └─────────────────────────────────────────────────────────┘
```

Shotgun is designed so you can **jump on a client repo and not watch it** — let the agent work, and trust the sandbox to keep it from touching anything else on your machine.

### The Core Invariant

> **The agent's process tree can read/write a whitelist of paths, and it cannot exec on the host namespace.**

Everything else is a profile. No permission prompts; the jail *is* the policy.

---

## Core Security Model

### Why This Design

The trap with many LLM tooling setups: **a Docker/Podman socket is not a "tool." It is a second kernel API.**

If the agent can talk to an engine that can bind-mount host paths:
```
docker run -v /:/host
# or in compose: volumes: - /home/you/.ssh:/root/.ssh
```
...the whitelist is bypassed. That is a fundamental escape.

**Shotgun avoids this entirely by using nested Podman.** The sandbox never mounts a host socket. Nested compose only binds-mounts paths that already exist *inside the parent sandbox*. Nothing from `$HOME`, no sibling repos, no `/var/run/docker.sock`.

### What the Sandbox Cannot Do

| Action | Why |
|---|---|
| Read `/` or `/etc` beyond forwarded config | Mounts are explicitly limited |
| Write outside `/workspace` or `/home/dev/.pi` | Only those two paths are writable |
| Access `$HOME` | Not mounted at all |
| Reach host `docker.sock` / `podman.sock` | Never mounted |
| Access sibling projects | Repo is the only writable host mount |
| Use `--privileged` or escape namespaces | Rootless `userns` prevents this |
| Touch `~/.config/shotgun/` | Protected path, outside any mount |
| Reach herdr's control socket or type into another pane | Never mounted, no `HERDR_*` variables; state goes out through a write-only channel that takes three words ([details](docs/profiles.md#agent-state-reports)) |
| Read or write `.env`, `config/master.key` and other secret files in the repo | Covered by empty read-only overlays at launch ([details](docs/profiles.md#secret-files-in-the-repo)) |
| Reach hosts off the allowlist (**only with `--egress` or `[egress]`; egress is open by default**) | Internal network with no route out; an allowlist proxy is the only way off it ([details](docs/profiles.md#network-egress)) |

### What the Sandbox Can Do

| Action | How |
|---|---|
| Read/write the repo | `/workspace` bind mount |
| Persist agent state | Named volume (`pi-agent`) at `/home/dev/.pi` |
| Run a nested compose stack | Podman/Docker *inside* the sandbox |
| Run native GUI (optional) | Wayland socket passthrough (see `gui` profile) |
| Access read-only agent config | `~/.pi/models.json`, `skills/`, `themes/`, `extensions/` |
| Report its state (with `--events` or in a herdr pane) | `sh "$SHOTGUN_STATE" working\|blocked\|idle`, a per-session FIFO |

---

## Capability Profiles

Shotgun auto-detects a profile from repo files, or you can pin one with `.pi-sandbox`.

| Profile | Detection | Extra Reach | When to Use |
|---|---|---|---|
| `repo` | Default | `/workspace` + agent state | Vanilla Rails, plain Node, tests, TUI CLIs |
| `compose` | `compose.{yml,yaml}` or pinned | Nested Podman engine + fuse | Projects with `docker compose`, polyglot stacks |
| `gui` | `.desktop` / GUI markers + pinned | Wayland socket + optional X11 | Native GUI apps, native desktop tools |
| `gui-compose` | Both compose + gui markers | Both of the above | Rare; GUI client + compose deps |

### Profile Detection Heuristics

- **`repo`**: Default profile. Applied when no compose files or GUI markers exist.
- **`compose`**: Detected from `compose.yml`, `compose.yaml`, `docker-compose.yml`, `docker-compose.yaml`. A lone `Dockerfile`/`Containerfile` does **not** trigger compose mode — that's usually a deploy artifact.
- **`gui`**: Detected from `.desktop` files, or GUI dependency markers (e.g. `Cargo.toml` with `winit`/`gtk`/`qt`, `*.xcodeproj`).
- **`gui-compose`**: Rare. Both compose markers and GUI markers present.

---

## Quick Start

### Installation

```bash
# 1. Ruby 3.2+ and Bundler installed?
#    Install from the Gemfile:
bundle install

# 2. Build the agent image (needed for real launches):
podman build -t localhost/shotgun-agent:latest container/

# 3. Verify:
bundle exec rake                           # runs the full unit suite (~7s)
```

### First Launch

```bash
# Scan what profile a repo would use (dry run):
bundle exec exe/shotgun detect path/to/repo --paths

# Launch (default command: `pi`):
bundle exec exe/shotgun path/to/repo

# Launch with a specific command inside the sandbox:
bundle exec exe/shotgun path/to/repo rake db:migrate

# Run Claude Code or Codex instead of pi (signed in via read-only credentials):
bundle exec exe/shotgun --agent claude path/to/repo
bundle exec exe/shotgun --headless --agent codex path/to/repo -- codex exec --sandbox workspace-write "fix the build"

# Unattended, with an id of your own and a JSON event stream (see Supervising Sessions):
bundle exec exe/shotgun --headless --session-id run-42 --events /tmp/run-42.jsonl path/to/repo
bundle exec exe/shotgun sessions --json
bundle exec exe/shotgun stop run-42

# Launch without asking for approvals (use with caution):
bundle exec exe/shotgun --yolo path/to/repo

# Which sandbox backends this host has, and the guarantees each keeps:
bundle exec exe/shotgun backends

# Pick the backend (the host's choice; podman is the default and only one today):
bundle exec exe/shotgun --backend podman path/to/repo

# See the podman command WITHOUT launching:
SHOTGUN_NO_LAUNCH=1 bundle exec exe/shotgun path/to/repo
```

---

## Using the Tool: Step-by-Step

### Scenario 1: Standard Web Application (Rails, Node, etc.)

This is the **`repo`** profile — the safest and most common use case.

```bash
# 1. Scan the repo to confirm what will happen
bundle exec exe/shotgun detect path/to/rails-app --paths
# Expected output: repo, mounts: /workspace (repo)

# 2. Launch the agent
bundle exec exe/shotgun path/to/rails-app

# Inside the sandbox, Pi can:
#   - Read/write any file in /workspace (your repo)
#   - Run bundle, rails, rspec, npm, go test, etc.
#   - Access pi's models.json, skills, themes, extensions
#
# What Pi CANNOT do:
#   - Read ~/.ssh/id_ed25519 (not mounted)
#   - Touch a sibling project
#   - Access docker.sock
```

**Security guarantee:** The agent cannot write outside the repo and cannot exec against a host container engine.

---

### Scenario 2: Polyglot Stack with Docker Compose

When your project uses `docker compose`, use the **`compose`** profile.

```bash
# 1. Detect — should show "compose"
bundle exec exe/shotgun detect path/to/polyglot-stack --paths

# 2. Launch
bundle exec exe/shotgun path/to/polyglot-stack

# Inside the sandbox:
#   - The repo is at /workspace (read/write)
#   - A NESTED podman engine is inside the sandbox
#   - The agent's `docker`/`compose` talks to that nested engine
#   - `docker compose run my-service` works
#   - volumes: ./app:/app works (binds into the sandbox)
#   - volumes: /home/you/.ssh:/root/.ssh FAILS (path doesn't exist inside sandbox)
```

**Critical insight:** The whitelist survives compose. Any `volumes:` entry can only bind-mount paths that exist *inside the sandbox*. If the path doesn't exist in `/workspace` or `/home/dev`, compose rejects it.

---

### Scenario 3: Native GUI Applications

If you need the agent to run a native GUI tool (rare; TUI apps need nothing special), use the **`gui`** profile.

```bash
# 1. Detect — look for GUI markers
bundle exec exe/shotgun detect path/to/native-tool --paths
# Look for: "Detected: gui"

# 2. Launch (requires Wayland session)
bundle exec exe/shotgun path/to/native-tool
```

The GUI profile mounts your Wayland socket into the sandbox. **This is a hole by design** (input, clipboard, surfaces reach the compositor). The guarantee is: *cannot see other repos* — NOT: *cannot pester the compositor*.

---

### Scenario 4: Customizing with `.pi-sandbox`

Projects can ship a `./.pi-sandbox` file (TOML) to pin a profile and whitelist extra paths:

```toml
# ./.pi-sandbox
profile = "compose"
paths = [
    "tmp/",        # repo-relative — safe, always allowed
    "~/.bundle",   # home-relative — needs approval before first launch
]
```

**Important:** `.pi-sandbox` lives in the writable `/workspace`, so the agent can edit it. Any request **beyond** the auto-detected default (a pinned profile that differs from detection, or a `~/...` path) needs your **one-time approval** before launch. Shotgun prints the exact request and asks `[y/N]`. A yes is saved in `~/.config/shotgun/approvals.json` (a protected path the sandbox cannot reach).

Detection reads repo files too, so shotgun also remembers the profile each repo last launched with. If the agent adds a `compose.yml` or a GUI dependency and the detected profile **widens** (say `repo → compose`), the next launch shows the change and the file that triggered it, and asks `[y/N]` again. A repo's first launch and a narrowing change are recorded silently; `--yolo` skips the question.

---

## Safe Leverage Patterns

### Pattern 1: "Jump and Forget"

```bash
# Client gave you a repo. You want the agent to work on it.
# No babysitting required:

bundle exec exe/shotgun client-repo
# The sandbox launches. Pi is isolated. Your $HOME is untouched.
# Check back later. If things look right, deliver:
bundle exec exe/shotgun deliver
# Work the agent left on other branches arrives too, as shotgun/<id>-<name>.
```

### Pattern 2: Iterative Work with Git Mode

When you need the agent to commit and you want those commits on your host repo:

```bash
# 1. Enable git mode (one-time approval needed)
#    This creates a private clone inside the sandbox and
#    keeps your host repo read-only at /host.

# 2. Launch — the repo will prompt for git mode approval
bundle exec exe/shotgun path/to/repo
#    (or ask for git mode yourself, no approval, fine with --headless:
#     bundle exec exe/shotgun --git path/to/repo)

# 3. Inside the sandbox, the agent can commit freely.
#    Edits go to /workspace (a session volume), not /host.

# 4. When done, land the work on your host repo:
bundle exec exe/shotgun deliver path/to/repo
# Creates shotgun/<session-id> branches in your host repo.
```

### Pattern 3: Multiple Sessions in Parallel

```bash
# Launch multiple agents on the same repo:
# Each gets its own session volume, its own branch.
bundle exec exe/shotgun path/to/repo
# ... agent 1 works ...

bundle exec exe/shotgun path/to/repo
# ... agent 2 works (different session) ...

# Deliver all of them at once:
bundle exec exe/shotgun deliver path/to/repo
```

### Pattern 4: Development / Debugging

When you're building or testing the sandbox itself:

```bash
# 1. Run the unit suite (~7s)
bundle exec rake

# 2. Preview argv changes without launching podman
SHOTGUN_NO_LAUNCH=1 exe/shotgun path/to/repo
# stderr shows the full podman command

# 3. Run integration tests (requires podman + agent image)
SHOTGUN_INTEGRATION=1 bundle exec rake
```

---

## Git Mode (Optional)

When git mode is enabled (`git = true` in `.pi-sandbox`), the sandbox layout changes:

| Mount | What It Is | Permissions |
|---|---|---|
| `/host` | Your actual checkout | **Read-only** |
| `/workspace` | Private session clone | Read/write (named volume) |
| `/home/dev` | Linked worktree common dir | Read-only |

The agent starts on a branch `shotgun/<session-id>` at the commit you checked out. `origin` is `/host`. Everything the agent does stays in `/workspace`.

### Signed commits

Add `signing = true` next to `git = true` and the agent's commits are signed with a dedicated agent key, under the agent's own name and email, never yours. Create the key once with `shotgun signing create --name NAME --email EMAIL [--expires 30d]` and register the public key it prints on your forge as a signing key; `shotgun signing status` and `shotgun signing remove` manage it. A missing or expired key refuses the launch. `shotgun deliver` then reports each branch's signatures (`3 commits, all signed by agent key`), the other branches it keeps included. The key is readable inside the session, so see [docs/profiles.md](docs/profiles.md#signed-agent-commits) for what is handed in, how long the copy lives, and what a signature does and does not mean.

### `shotgun deliver`

Host-side command that collects **ended** sessions and creates `shotgun/<id>` branches on your host repo:

- Creates branches **only** — never moves an existing one
- Also keeps each other branch in the session that has commits not on `shotgun/<id>` or the session's starting point, as `shotgun/<id>-<name>` (listed as `also kept:` under the session; the footer counts them as `extra recoverable`). It never merges them; tags, stashes and commits on no branch are not kept. A session is marked delivered only once all its branches exist; one whose `shotgun/<id>-<name>` already exists elsewhere stays pending and `deliver` exits 2. If the clone's other branches can't be read (a broken branch ref), only `shotgun/<id>` lands, the session stays pending (`other branches could not be read; session left undelivered`) and `deliver` exits 2
- Never touches the branch you're currently on
- **Holds back any session with uncommitted work** (staged, unstaged, deleted, conflicted, or untracked files that aren't ignored) whole, with a reason, while clean sessions still deliver. Held-back records stay undelivered and keep their storage; exits 2 whenever anything is held back or failed
- Checks workspaces through a disposable git dir of its own, so the clone's hooks, fsmonitor, filters and includes never run
- Runs `git fetch` only as the host user (no hooks, no fsmonitor)
- Validates clones: refuses symlinks, redirects, temp refs
- Fetched objects are fsck-checked
- Clean empty sessions or gone volumes → delivered silently
- Running and starting sessions (launcher alive, no exit record yet) are left for a later run; a starting one is named on stderr
- `shotgun deliver --clean` then removes the volumes of the sessions it just delivered
- `shotgun clean --all` warns that discarding sessions loses any uncommitted work still in them

```bash
# Deliver all pending sessions
bundle exec exe/shotgun deliver

# Deliver for a specific repo
bundle exec exe/shotgun deliver path/to/repo
```

### `shotgun clean`

Removes what ended sessions leave behind: session volumes whose work is delivered (or where no agent ever ran), session records (dry runs' included) with their exit/stop files and id links, and a killed launcher's egress network, agent-state dir and session files. Running and starting sessions are never touched, and undelivered work is kept unless you pass `--all` and answer `y` on a terminal.

```bash
shotgun clean [path/to/repo]              # list, then ask y/N; without a terminal, list only (exit 2)
shotgun clean --yes path/to/repo          # no prompt: the safe set only (never undelivered work)
shotgun clean --session run-42 --yes      # one session, e.g. right after deliver
shotgun clean --everywhere --dry-run      # every repo, plus orphans and redundant shotgun-*:repo image tags
shotgun clean --json …                    # one JSON object: actions, kept, outcome
shotgun deliver --clean path/to/repo      # deliver, then remove the delivered sessions' volumes
```

When a session still holds uncommitted work, it is held back whole while the clean sessions deliver. Each held-back session is named with a reason, followed by a hint for looking at its workspace (a read-only listing command, described here rather than quoted):

```text
$ shotgun deliver
→ delivering agent work from 1 completed session:
    shotgun/20260927-084219-aaaa  1 commit  "clean work"
  delivered 1 branch to /path/to/repo
shotgun: warning: session 20260927-084218-bbbb has uncommitted changes; held back, not delivered.
shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them.
```

The exit status is 2. Commit or discard that work **inside the session workspaces** (not in your own checkout, whose changes never block delivery), and don't remove their session volumes while work remains in them; then run `shotgun deliver` again. Ignored files such as build output don't block delivery. A workspace that can't be checked reliably is reported as `shotgun: session <id>: cannot inspect workspace: …; held back, not delivered.` and is held back the same way.

---

## Customizing via `.pi-sandbox`

### Pinning a Profile

```toml
profile = "compose"
```

This overrides auto-detection. The agent won't launch with this profile until you approve it once.

### Whitelisting Extra Paths

```toml
paths = [
    "tmp/",            # repo-relative — always allowed
    "~/.bundle",       # home-relative — needs approval
    "~/.ssh",          # home-relative — needs approval (risky!)
]
```

Every path is validated against:
- No `/` or `$HOME` or home ancestors
- No protected paths (`~/.config/shotgun/`, etc.)
- Repo-relative paths are resolved and checked

### Masking Secret Files

Secret files in the repo (`.env`, `.env.*` but not `.env.example`/`.sample`/`.template`, `config/master.key`, `config/credentials/*.key`, private SSH keys, `*.p12`/`*.pfx`, `.netrc`, `.git-credentials`, `.pgpass`) are covered by empty read-only overlays in every profile, and Claude Code's `.claude/settings.local.json` by a writable `{}` of the session's own. The pre-launch summary lists each one.

```toml
mask = ["secrets/", "*.jks"]   # cover more; no approval needed
unmask = [".env.test"]         # expose a default match; needs approval, never granted headless
```

See [docs/profiles.md](docs/profiles.md#secret-files-in-the-repo) for the rules and limits.

### Limiting Network Egress

Egress is open by default, and that includes the host's private LAN, VPN and tailnet, not only the internet. To make it deny-by-default, pass `--egress` (the host-side switch, fine with `--headless`) or set it in the repo:

```toml
[egress]
policy = "allowlist"           # built-in list: model APIs, RubyGems, npm/yarn, GitHub, container registries
allow = ["*.mycorp.example"]   # add hosts (under --egress, a host beyond the built-in list needs approval)
defaults = false               # optional: only `allow`
```

The sandbox then runs on an internal network with no route out; a proxy allows the listed hosts on ports 443 and 80, and direct connections and DNS fail, nested compose containers included. An allowed name that resolves to a private address is refused unless that address is in `allow` too. The pre-launch summary lists the allowlist; when the session ends, shotgun names the hosts the proxy refused. See [docs/profiles.md](docs/profiles.md#network-egress).

### Resource Limits

Every sandbox runs under memory (half the host's, no swap beyond it), CPU (three quarters of the host's) and pids (4096) limits, nested compose containers included, so a runaway spec run or browser leak can't starve the host. Change them with `--memory 8g`, `--cpus 4`, `--pids-limit 2048` (`max` lifts one); a repo can only lower them:

```toml
[limits]
memory = "4g"   # above the default is capped; raise with --memory
```

See [docs/profiles.md](docs/profiles.md#resource-limits).

### Choosing the Agent

Pi is the default. `--agent claude` (Claude Code) or `--agent codex` (Codex) runs that agent instead; both are in the default image. A repo can set `agent = "claude"` in `.pi-sandbox`, which needs your approval once (the flag needs none and works with `--headless`).

Only the chosen agent's vetted files are forwarded, read-only: Claude Code's `~/.claude/.credentials.json`, `settings.json` (a copy without its credential helpers and all but a few model and endpoint `env` variables), `CLAUDE.md`, skills, agents and commands; Codex's `~/.codex/auth.json`, `config.toml` and `AGENTS.md`. Never their history, transcripts or `~/.claude.json`. Each agent writes to a private home that is discarded when the session ends, and starts without onboarding or folder-trust screens; its permission prompts are untouched. Under `--egress` the agent's API and sign-in hosts are allowed. A read-only token can't be refreshed and saved: refresh on the host before a long unattended run. See [docs/profiles.md](docs/profiles.md#agents).

### App Services (Databases, Caches)

A Rails app with Postgres and Redis can run both inside its own sandbox image (`shotgun scaffold`, then the scaffold's commented "your app's stack" hint) and start them from a repo script at the start of a session. That keeps it on the `repo` profile, the narrowest one, and lets an unattended launch pass `--allow-profiles repo`. Keeping `docker-compose.yml` works too, under the `compose` profile, at the cost of a nested engine, a wider sandbox and image pulls on every launch. [docs/services.md](docs/services.md) has the recipe, the start script and the tradeoffs.

---

## Supervising Sessions

Every launch is a session with an id, whether or not git mode is on. The summary prints it (`session: <id>`, or the private-clone line in git mode), the container carries it as the `shotgun.session` label, and its record lives in `~/.config/shotgun/sessions/` (a protected path the sandbox never sees). A supervisor can start, watch, list and end sessions without scraping text:

```bash
shotgun --headless --allow-profiles repo --session-id run-42 --events /run/runner/run-42.jsonl path/to/repo -- claude -p "fix the spec"
shotgun --headless --git --profile repo --session-id run-43 path/to/run-worktree   # git mode on the repo profile, no approval
shotgun sessions [path/to/repo] [--json]   # running, starting, ended, delivered (or unknown when podman can't be asked)
shotgun stop run-42                        # SIGTERM, then SIGKILL after 5s
shotgun kill run-42                        # SIGKILL now
shotgun --headless --allow-backends podman --session-id run-44 path/to/repo   # refuse any other backend
shotgun backends                           # this host's backends, availability, version and guarantees
```

- **`--session-id <id>`**: 1-64 letters, digits, `-` or `_`, starting with a letter or digit. It names the session record, the container label and, in git mode, the session volume (`shotgun-<repo>-<hash>-<id>`) and branch (`shotgun/<id>`). An id any earlier session already used, in any repo, is refused (exit 2). Without it Shotgun generates one (`20261205-084215-k3f9`).
- **`--events <path>`**: Shotgun appends one JSON object per line to `path`, which the supervisor names, so the agent keeps the terminal, stdout and stderr to itself. Use `/dev/fd/3` to hand Shotgun a descriptor; the file is refused inside the repo, where the agent could write fake events. Every line has `event`, `schema` (1), `time` and `session_id`. Events: `launch` (just before podman runs: `repo`, `git`, `profile`, `agent`, `image`, `container`, `pid`, `state_volume`, `volume` and `branch` in git mode, `detected_profile`, `profile_source` (`detected`, `.pi-sandbox` or `--profile`), `git_source` (`.pi-sandbox`, `--git` or null), `egress` {`enabled`, `source`, `network`, `hosts`}, `limits` {`memory`, `memory_bytes`, `cpus`, `pids` (null = unlimited), `sources`, `capped`}, `allowed_profiles`, `masked` count and `masked_paths`, `mounts` [{`type`, `source`, `target`, `mode`}]), `started` (`container_id`, once podman has created the container), `state` (see [Agent state](#agent-state-working-blocked-idle)) and `exit` (`exit_code`, `reason`, `agent_exit_status`, `message`, `container_id`). A launch refused before it starts emits only `exit`. New fields and events may be added; ignore what you don't know.
- **`--allow-profiles <p,…>`**: refuse the launch (exit 2, `refusal: "profile_not_allowed"` on the `exit` event) unless its resolved profile, detected, pinned by `.pi-sandbox` or by `--profile`, is one of these. Only restricts; repeating it intersects. Unattended agents: `--headless --allow-profiles repo`.
- **`--backend <name>`**: the sandbox backend (default `podman`, the only one today; anything else is refused with exit 2). It is the host's choice: `.pi-sandbox` can never pick one. The summary shows `backend: podman (rootless)`, and the record and `launch` event carry a `backend` object (`name`, `sandbox`, `workspace`); `shotgun sessions` shows it in its BACKEND column, and `stop`, `kill`, `deliver` and `clean` act on a session only through the backend that started it.
- **`--allow-backends <b,…>`**: refuse the launch (exit 2, `refusal: "backend_not_allowed"` with `backend` and `allowed_backends` on the `exit` event) unless its backend is one of these. Only restricts; repeating it intersects. A launch that needs a guarantee its backend doesn't keep is refused too (`refusal: "backend_lacks_guarantee"`), never downgraded; see [docs/profiles.md](docs/profiles.md#backends-and-their-guarantees).
- **`shotgun backends`**: lists each backend, whether it runs on this host (with its version, or why not) and the guarantees it keeps. Exit 0.
- **`--git`**: git mode from the host (your checkout read-only at `/host`, the agent commits in a private clone that `shotgun deliver` lands). It only narrows, so it needs no approval and works with `--headless`; like `.pi-sandbox`'s `git = true` it is refused (exit 2, `refusal: "git_needs_repo_profile"`) on any profile but `repo`.
- **`--profile <name>`**: pin a profile no wider than the detected one (`compose` → `repo`, `gui-compose` → `gui`, `compose` or `repo`, `gui` → `repo`). It wins over a `.pi-sandbox` pin and needs no approval; a wider one is refused (exit 2, `refusal: "profile_widening"`), never approved. Widening stays a `.pi-sandbox` pin plus your yes.
- A per-run worktree is a new path, so no approval names it. When `--git` and `--profile` cover everything its `.pi-sandbox` asks for (`git = true`, a narrowing `profile` pin), a headless launch needs none; anything else it asks for (paths, `unmask`, egress hosts, `agent`, `containerfile`) still needs an earlier yes for that path. The summary shows `profile: repo (--profile; detected: compose)` and `git mode: on (--git)`; the record and `launch` event carry `detected_profile`, `profile_source` and `git_source`.
- **`shotgun clean --session <id> --yes`** (or `shotgun deliver --clean`) removes a finished session's leftovers without a prompt; see [`shotgun clean`](#shotgun-clean). `--json` reports what was removed.
- **`shotgun stop|kill <id>`** works on a session started by any shotgun process, including one whose launcher was killed. It ends the session the way a normal exit does: the container (run with `--rm`) goes, and the egress proxy and network are removed; the session volume stays for `deliver`. A stop that arrives before the container starts keeps it from starting. If the launcher is still alive but hasn't recorded the end within 15 seconds, `stop` reports the request as pending and leaves the cleanup and exit record to the launcher. Stopping already-ended sessions exits 0.

To teach an agent on the host all of this in about 300 words, install its skill: `mkdir -p ~/.claude/skills/shotgun && shotgun skill > ~/.claude/skills/shotgun/SKILL.md`.

Exit statuses of a launch:

| Status | Reason (`exit` event) | Meaning |
|---|---|---|
| the agent's | `agent_exited`, `stopped`, `killed`, `interrupted` | The agent ran; its status passes through (128+signal when it was signalled) |
| 2 | `refused` | Usage error, a refused path or setting, a declined approval, a taken session id, a profile outside `--allow-profiles`, a widening `--profile`, or git mode off the `repo` profile (the last three add a `refusal` token) |
| 3 | `launch_failed` | Podman missing or failing (pull, build, egress proxy, `podman run` itself exiting 125), or the record couldn't be written |
| 75 | `approval_required` | `--headless` and something needs a person's approval (the event also carries `approval` and `requests`) |

An agent can exit 2, 3 or 75 itself, so a supervisor that must tell them apart reads the `reason` (from `--events`, or the `exit` field of `shotgun sessions --json`), not the status alone. Under `SHOTGUN_NO_LAUNCH` the reason is `dry_run`.

### Agent state: working, blocked, idle

With `--events`, or when launched from a [herdr](https://herdr.dev) pane, the agent reports what it is doing, and Shotgun passes it on:

- **`state` events** on the `--events` stream: `state` (`working`, `blocked` = waiting for the user, `idle` = done or waiting for the next prompt) and `source`. `source: "agent"` is the agent's own report; `source: "shotgun"` is Shotgun waiting on a person (`reason: "approval_prompt"` while its y/N prompt is up, `"approval_required"` just before a headless launch exits 75).
- **herdr:** from a herdr pane (`HERDR_ENV=1`, `HERDR_SOCKET_PATH`, `HERDR_PANE_ID` in the launcher's environment) each state goes to herdr as that pane's agent state, and the pane is released for herdr's screen detection when the session ends. A driver can wait for herdr's `done`/`idle` and trust it, and `blocked` finally shows approval prompts. Nothing to install; herdr stays optional.

Claude Code, Codex and pi report by themselves (their hooks or an extension, wired from session-only files, never from your host hook configuration). Any other command can report with `sh "$SHOTGUN_STATE" working|blocked|idle`. The sandbox gets only a write-only, per-session channel that takes those three words (rate-limited, anything else dropped); it never sees herdr's control socket, which can type into any pane. See [docs/profiles.md](docs/profiles.md#agent-state-reports).

---

## Integration & Testing

### Running Tests

```bash
bundle exec rake                    # Full unit suite (~7s)
bundle exec ruby -Itest test/shotgun/scan_test.rb  # One file
bundle exec ruby -Itest test/shotgun/scan_test.rb -n /cargo/  # Matching tests
SHOTGUN_INTEGRATION=1 bundle exec rake  # Real podman launches (needs image)
```

### Fixing a Sandbox Escape

1. Write the test first — a repro in `bugs/*.md` translates directly into one
2. Update `lib/shotgun/paths.rb` with the check
3. If what the sandbox can reach changes, update `docs/profiles.md`
4. Run `bundle exec rake` before committing

---

## Architecture

### Launch Pipeline

```
Scan.repo_facts
  │
  │ → repo files → RepoFacts
Paths.validate_repo
  │
  │ → refuse /, $HOME, home ancestors, protected paths
Override.load
  │
  │ → parse ./.pi-sandbox
Profile.detect
  │
  │ → RepoFacts → "repo" | "compose" | "gui" | "gui-compose"
Override.resolve
  │
  │ → pinned profile wins over detection
Profile.restrict!
  │
  │ → refuse a profile outside --allow-profiles
Paths.expand_and_validate
  │
  │ → vet .pi-sandbox paths
Mask.resolve
  │
  │ → secret files to cover with empty read-only overlays
Egress.resolve
  │
  │ → the egress allowlist (--egress or [egress]), or open
Limits.resolve
  │
  │ → memory/CPU/pids limits (flags, [limits] can only lower, host defaults)
Approval.request
  │
  │ → what .pi-sandbox asks for beyond detection (or nil)
Paths.mounts
  │
  │ → ~/… entries → bind mounts under /home/dev
Harness.forwarding
  │
  │ → vetted agent config → read-only mounts
GitDir.mount / .guards
  │
  │ → worktree common dir; read-only hooks/config
  │
Launch / ComposeLaunch / GUILaunch
  │
  │ → build argv for the profile
→ summary lines
```

### Key Files

| File | Responsibility |
|---|---|
| `exe/shotgun` | CLI dispatch, detection, launching, delivery, `sessions`/`stop`/`kill` |
| `lib/shotgun/plan.rb` | Pipeline orchestration and summary text |
| `lib/shotgun/scan.rb` | Detection heuristics |
| `lib/shotgun/profile.rb` | Profile definitions and detection mapping |
| `lib/shotgun/paths.rb` | **Security core:** home checks, protected dirs |
| `lib/shotgun/approval.rb` | User prompts and `approvals.json` storage |
| `lib/shotgun/agent.rb` | Built-in agents (pi, Claude Code, Codex): command, session-only home, env, egress hosts |
| `lib/shotgun/harness.rb` | Per-agent config forward lists (audit comments inside) |
| `lib/shotgun/egress.rb` | Egress allowlist, sandbox network flags, proxy lifecycle |
| `lib/shotgun/session.rb` | Session ids, records and their index under `~/.config/shotgun/sessions/` |
| `lib/shotgun/lifecycle.rb` | `--events` stream, exit records and reasons, session states, stop/kill |
| `lib/shotgun/state_broker.rb` | Agent-state channel: the per-session FIFO and reporter, validation and rate limit, the agents' hook files, herdr forwarding |
| `lib/shotgun/launch.rb` | Base `repo` podman argv |
| `lib/shotgun/compose_launch.rb` | Nested-engine argv |
| `lib/shotgun/gui_launch.rb` | Wayland socket extras |
| `lib/shotgun/deliver.rb` | Host-side commit landing |
| `lib/shotgun/workspace_status.rb` | Uncommitted-work check for session workspaces before delivery |
| `container/Containerfile` | Agent image definition |
| `container/egress-proxy.mjs` | The allowlist proxy (runs beside the sandbox, from the agent image) |

---

## Known Limitations

1. **Nested compose I/O:** Slightly uglier than host Docker; file watchers can be flaky across overlay. This trade is in scope.
2. **Native GUI isolation:** The weakest profile. Wayland is a hole by design (input, clipboard, surfaces). Treat `gui` as "cannot see other repos," not "cannot pester the compositor."
3. **SELinux:** mounts use the shared `:z` label so parallel sessions can share a repo. Requires `--security-opt seccomp=unconfined` on some systems.
4. **No GPU passthrough:** Not yet. GPU access requires additional device mounting beyond current design.
5. **Port publishing:** Nested compose publishes ports inside the parent unless explicitly published further. Use host container ports for the parent's published ports.
6. **Agent state persistence:** Session volumes outlive sessions until `shotgun deliver --clean` or `shotgun clean` removes them (undelivered work only with `clean --all` on a terminal). The per-repo `/home/dev/.pi` state volume is never removed by Shotgun.
7. **Secret masking is decided at launch:** a secret file created during the session is not masked, and a host program that saves a masked file by renaming a new file over it (many editors do) exposes the new content for the rest of the session. Only the working tree is masked: anything ever committed stays readable through git.
8. **Network egress is unbounded by default:** unless you pass `--egress` or set `[egress] policy = "allowlist"` in `.pi-sandbox`, the sandbox can reach anything the host network can (its private LAN, VPN and tailnet included), so anything the agent reads it can send anywhere. Under the policy, allowed hosts that accept data (a model API, GitHub with a token) are still channels, only ports 443 and 80 are offered, and a policy set only in `.pi-sandbox` can be turned off by the agent for the next launch; use `--egress` when it must hold.
9. **Agent credentials are read-only and readable:** a forwarded token can't be refreshed and saved by the agent (it may refresh in memory, or fail when it expires; with providers that rotate refresh tokens a sandbox refresh can sign the host's copy out), and anything in the sandbox can read it. A key-holding proxy is not built.
10. **Session records last until cleaned:** every launch (dry runs too) leaves a small record under `~/.config/shotgun/sessions/`, and its id stays taken until `shotgun clean` prunes the record (dry runs' right away, git-mode sessions' once their volume is gone). A pruned id can be used again, except in git mode while its `shotgun/<id>` branch still exists in the repo: that launch is refused (exit 2) until the branch is renamed or deleted, since deliver never moves an existing branch. A launcher killed with SIGKILL writes no exit record, so `shotgun sessions` shows its session as ended with no exit until `shotgun stop` records one.
11. **Agent state is what the agent says:** a report is trusted as far as the agent is (a compromised agent can say `idle` while working, never more). Claude Code reports only when the command starts with `claude`, pi only when it starts with `pi` (or is empty on the default image); Codex's hooks run because Shotgun ships Codex's trust records for them, recorded from the image's pinned Codex, so a different Codex may skip or ask to review them. Panes for agents that don't report keep herdr's screen-based detection.

---

## Contributing

1. **Find the file** in the table in `docs/ARCHITECTURE.md`
2. **Match local style** — each public method has doc comments with `@param`, `@return`, `@raise`
3. **Update docs if behavior changes:**
   - Changes to sandbox reach → `docs/profiles.md`
   - New forwarded config → audit comment in `lib/shotgun/harness.rb`
4. **Run `bundle exec rake`** before committing
5. **One logical change per commit** — lowercase imperative subject, e.g. `mount git hooks read-only in sandbox`

---

## Resources

- [Architecture](docs/ARCHITECTURE.md) — How everything works, file by file
- [Workflow](docs/WORKFLOW.md) — Build, test, commit conventions
- [Profiles](docs/profiles.md) — User-facing security guarantees per profile
- [Design rationale](idea.md) — Why nested Podman, why no host socket
- [Bugs](bugs/) — Known sandbox escapes and fixes
- [Enhancements](enhancements/) — Proposed features
