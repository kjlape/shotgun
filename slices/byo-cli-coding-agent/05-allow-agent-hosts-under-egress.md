---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 50
axis: business rule
analogue: none (team norm not established)
pr: ~
commits: [8efbfe3]
---

# Slice 05 — Allow agent hosts under egress

**Depends on:** 01-launch-an-agent-chosen-with-a-flag
**Parallel with:** none

**Job:** When the egress allowlist is on and the user picked Claude Code or Codex, the agent's model and sign-in hosts pass the proxy even with `defaults = false`, observed via `egress allow (codex): api.openai.com, chatgpt.com, auth.openai.com`.

**Done when:** `Policy#hosts` includes the agent's hosts; they are never grants; the summary lists them; the proxy argv's allow list includes them.

---

## Deliverables

### Egress — `lib/shotgun/egress.rb`

`Policy#agent_hosts` (+ name), included in `hosts`, summary line.

### Plan — `lib/shotgun/plan.rb`

Pass the agent to `Egress.resolve`.

### Agent spec — `lib/shotgun/agent.rb`

`hosts` per agent: claude `api.anthropic.com platform.claude.com`; codex `api.openai.com chatgpt.com auth.openai.com`; pi none.

### Docs — `docs/profiles.md`

Network egress section: agent hosts.

---

## Tests

- `egress_test.rb`: hosts with agent, with `defaults = false`, grants unaffected.
- `cli_egress_test.rb`: dry run line.

---

## Deployment

Not applicable — local CLI.
