The invariant you actually want is small: **the agent’s process tree can read/write a whitelist of paths, and it cannot exec on the host namespace.** Everything else is a profile. One sandbox that also speaks Docker *and* Wayland *and* a TUI will either leak the host or fight you.

The trap: **a Docker/Podman socket is not “a tool.” It is a second kernel API.**  
`docker run -v /:/host` from inside a “repo-only” jail deletes the whitelist. Same for compose `volumes: - /home:/oops`. If the agent can talk to an engine that can bind-mount host paths, you do not have an external-file whitelist.

That is why the productive design is **nested compute**, not a socket on the host.

## The model

Keep **one launcher**. Pi (or its tools) always runs in a rootless Podman container whose **only RW host path is the repo** (plus an optional named volume for `~/.pi`). No `--memory` / `--cpus`. No permission prompts; the jail is the policy.

Then pick a **capability profile** per project. Detect it from files, override with a one-liner in the repo.

| Profile | When | Extra mounts / devices | Docker? | GUI? |
|---|---|---|---|---|
| `repo` | vanilla Rails, plain Node, tests, most CLI | `$PWD → /workspace` | no | no |
| `compose` | compose-only or polyglot with some services in compose | same + fuse + nested Podman | **yes, nested** | no |
| `gui` | native GUI | `repo` + Wayland (or X11) sockets | no | yes |
| `gui-compose` | rare; GUI client + compose deps | both of the above | nested | yes |

`tui` is not a profile. Any of the above with `-it` and a real PTY is enough.

## Why nested Podman for compose / polyglot

Parent container sees:

- `/workspace` = this repo only  
- maybe `/var/run/nested-podman.sock` **inside** the parent  
- not `$HOME`, not sibling repos, not `/var/run/docker.sock` on the host

Child compose stack can only bind-mount paths that exist in the parent.  
`-v /workspace/app:/app` works.  
`-v /home/you/.ssh:/root/.ssh` does not, because that path is not there.

That is the whitelist surviving `docker compose`. Host Docker stays unused. You can still `compose up`, `logs`, `exec`, rebuild, without babysitting.

Polyglot is the same profile: Rails/Express stay processes in the parent (full CPU/RAM), Redis/Postgres/mailcatcher/whatever live in nested compose. The agent’s `docker` binary talks to the nested engine, not the host.

If a stack is **already running on the host** and you only need to hit ports, use `repo` and `host.containers.internal`. Do not hand over the host socket just to tail logs.

## What each profile looks like

**`repo`** (Rails with no compose):

```bash
podman run --rm -it \
  --userns=keep-id \
  -v "$PWD:/workspace:Z" \
  -v pi-agent:/home/dev/.pi \
  -w /workspace \
  pi-dev
```

Bundle, rails, rspec, node, go test — all host-speed, no VM cap. They cannot `cat ~/.ssh/id_ed25519`.

**`compose`** (add nested engine, still no host socket):

```bash
podman run --rm -it \
  --userns=keep-id \
  --device /dev/fuse \
  --security-opt seccomp=unconfined \
  -v "$PWD:/workspace:Z" \
  -v pi-agent:/home/dev/.pi \
  -w /workspace \
  pi-dev-compose
```

Image has Podman (or Docker) **inside**. Storage is overlay/vfs **inside the parent**. Slightly uglier I/O than host Docker; usually fine for dev compose. Avoid `--privileged` if rootless+fuse works on your box; use it only if nested engine will not start.

**`gui`** (Hyprland/Wayland):

Same as `repo`, plus:

```bash
  -e WAYLAND_DISPLAY -e XDG_RUNTIME_DIR=/run/user/host \
  -v "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY:/run/user/host/$WAYLAND_DISPLAY" \
  -v /tmp/.X11-unix:/tmp/.X11-unix:ro   # only if you still need Xwayland
```

TUI CLIs do not need this. A `gum`/`ratatui`/`ncurses` app is just a PTY.

Running the GUI **and** compose together is `gui-compose`. That is the heavy profile; do not make it the default.

## Productivity rules so you do not babysit

1. **Approvals off inside the jail.** `--dangerously-skip-permissions` / Codex yolo / Pi unrestricted tools. If you still click “allow,” the sandbox failed.
2. **Whitelist is mounts, not prompts.** Add paths explicitly: `~/.bundle`, project `.env` if you accept that risk, a shared `tmp/`. Never mount `$HOME`.
3. **Agent state in a named volume**, not host `~/.pi`, so sessions persist without leaking creds across projects unless you want that.
4. **Git is the undo button.** Worktree or dirty-tree + `git reset` beats a cleverer FS.
5. **Detect, don’t ask.**  
   `compose.y*ml` or `Dockerfile` → `compose`  
   `*.desktop` / `Cargo.toml`+winit/gtk/qt / `*.xcodeproj` → `gui`  
   else `repo`.  
   Override with `./.pi-sandbox` in the repo (`profile=compose`) so a client project remembers.
6. **Do not proxy the host Docker API** unless you write a wrapper that rejects bind mounts outside `/workspace`. A socket proxy that still allows `Volume` create + bind is an escape.

## What not to do

- Gondolin / QEMU for this set of jobs — you already felt the RAM/CPU box, and compose/GUI are worse there.
- Host `docker.sock` “just for this client” — that is unfettered host access with extra steps.
- One mega-image with Docker + GPU + systemd + your whole home so every project “just works.” That is no sandbox.
- Landlock-only on the host while leaving raw `docker` on PATH — Docker bypasses Landlock.

## Honest limits

Nested compose is not identical to host Docker: published ports bind inside the parent unless you publish them out; file watchers across overlay can be flaky; SELinux `:Z` will bite once on Fedora/RHEL-alikes. For a consultant workflow that is cheaper than either babysitting or giving the agent the host.

Native GUI isolation is the weakest profile on purpose: a Wayland socket is a hole by design (input, clipboard, surfaces). Treat `gui` as “cannot see other repos,” not “cannot pester the compositor.”

If you want a single next step: a `pi-box` script with those four profiles and repo detection. Vanilla Rails and TUI CLIs fall out for free; compose/polyglot are the nested-engine profile; GUI is an extra socket. That matches “jump on a client repo and not watch it” without pretending Docker on the host is still a whitelist.
