# Shotgun capability profiles

Shotgun runs the agent process tree inside a rootless Podman container whose
only writable host path is the repo, plus a per-project named volume for agent
state. The profile decides what extra reach, if any, the sandbox gets.

## `repo`

The default. Repo mounted read/write at `/workspace`; agent state in a named
volume. Nothing else from `$HOME` is writable, no host container socket. TUI
apps need nothing special beyond a real PTY. Standard container-to-host
networking reaches host-published ports — use this when a stack already runs
on the host.

The git dir's `hooks/` and `config` (and `config.worktree` files, when
`extensions.worktreeConfig` is on) are mounted read-only, as is a linked
worktree's `.git` file, so the agent can't plant code for host git to run.
Git inside the sandbox can still commit, but commands that write config
(`git remote add`, `git push -u`) fail there; run them on the host.

**Guarantee:** the agent cannot write outside the repo (or read `$HOME` beyond
the vetted list below) and cannot exec against a host container engine.

### `repo` with `git = true`

A repo can ask for git mode in `.pi-sandbox` (`git = true`). Like a profile
pin, it needs your one-time approval before launch, and it is refused on any
profile but `repo`. In git mode the sandbox is laid out differently:

- **`/host` is your checkout, read-only.** The working tree and its git data
  (and a linked worktree's common git dir) are all read-only, so the agent
  can read history, branches and your uncommitted files but can't write,
  delete or plant anything there. Nothing is pinned piecemeal: none of the
  host repo is writable.
- **`/workspace` is the agent's private clone,** in a named volume of its own
  (`<state volume>-<session id>`), new on every launch. It starts at the
  commit your checkout had at launch, on the branch `shotgun/<session id>`,
  with the `user.name`/`user.email` your own commits in this repo would get
  (or a `shotgun` placeholder when you have none). `origin` is `/host`.
- **Work reaches your repo only as commits, through `shotgun deliver`.** The
  agent's edits don't show up live in your checkout, and its uncommitted
  files stay in the session volume.

Shotgun keeps a record of each session (its volume, branch and starting
commit) under `~/.config/shotgun/sessions/`, a protected path the sandbox
can never reach, so the agent can't forge where its work started or whether
it was delivered. Session volumes outlive the session; shotgun doesn't clean
them up.

`shotgun deliver [<repo>]` (default `.`) collects every session that has
ended and hasn't been delivered yet, and creates `shotgun/<session id>` in
your repo at the commit the agent's clone had checked out. It never prompts
and never touches a running session. Delivery:

- **creates branches only.** It never moves an existing branch (a
  `shotgun/<id>` that already exists elsewhere is refused, not
  fast-forwarded), and never touches or checks out the branch you're on.
- **runs nothing from the clone.** Host git reads the clone only as the
  source of a `git fetch`, which runs none of the clone's hooks, fsmonitor or
  upload-pack hook. Before fetching, shotgun refuses a clone whose `.git` is
  a file or symlink, contains any symlink, or has a `commondir` or
  `objects/info/alternates` redirect, so the fetch can't be pointed at
  another repo on your machine. Every fetched object is fsck-checked.
- **fetches nothing from remotes** (submodule recursion is off).
- **is all or nothing until branches start landing.** If any session can't
  be read, nothing is delivered; if creating a branch fails, the branches
  already created are listed before the error.

A session with no commits of its own, or whose volume is gone, is marked
delivered without a word.

**Guarantee:** a git-mode sandbox cannot write any part of the host repo,
working tree or git data included.

## Forwarded agent config

Whatever agent runs in the image needs its configuration, so a small vetted
set of paths is forwarded read-only on every launch (`lib/shotgun/harness.rb`
is the source of truth — this section summarizes its audit):

- pi: `models.json`, `auth.json`, `settings.json`; the skills locations
  (`~/.agents/skills`, `~/.pi/agent/skills`), `themes/`, `extensions/`,
  `prompts/`.

`auth.json` is the practicality concession: without it the sandboxed agent
cannot make a single model call. Everything else on the list is inert
configuration or instructions. Credentials, SSH keys, git credentials, the
host agent's sessions and trust decisions, and podman/docker config are
protected paths and never forwarded. What is not on the list does not go
over; edits happen there first and are re-audited before forwarding.

Stow-style symlinked skill entries are resolved and mounted individually
(dangling entries are skipped), and every symlink is checked: a link that
resolves to `$HOME`, its ancestors, or a protected path refuses the launch.

## `compose`

`repo` plus a container engine *inside* the sandbox. The agent's container
tooling talks only to that nested engine (via an in-sandbox `DOCKER_HOST`), so
any `volumes:` entry can only bind-mount paths that exist inside the sandbox.
`volumes: ./app:/app` works; `volumes: /home/you/.ssh:/root/.ssh` has nothing
to mount.

Detected when the repo root has a compose file (`compose.yml`,
`compose.yaml`, `docker-compose.yml`, `docker-compose.yaml`). A lone
`Dockerfile`/`Containerfile` doesn't count — it is usually a deploy artifact
(`rails new` ships one). To build images in the sandbox anyway, pin
`profile = "compose"` in `.pi-sandbox`.

**Guarantee:** the whitelist survives compose. Accept slightly uglier I/O and
occasionally flaky file watchers — that trade is in scope, hardening parity
with a host engine is not.

## `gui`

`repo` plus a Wayland socket passthrough. **A Wayland socket is a hole (input,
clipboard, surfaces). The guarantee is: cannot see other repos — not: cannot
pester the compositor.** This profile is weaker by design and documented as
such; brokered compositor isolation is out of scope.

Optional X11 fallback (`allow_x11`) mounts `/tmp/.X11-unix` read-only when a
client app needs it.

## `gui-compose`

GUI client plus compose dependencies. Both of the above — Wayland socket and
nested engine. The heavy profile; never the default.

## Overrides and approval

A repo can commit a `./.pi-sandbox` file to pin a profile or whitelist extra
paths:

```toml
profile = "compose"
paths = ["tmp/", "~/.bundle"]
```

`.pi-sandbox` sits in the writable `/workspace`, so the agent can edit it. Any
request beyond the auto-detected default (a pinned profile that differs from
detection, or a `~/...` path, which mounts read/write) needs your approval
before launch. Shotgun prints the exact request and asks `[y/N]`. A yes is
saved in `~/.config/shotgun/approvals.json`, keyed by the repo and the exact
request (resolved profile plus each path and where it resolves), so the next
launch doesn't ask. If anything in the request changes, including the detected
profile under it, shotgun asks again. With no terminal to ask on, it refuses to
launch. `shotgun --yolo <repo>` (or `shotgun run --yolo <repo>`) approves
without asking and saves nothing. The approval store is a protected path: no
whitelist or repo may reach `~/.config/shotgun`.
