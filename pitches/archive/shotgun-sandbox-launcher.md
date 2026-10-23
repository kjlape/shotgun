---
status: completed
pitched: 2026-09-26
started: 2026-09-26
completed: 2026-09-26
audited: ~
slices: slices/archive/shotgun-sandbox-launcher/
---

# Shotgun: sandboxed launcher for agent work on client repos

## Problem

When I jump onto a client repo and hand it to an agent, I have two bad options today:

- **Run the agent unrestricted on the host.** It can read `~/.ssh`, sibling client repos, and everything else in my home directory. To keep it safe I have to sit there clicking "allow" on every action — which means I'm watching it, which defeats the point of delegating.
- **Give it access to the host Docker (or Podman) socket "just for this client."** The moment the agent can talk to an engine that bind-mounts host paths, any file whitelist is fiction. One `docker run -v /:/host` or one compose `volumes:` line pointing at my home directory and the jail is gone.

What I actually want is a small invariant: **the agent's process tree can read/write a whitelist of paths (the repo, plus things I explicitly add), and it cannot exec against the host.** Everything else — memory limits, permission prompts, clever filesystems — is a profile detail I don't want to think about per project.

The friction shows up on every engagement:

- Vanilla Rails/Node/CLI projects are simple, but there's no one command that sets them up safely, so I hand-roll a container invocation each time — or don't, and regret it.
- Polyglot/compose projects are worse: the services need Docker, and "Docker" has so far meant "the host socket," which means no sandbox at all.
- Native GUI apps need a compositor, which sounds like another special case, so GUI work historically just happened unsandboxed.
- If a stack is already running on the host and the agent only needs to hit its ports, handing over any socket is overkill — but there's no story for "reach the host's ports without reaching the host."

## Appetite

One cycle. Scope is limited to a single launcher command with four capability profiles (repo, compose, gui, gui-compose), automatic profile detection from repo files, and a per-project override file. No new daemon, no agent-harness changes, no work on the container image registry or CI.

## Solution

A launcher that always runs the agent (and its tools) inside a rootless container whose **only writable host path is the repo**, plus an optional named volume for agent state. No resource caps, no permission prompts — the jail is the policy. Approvals for the agent itself are turned off inside the jail; if you still find yourself clicking "allow," the sandbox failed.

The user picks nothing by default. The launcher **detects** the capability profile from files in the repo:

```
$ shotgun ~/dev/client-rails
→ detected profile: repo
  mounting: ~/dev/client-rails → /workspace
  agent state: named volume (per-project)
  approvals: off
  launching agent…
```

### Breadboard

```
┌─────────────── host ────────────────┐
│  your terminal                      │
│  $ shotgun <repo> [args]            │
│        │                            │
│        ▼  detect profile            │
│  ┌──────────────────────────────┐   │
│  │ containerized agent          │   │
│  │                              │   │
│  │  /workspace ←── the repo     │   │
│  │  agent state (named volume)  │   │
│  │  …profile extras below…      │   │
│  └──────────────────────────────┘   │
│  nothing else from $HOME,           │
│  no host container socket           │
└─────────────────────────────────────┘
```

### Profiles

**`repo`** — vanilla Rails, plain Node, tests, most CLI tools, and any TUI app. The repo is mounted read/write; everything runs at host speed with no VM-style caps. The agent cannot read your SSH keys or sibling repos. TUI apps need nothing special beyond a real PTY.

**`compose`** — compose-only or polyglot stacks. Adds one thing: a container engine *inside* the sandboxed container, and the agent's container tooling talks only to that nested engine. This is the key move: the nested stack can only bind-mount paths that exist inside the sandbox, so `volumes: ./app:/app` works and `volumes: /home/you/.ssh:/root/.ssh` simply has nothing to mount. The whitelist survives compose. Services publish their ports and the agent reaches them normally. Host processes (Rails, Express) keep running in the sandbox itself at full speed; only the services live in the nested stack.

**`gui`** — native GUI apps (Wayland desktop targets). Same as `repo` plus a Wayland socket so the app can draw. This profile is honestly weaker by design: a Wayland socket is a hole (input, clipboard, surfaces), so the guarantee is "cannot see other repos," not "cannot pester the compositor." Documented as such, not papered over.

**`gui-compose`** — GUI client plus compose dependencies. Both of the above, rare, explicitly the heavy profile and never the default.

### Detection and override

Detection is heuristics over repo files: a compose file or containerfile suggests `compose`; desktop-entry, GUI-framework manifests, or app-bundle markers suggest `gui`; both → `gui-compose`; otherwise `repo`.

A project remembers its own answer via a small checked-in file:

```toml
# ./.pi-sandbox — committed so the client repo remembers
profile = "compose"
```

And extra host paths can be whitelisted explicitly, per project, when the job needs them:

```toml
paths = ["~/.bundle", "tmp/"]   # never implicitly; never $HOME
```

### Reaching host services without the host

If a stack is already running on the host and the agent only needs its ports, use the `repo` profile: standard container-to-host networking reaches host-published ports. No socket, no mounts.

### What the user never does

- Never passes a host container socket, even "just for logs."
- Never answers permission prompts during agent work.
- Never hand-writes a container invocation per project — the launcher + profile + override file cover the cases.

Git remains the undo button: dirty-tree resets and worktrees, not fancier filesystem tricks.

## Rabbit Holes

- **Don't build a socket proxy for the host engine** "with a filter that rejects bad bind mounts." Filtering bind mounts out of a container API is whack-a-mole (volumes, compose interpolation, new API surfaces) and a proxy that misses one is an escape. Nested compute is the answer; anything that forwards the host API is a wrong turn.
- **Don't add resource limits, cgroup tuning, or VM sizing.** The idea explicitly rejects memory/CPU caps — the sandbox is about *what's reachable*, not *how much*. Caps are a separate problem if it ever materializes.
- **Don't chase parity between the nested engine and a host engine.** Published ports land inside the sandbox, file watchers across the overlay can be flaky, and SELinux labeling may bite once. Accepting "slightly uglier I/O, fine for dev compose" is the scope; engineering around it is a bigger project.
- **Don't harden the `gui` profile into real compositor isolation.** The Wayland socket is a hole by design. The honest guarantee is "cannot see other repos." Building a brokered compositor is out of scope.
- **Don't turn the override file into a config system.** One profile value and an explicit paths list is the whole surface. Keys-per-project, secrets management, or per-profile tuning flags are a separate pitch.
- **Don't replace git with a snapshot/checkpoint FS.** Git worktrees and resets are the undo story by design.

## No Gos

- Does not expose the host container socket to the agent in any profile.
- Does not prompt for permissions during agent execution inside the sandbox.
- Does not mount the home directory, implicitly or by default.
- Does not share agent state across projects by default (sessions persist per project via a named volume, but creds don't leak between repos).
- Does not run on macOS/Windows container runtimes or GPUs — this cycle targets rootless Podman on Linux.
- Does not provide an escape hatch to "unsandboxed mode" for edge cases; if a job truly needs the host, don't use the launcher.
