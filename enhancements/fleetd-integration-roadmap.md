# Optional fleetd integration: roadmap

**Source:** design review of fleetd/Dibs against Shotgun, 2026-10-01; split and prioritized 2026-10-23.
**Companion doc:** `fleetd-context-shotgun-integration.md` (lives in the fleetd repo, not here).

This is the index for a set of enhancements. Each item has its own file; this file holds the premise, the north star, the priority order, and the rules that outlive any single item.

## Premise: independent tools, optional enhancement

Shotgun and fleetd (the Agent Fleet P2P control plane, with Dibs as its task-claim client) are separate products. Each works fully without the other.

- Shotgun's standalone behavior and guarantees do not change. A person running `shotgun path/to/repo` gets exactly what the README promises today.
- fleetd is one possible supervisor that can launch Shotgun sandboxes. Shotgun does not speak the fleetd protocol, hold keys, or know fleetd exists. Anything fleet-related is off by default and generic (any supervisor).
- Design rule for every item: it must be useful or harmless with no fleetd.

## North star

**A supervisor can launch several Shotgun sandboxes unattended, tell them apart, stop them, and have their work reach a human through `deliver`, with Shotgun's existing guarantees unchanged.**

Every item is ranked by how directly it moves a supervisor toward that sentence working end to end. Work that makes the integration safer or tidier, but isn't needed for it to work at all, ranks behind the work that gets it working.

## Priority order

| Tier | Item | File | Why it sits here |
|---|---|---|---|
| **P1: gets it working** | Headless launch mode (E1) | `archive/headless-launch-mode.md` (done) | Without it an unattended launch hangs on a prompt or defaults to yes. |
| **P1** | Machine-readable session lifecycle (E2) | `archive/machine-readable-session-lifecycle.md` (done 2026-12-05) | A supervisor can't tell sessions apart, stop one or read a result without it. |
| **P1** | Concurrent sessions on one repo (E6) | `archive/concurrent-sessions-on-one-repo.md` (done) | "Several sandboxes" is the point. Mostly verification. |
| **P2: keeps it running** | Session volume cleanup (E5) | done: [archive/session-volume-cleanup.md](archive/session-volume-cleanup.md) (`shotgun clean`, `deliver --clean`) | Parallel use makes the existing leak (README limitation 6) grow. Not blocking. |
| **P3: hardening, deprioritized** | Resource limits (E3) | done: [archive/resource-limits.md](archive/resource-limits.md) (on by default; `--memory`/`--cpus`/`--pids-limit`) | Protects the host from a runaway agent. The integration works without it. |
| **P3: hardening, deprioritized** | Unattended profile restriction (E7) | done: [archive/unattended-profile-restriction.md](archive/unattended-profile-restriction.md) (`--allow-profiles`) | Narrows what unattended launches can reach. |
| **P3: hardening, deprioritized** | Network egress policy (E4) | built: [archive/network-egress-policy.md](archive/network-egress-policy.md) | Security hardening. Do it after the integration minimally works. |
| **Deferred** | Single sanctioned extra socket (E8) | `pitches/extra-socket-mount.md` (stub) | Fleet-motivated, touches the hard rule, wait for a concrete fleetd need. |

**Security hardening is deliberately behind the minimal integration.** Egress policy, resource caps and profile restriction are valuable, and the egress gap is real today. They don't change whether a supervisor can drive Shotgun, and an unhardened but working integration surfaces what hardening is actually needed. P3 items start only once P1 works end to end against a real supervisor, or earlier if a standalone user asks for them. Until E4 ships, README Known Limitations should say plainly that network egress is unbounded.

Within a tier, order is as listed. P1 items are independent of each other except that E2's session id is useful for E6's tests.

## Rules that hold with or without a supervisor

Record these in `docs/ARCHITECTURE.md` when the first P1 item ships.

- **Narrow-only remote control.** Anything a supervisor can ask of a running sandbox only reduces capability: stop, kill, drop to a less capable profile. No supported input adds paths, pins a more capable profile, or turns off approvals. Widening stays a local `[y/N]` on the host. (Git mode was listed here as widening until 2026-12-05; it makes the checkout read-only and puts the agent in a private clone, so the host's `--git` now asks for it without approval, and `--profile` pins a profile no wider than the detected one.)
- **`.pi-sandbox` stays request-only.** The agent can edit it; it can never grant.
- **`deliver` stays human-initiated.** No headless variant that lands work on the host repo without a person.
- **Forwarded agent config.** Anything a supervisor ships through the read-only config forward (hooks, extensions, skills) is not agent-editable but is still advisory, since it runs inside the jail. Never forward credentials or host sockets this way.

## Bug-first repros

Write these as `bugs/*.md` before implementing the item they guard. They are tagged with the tier of the item they belong to.

1. **No path to supervisor state** (P1, with E1). A launched sandbox cannot reach a supervisor's config dir, key store or control sockets. Verify with a stand-in directory; applies to any supervisor, including `~/.config/fleetd`.
2. **Headless abort** (P1, E1). Dedicated exit code; `--yolo` unreachable.
3. **No widening path** (P1, E1/E2). No supported unattended input widens the sandbox.
4. **Resource caps hold** (P3, E3).
5. **Socket-option abuse refused** and **cross-session socket isolation** (deferred, E8).

## Documentation changes (as items ship)

- `docs/profiles.md`: headless guarantees (E1); the extra-socket exception (E8, if built).
- `lib/shotgun/harness.rb`: audit comments for any forwarded supervisor scripts and the socket mount.
- README Known Limitations: egress unbounded (state now); volume cleanup (E5); unattended-use caveats.
- `docs/ARCHITECTURE.md`: the rules above.

## Open decisions

| Decision | Blocks | Notes |
|---|---|---|
| Who mints session ids | E2 | Caller-settable preferred |
| Whether `compose` is allowed in unattended launches by default | E7 | Larger attack surface (nested podman plus fuse) |
| Egress mechanism and default | E4 | Matters for client confidentiality |
| Per-session resource defaults | E3 | Depends on host sizing |
| Generic extra-socket option vs a more specific one | E8 | Prefer narrow and single-purpose |

## Out of scope

- Shotgun does not implement any fleetd protocol or hold keys.
- No GUI profiles for unattended agents.
- Shotgun cannot protect against a podman or kernel escape; any supervisor inherits that risk.
