# Network egress policy

**Priority:** P3, security hardening, **deliberately deprioritized behind getting the fleetd integration minimally working** (see [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md)). Start it after P1 works end to end against a real supervisor, or sooner if a standalone user needs it. · **Where:** `lib/shotgun/launch.rb`, `README.md` (Known Limitations)

**Scenario:** Shotgun bounds the filesystem and exec namespace, not the network. A sandboxed agent can reach anything the host network can, which matters for client confidentiality.

**Proposal:**
- Now, regardless of priority: state plainly in README Known Limitations that egress is unbounded.
- Later: an optional egress policy, deny by default with an allowlist for the model API and package registries, or at minimum a documented network mode.

**Tests:** to be set once the mechanism is chosen; at minimum a launch under the policy cannot reach a non-allowlisted host.

**Open questions:** mechanism and default (podman network modes, a proxy, firewall rules in the netns). Nested compose complicates any per-container policy.
