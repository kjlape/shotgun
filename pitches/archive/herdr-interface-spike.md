---
status: completed
pitched: 2026-10-22
started: 2026-10-22
completed: 2026-10-23
audited: ~
slices: slices/archive/herdr-interface-spike/
---

# Herdr as the interface layer — spike

## Problem

Shotgun's story for running several sandboxed agents side by side depends on pi: its fleet view, its way of launching and watching sub-agents, and its model roster. A user who prefers another agent harness gets none of that, and the maintainers cannot move their own build workflow off pi without losing visibility into what each agent is doing.

Herdr is a terminal workspace manager that shows many agents at once, with per-agent state, detach and reattach, notifications, and a scriptable control surface. It might supply the "see and drive many agents" half of the problem for any harness. Nobody knows yet whether it still works when the agent is a sandboxed container process rather than a bare host process, and committing to it without checking risks building the bring-your-own-agent work on the wrong foundation.

## Appetite

Spike: a few hours to one day. The output is a written verdict with evidence, not a shipped feature. Scope is limited to observing how herdr behaves around a sandboxed session. No changes to what the sandbox can reach.

## Solution

Run real Shotgun sessions inside herdr and answer a fixed list of questions, so that the follow-on decisions (the bring-your-own-agent pitch and a replacement for the current build team setup) rest on evidence.

The user-visible question for each is: "If I start this from a herdr pane, can I trust what herdr shows me and tells me?"

Questions to answer:

1. **Recognition.** When a session is launched from a herdr pane with a non-pi agent, does herdr identify the agent and show a correct state (working, idle, blocked, done)? What changes if Shotgun hints which agent is running, and what happens with no hint?
2. **Driving.** Can a script start a sandboxed session in a new herdr pane, hand it a prompt, wait for it to finish, and read back what happened? Where does it fall short of what the current pi-based fleet view provides?
3. **Reliability of state.** Does "idle" or "done" ever show while the agent is still working, or "idle" while it is waiting on an approval? How often, across at least two different agents?
4. **Session life.** What survives detaching, reattaching, and a herdr restart for a sandboxed session? What does not?
5. **Host-side extras.** Herdr can install integrations into the agent's own configuration for resume and state reporting. Do those reach the agent inside the sandbox at all, and would making them work require the sandbox to see more of the host than it does today?
6. **Footprint.** What does herdr phone home for, what can be turned off, and what does a user have to install?

Output is a short findings document with a recommendation: adopt herdr as the optional interface layer, adopt it for the build workflow only, or drop it. Each answer is backed by the exact commands used and what was observed, so someone else can repeat it.

```
$ herdr   (pane 1)  ->  shotgun repo -- <agent>
        sidebar:  <agent>   working -> idle -> done
$ (pane 2, script)  ->  start session, send prompt, wait, read result
        verdict per question: works / works with caveats / does not work
```

## Rabbit Holes

- Don't turn the spike into the bring-your-own-agent feature. Choosing how agents are described, how their config and credentials are forwarded, or what the state directory looks like is the other pitch's job.
- Don't try to rebuild pi's sub-agent dispatch, steering or model routing on top of herdr. The spike only records what herdr does and doesn't offer there.
- Don't chase making herdr's host-side integrations work inside the sandbox by loosening what the sandbox can see. If an integration can't work without that, record it as a finding.
- Don't evaluate every agent herdr supports. Two agents besides pi is enough to tell whether detection generalizes.
- Don't reverse-engineer herdr's internal protocol. Use only what its documentation presents as the supported control surface, and note anything undocumented that you had to rely on.
- Don't fix herdr bugs or contribute upstream during the spike. Note them.

## No Gos

- Does not change what the sandbox can see or reach.
- Does not make herdr a required dependency of Shotgun.
- Does not remove or alter anything that depends on pi today.
- Does not give the sandboxed agent any way to control herdr or other sessions.
- Does not ship user-facing commands, flags or documentation changes. Findings only.
- Does not decide the replacement for the current build team workflow. It informs that decision.
