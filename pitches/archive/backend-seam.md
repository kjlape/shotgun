---
status: completed
pitched: 2026-12-05
started: 2026-12-05
completed: 2026-12-05
audited: ~
slices: slices/archive/backend-seam/
---

# Sandbox backend seam — pitch

## Problem

Shotgun only runs on rootless Podman on Linux. That was the right first choice, but now it limits us in two ways.

**On Linux there's no lighter option.** Some repos don't need an image at all. They want "my workstation's tools, with this repo as the only writable path". Bubblewrap does that with no image to build or pull and almost no startup time. The bubblewrap spike (`spikes/bubblewrap-backend/`) asks whether it can keep Shotgun's guarantees. Even if the answer is yes, nothing in Shotgun can use it.

**Off Linux there's nothing.** A teammate on macOS can't run Shotgun (roadmap item D12). A BSD host would want jails. Each of these needs its own way to build the sandbox, and today there's nowhere to plug one in.

Adding any second backend runs into Podman assumptions all over Shotgun. Podman isn't only how the agent starts. It's also how Shotgun stops and kills a session, lists running sessions, keeps a git-mode workspace, delivers and cleans it up, builds and checks images, and enforces the egress allowlist. If a second backend is bolted on next to all of that, every change from then on has to be made twice. Worse, the two copies can drift apart on security. Nobody would notice until a backend quietly keeps a weaker promise than the docs make.

There's also no way to *say* what a backend promises. `docs/profiles.md` describes Podman's guarantees as if they were Shotgun's. A backend that can't keep one of them, such as UID remapping, the egress allowlist or a nested engine for compose, has nowhere to say so and no rule that stops it from launching anyway.

The job: make Podman one backend among possible others. Each backend states what it guarantees, and Shotgun refuses a launch a backend can't keep. Today's behaviour must not change at all, so that bubblewrap, and later macOS and BSD backends, become their own pitches and not rewrites.

## Appetite

One cycle. Scope: move today's Podman sandbox behind a backend boundary with no behaviour change, choose the backend on the host, record it on every session, and publish each backend's guarantees. No second backend ships.

This cycle adds no new sandbox type, so its value is entirely in what comes next. It should be bet together with the bubblewrap spike's findings, and ideally after them. The spike is the cheapest check that the boundary is drawn in the right place.

## Solution

### Nothing changes for today's users

Every launch, stop, kill, deliver, clean and dry run behaves exactly as it does now. The Podman commands Shotgun runs are byte-for-byte the same. The only visible additions are one summary line and a backend name on records and events:

```
$ shotgun ~/dev/client-rails
→ detected profile: repo
  backend: podman (rootless)
  read-write: ~/dev/client-rails → /workspace
  …
```

### The backend is the host's choice

```
$ shotgun --backend podman ~/dev/client-rails
```

`--backend` is a host-side flag, like `--egress` and `--allow-profiles`. Podman is the default, and this cycle it's the only value accepted:

```
$ shotgun --backend bwrap ~/dev/client-rails
shotgun: unknown backend "bwrap" (available: podman)
```

The repo can't choose its backend. `.pi-sandbox` is agent-writable, and switching to a backend with fewer guarantees is a security decision. When a repo-side request comes later, it's a request that goes through approval like any other grant. It is never a setting the repo can turn on by itself.

If the chosen backend isn't usable on this host, the launch fails before any prompt, build or record, with a concrete reason:

```
$ shotgun ~/dev/client-rails
shotgun: backend podman is not available: podman is not installed
```

### Every backend states its guarantees, and Shotgun refuses what a backend can't keep

Each backend declares which of Shotgun's guarantees it keeps: repo-only write access, read-only host repo in git mode, secret masking, the egress allowlist, resource limits, UID remapping, the sandbox image contract, the nested engine for compose, the GUI socket, no host environment (the sandbox starts from an empty environment plus what Shotgun sets), process, network and keyring isolation (no reach into the host's network namespace, kernel keyring or processes), and signing key delivery (the agent's signing key arrives only as a transient read-only copy, never as a host path). The last three are guarantees Podman keeps without saying so; the bubblewrap spike showed a backend can silently miss them (`spikes/bubblewrap-backend/findings.md`). Before anything launches, Shotgun checks that the resolved profile and settings only need guarantees the backend keeps. Otherwise it refuses with exit 2 and names the missing guarantee:

```
shotgun: profile compose needs a nested container engine, which backend bwrap does not provide
```

It never falls back to something weaker in silence. Podman keeps every guarantee, so this cycle nobody sees a refusal. The rule exists before the first backend that needs it.

`shotgun backends` lists what this host has:

```
$ shotgun backends
podman   available   rootless 5.4
  keeps: repo-only writes, read-only host repo (git mode), secret masking,
         egress allowlist, resource limits, uid remap, image contract,
         nested engine (compose), gui socket, no host env,
         process/network/keyring isolation, signing key delivery
```

`docs/profiles.md` restates its guarantees per backend, with one column now (Podman). Adding a backend means filling in its column honestly.

### Sessions remember their backend

Every session record, the `launch` event and `shotgun sessions` name the backend:

```
$ shotgun sessions
ID          STATE      PROFILE  BACKEND  REPO
a1b2c3d4    running    repo     podman   ~/dev/client-rails
```

`stop`, `kill`, `deliver` and `clean` act on a session through the backend it was started with, never the current default. Records from before this cycle have no backend field, and Shotgun reads them as Podman.

### Supervisors can restrict backends

`--allow-backends <name,…>` works like `--allow-profiles`. It's host-side, works headless, and repeats intersect. A launch on a backend outside the set is refused with exit 2 before any prompt. The `exit` event carries `refusal: "backend_not_allowed"`. A workflow runner can then require Podman for unattended work once weaker backends exist.

## Rabbit Holes

- **Drawing the boundary in Podman's terms.** User-namespace flags, SELinux labels, named volumes and argv order are how Podman keeps a guarantee, not the guarantee itself. If the boundary speaks Podman, bubblewrap will have to pretend to be Podman. Draw it in terms of guarantees: this path is writable, that one is read-only, this secret is covered, egress is limited to the allowlist. Check it against every Podman-specific step the bubblewrap spike lists. If the spike hasn't run yet, it should run first.
- **Designing for macOS and BSD now.** Nobody can test those backends yet, so a boundary shaped for them would be guesswork. Two real backends (Podman now, bubblewrap next) are the test. Reshape when a third one actually arrives.
- **A lowest-common-denominator boundary.** It's tempting to make the egress allowlist, limits or masking "optional" so a weaker backend fits. Don't. A guarantee a backend can't keep becomes a refusal, never a quiet downgrade.
- **Making git-mode workspace storage generic.** Bubblewrap will want git worktrees where Podman uses volumes, and delivery and cleanup read the workspace through Podman today. This cycle, delivery and cleanup talk to "the session's workspace" through the backend, but only Podman's volume version exists. Building the worktree version belongs to the bubblewrap pitch.
- **Making images generic.** Bubblewrap has no images. Don't invent a neutral "image" concept. The image contract and building from a recipe are guarantees Podman keeps and others may not.
- **Rewriting the tests along with the code.** The existing tests pin exact Podman commands, and that's what proves nothing changed. Keep them as the gate. Moving them is fine, but changing what they assert is not.

## No Gos

- No second backend: no bubblewrap, Docker, macOS or BSD launches this cycle.
- No Docker backend in any later cycle until a use case appears that Podman can't serve. Podman runs everywhere Docker does.
- No backend choice from `.pi-sandbox`, not even an approval-gated one.
- No host config file for a default backend: the choice is the flag or Podman.
- No change to any existing guarantee, profile, flag or exit code, and no change to the commands Shotgun runs against Podman.
- Does not migrate or rewrite existing session records.
