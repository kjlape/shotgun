# Shotgun capability profiles

Shotgun runs the agent process tree inside a rootless Podman container whose
only writable host path is the repo, plus a per-project named volume for agent
state. The profile decides what extra reach, if any, the sandbox gets.

## `repo`

The default. Repo mounted read/write at `/workspace`; agent state in a named
volume. Nothing else from `$HOME`, no host container socket. TUI apps need
nothing special beyond a real PTY. Standard container-to-host networking
reaches host-published ports — use this when a stack already runs on the host.

**Guarantee:** the agent cannot read `$HOME` (SSH keys, sibling repos) and
cannot exec against a host container engine.

## `compose`

`repo` plus a container engine *inside* the sandbox. The agent's container
tooling talks only to that nested engine (via an in-sandbox `DOCKER_HOST`), so
any `volumes:` entry can only bind-mount paths that exist inside the sandbox.
`volumes: ./app:/app` works; `volumes: /home/you/.ssh:/root/.ssh` has nothing
to mount.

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
