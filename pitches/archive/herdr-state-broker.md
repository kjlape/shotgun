---
status: completed
pitched: 2026-11-02
started: 2026-12-05
completed: 2026-12-05
audited: ~
slices: slices/archive/herdr-state-broker/
---

# In-band agent state for herdr — pitch

## Problem

When a Shotgun session runs inside a herdr pane, herdr can only tell what the agent is doing by reading the pane's screen. That detection works for pi, but it is guessing: a login menu, an unconfigured agent, and a failed provider call all read as "idle", and no herdr state can ever mean "this agent is waiting for the user to approve something". The user watching a fleet of panes cannot trust what the bar tells them, and a script driving a session cannot distinguish a finished run from a stuck one.

Herdr ships integrations that report agent state directly, and the herdr interface spike showed why they never work here: they live in the agent's host configuration and report to herdr's control socket, which the sandbox must never hold — whoever holds that socket can type into any pane on the machine, including the operator's own shell. So today we get only the unreliable half of herdr's visibility, and we get it for the one agent whose screen patterns were hand-verified.

## Appetite

One cycle. Scope is limited to the state-reporting path between a running sandbox session and herdr — nothing else about the sandbox's reachable world changes, and herdr itself stays optional.

## Solution

A user running a session from a herdr pane gets trustworthy agent state — working, waiting for approval, done — shown in herdr, without the agent ever being able to reach herdr or any other pane. The reports travel through a channel that carries exactly one thing: "this pane's agent is in this state". The agent inside the sandbox can announce its state; it cannot read, steer, or address any other pane, session, or workspace.

Concretely:

- When the user launches a session inside herdr, state reporting turns on by itself. Outside herdr, nothing changes and nothing extra runs.
- The agent's existing state notifications (the ones its integration would normally send to herdr) arrive in herdr tagged with the right pane, so the herdr bar shows real transitions instead of screen guesses.
- The "waiting for the user" state — approval prompts — finally shows up as a distinct state, so the user knows a pane is blocked on them rather than idle.
- Screen-based detection remains the fallback for anything that does not report, with its current known ambiguities; the reported state wins when both exist.
- A driver script can rely on the reported done state as the completion signal, closing the current gap where "idle" and "done" must both be accepted and neither is trustworthy.

Breadboard:

```
herdr bar  <-  trusted state per pane  <-  reporter (one-way, per-pane)
                                              ^
                                    agent's own state signals
                                    (from inside the sandbox)
```

The affordance the user gets: look at the bar, believe it. The affordance the agent gets: say "I'm working / I'm blocked / I'm done". Nothing else crosses.

## Rabbit Holes

- Don't expose herdr's control socket to the sandbox, even partially or read-only — that socket is the whole control surface and one method on it is all we need. The whole point of this pitch is a channel narrower than the socket.
- Don't make herdr a required dependency of Shotgun, or part of the definition of a supported agent in the bring-your-own-agent work — the spike's recommendation stands; this only upgrades the quality of state when herdr happens to be present.
- Don't chase resume/reattach integrations or any herdr feature other than state reporting — same trust boundary, separate problem.
- Don't try to detect approval prompts heuristically for agents that don't report state — unverified guessing is exactly what this pitch is replacing.
- Don't broaden the channel when the first integration wants one more message type; each addition reopens the trust question and gets its own decision.

## No Gos

- Does not give the sandboxed agent any way to send keys, read screens, or control herdr or other sessions.
- Does not widen the sandbox's view of the host: no host configuration directories, credentials, or environment beyond what reporting itself requires.
- Does not promise trustworthy state for agents that don't emit state — their panes keep today's screen-based behavior.
- Does not fix, patch, or contribute to herdr itself.
