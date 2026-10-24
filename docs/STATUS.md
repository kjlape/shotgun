# Status

**Last updated:** 2026-10-23

---

## What is Shotgun?

Shotgun is a Ruby CLI launcher that runs a coding agent inside a rootless Podman sandbox whose only writable host path is the repo. It detects a capability profile (`repo`, `compose`, `gui`, `gui-compose`) from repo files and builds the `podman run` argv.

See [ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full pipeline.

---

## Completed cycles (Shape Up)

| Pitch | Status | Link |
|---|---|---|
| [sandbox launcher](pitches/archive/shotgun-sandbox-launcher.md) | ✅ completed | [slices/archive/shotgun-sandbox-launcher/](slices/archive/shotgun-sandbox-launcher/) |
| [agent git commits](pitches/archive/agent-git-commits.md) | ✅ completed | [slices/archive/agent-git-commits/](slices/archive/agent-git-commits/) |
| [deliver uncommitted changes warning](pitches/archive/deliver-uncommitted-changes-warning.md) | ✅ completed 2026-10 | [slices/archive/deliver-uncommitted-changes-warning/](slices/archive/deliver-uncommitted-changes-warning/) |
| [sandbox image config](pitches/archive/sandbox-image-config.md) | ✅ completed 2026-10-14 | [slices/archive/sandbox-image-config/](slices/archive/sandbox-image-config/) |
| [herdr interface spike](pitches/archive/herdr-interface-spike.md) | ✅ completed 2026-10-23 (spike only, nothing shipped) | [slices/archive/herdr-interface-spike/](slices/archive/herdr-interface-spike/) |

The herdr spike's output is in `spikes/herdr-interface/`; its report is [spikes/herdr-interface/report.md](spikes/herdr-interface/report.md).

### What's shipped from these cycles

- 4 auto-detected profiles (`repo`, `compose`, `gui`, `gui-compose`)
- Per-repo `.pi-sandbox` config (profile pin, path whitelist)
- One-time approvals for capabilities beyond detection
- `shotgun detect`, `shotgun run`, `shotgun deliver` CLI commands
- Nested Podman in compose mode (no host socket)
- `shotgun deliver` holds back sessions with uncommitted changes or that can't be inspected while clean sessions deliver (exit 2 whenever anything is held back)
- `.pi-sandbox` `image` key: run a named image instead of the default (pulled if missing, shown in the pre-launch summary)
- `.pi-sandbox` `containerfile` key: build a per-repo image from a repo Containerfile, behind a per-repo approval that re-prompts (with a changed-instructions diff) when the file changes
- `image` and `containerfile` are mutually exclusive; omitting both keeps the default image
- `shotgun scaffold`: writes a commented, buildable starting Containerfile and sets the `containerfile` key
- Known limit: the image-contract check on built images is text-only (recipe), not a post-build uid/gid or entrypoint check

---

## In-progress cycle

- `cycle/concurrent-sessions` (enhancement [concurrent-sessions-on-one-repo](enhancements/concurrent-sessions-on-one-repo.md)): Builder branch `cycle/concurrent-sessions-verify-and-fix` is built and verified, awaiting merge into the cycle branch and human review. It makes `deliver` land each session independently, so one conflicting branch no longer blocks the rest, and adds N=4 concurrency tests. Dirty-session batch blocking is unchanged (deliberate).
- [recoverable-session-delivery](pitches/recoverable-session-delivery.md): in progress since 2026-10-23, 3 slices in [slices/recoverable-session-delivery/](slices/recoverable-session-delivery/) (hold back dirty sessions per session, safe peek hint, clean warning wording). Builds on the concurrent-sessions cycle landing first.

---

## Open bugs (tracked in `bugs/`)

None open. Fixed bugs are in `bugs/archive/`.

---

## Pitched (`pitches/`, awaiting stress test and betting)

None awaiting betting (recoverable-session-delivery moved to in progress).

---

## Draft pitches (`pitches/`)

- [byo-cli-coding-agent](pitches/byo-cli-coding-agent.md): bring your own CLI coding agent (stub)
- [extra-socket-mount](pitches/extra-socket-mount.md): single sanctioned extra socket (stub, deferred until the fleetd P1 items work)
- [recover-other-session-branches](pitches/recover-other-session-branches.md): recover work left on other session branches (builds on the previous pitch)

---

## Open enhancements (tracked in `enhancements/`)

- [fleetd-integration-roadmap](enhancements/fleetd-integration-roadmap.md): index, premise and priority order for the optional fleetd integration
- [concurrent-sessions-on-one-repo](enhancements/concurrent-sessions-on-one-repo.md): P1, verify and fix several sessions on one repo (built on `cycle/concurrent-sessions`, awaiting merge)
- [session-id-collision-resistance](enhancements/session-id-collision-resistance.md): P1, same-second launches can collide on session id (about 1 in 10,000 for four)
- [headless-launch-mode](enhancements/headless-launch-mode.md): P1, abort with a distinct exit code instead of prompting
- [machine-readable-session-lifecycle](enhancements/machine-readable-session-lifecycle.md): P1, JSON launch output, session list/stop, stable exit codes
- [session-volume-cleanup](enhancements/session-volume-cleanup.md): P2, prune ended sessions' volumes
- [network-egress-policy](enhancements/network-egress-policy.md): P3, optional egress policy
- [resource-limits](enhancements/resource-limits.md): P3, per-launch CPU/memory/pids/disk caps
- [unattended-profile-restriction](enhancements/unattended-profile-restriction.md): P3, caller can forbid profiles in unattended launches

---

## Toolchain

- **Ruby version:** ≥ 3.2 required
- **Runtime deps:** `toml-rb`
- **Test deps:** `minitest`, `rake`

---

## Quick links

- **Architecture:** [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- **Workflow:** [docs/WORKFLOW.md](docs/WORKFLOW.md)
- **Profiles:** [docs/profiles.md](docs/profiles.md)
- **AGENTS:** [AGENTS.md](AGENTS.md)
- **Rationale:** [idea.md](idea.md)
