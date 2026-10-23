---
status: draft
pitched: ~
started: ~
completed: ~
audited: ~
slices: ~
---

# Single sanctioned extra socket — pitch stub

**Deferred.** Fleet-motivated and it touches the hard rule on what the sandbox can see. Do not start until the P1 items in [fleetd-integration-roadmap](../enhancements/fleetd-integration-roadmap.md) work end to end and a real supervisor needs it. The roadmap's north star does not require it.

## Problem

A supervisor may want the sandboxed agent to reach exactly one thing on the host: a single local control socket, for example to claim tasks or report status. Shotgun's guarantee is that nothing from the host is mounted beyond the repo, so there is no sanctioned way to do this, and a user who needs it has no option short of weakening the sandbox themselves.

## Appetite

TBD. Small if it stays one socket and one validation rule.

## Solution

An opt-in launch option that makes exactly one Unix socket reachable inside the sandbox, at a fixed location. Absent the option, nothing changes. Present, only that socket is visible, and only to that session. The option is generic, not named for any one supervisor.

The socket must be an actual socket, must live under a designated runtime directory, and must not be a protected path or a container engine socket. The "no host container socket" guarantee stands. The exception is documented as a deliberate, narrow one in the user-facing profile docs.

TBD: option shape, designated runtime directory, fixed in-sandbox location, interaction with the approval prompt (a widening that needs a local `[y/N]`, never a supervisor-supplied input, per the narrow-only rule).

## Rabbit Holes

- Do not accept more than one socket, or directories of sockets, or a general "extra mounts" option.
- Do not let the option name or behavior become specific to fleetd.
- Do not treat the socket as safe because the supervisor is trusted: the agent can speak to it, so what that socket allows is the supervisor's responsibility, outside this pitch.

TBD: remaining scope risks.

## No Gos

- No container engine sockets (`docker.sock`, `podman.sock`) and no `$HOME` paths.
- No way for the agent or a supervisor to turn the option on without a local approval.
- Does not implement any fleetd protocol or hold keys.

Tests to write first, as `bugs/*.md` repros: refused for engine sockets, protected paths and non-sockets; one sandbox cannot see another's socket.
