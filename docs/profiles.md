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
