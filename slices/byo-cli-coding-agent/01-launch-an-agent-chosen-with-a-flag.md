---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 150
axis: none
analogue: none (team norm not established)
pr: ~
commits: [96d065b]
---

# Slice 01 — Launch an agent chosen with a flag

**Depends on:** none
**Parallel with:** none

**Job:** When a user or supervisor passes `--agent claude` (or `codex`), the sandbox runs that agent's command instead of pi, observed via the dry run's `agent: claude (--agent)` summary line and the argv.

**Done when:** `SHOTGUN_NO_LAUNCH=1 exe/shotgun --agent claude <repo>` prints `agent: claude (--agent)` and a `would run` argv that ends in the in-sandbox wrapper followed by `claude`; `--agent bogus` exits 2 naming the known agents; a launch without `--agent` produces byte-identical argv to before; pi's forward list is used only for pi.

---

## Deliverables

### Agent table — `lib/shotgun/agent.rb`

Functional core: `Agent::Spec` (name, command, binary, home, env, hosts, setup), `BUILTIN` for pi/claude/codex, `fetch(name)` (raises with the known names), `command(spec, args)` (default command when args are empty; for non-pi agents wraps it in `sh -c` that fails with exit 127 and a clear message when the binary is missing, runs the setup, then `exec "$@"`), and `args(spec)` (podman flags; empty for pi).

### CLI flag — `exe/shotgun`

`--agent <name>` (and `--agent=<name>`) in `take_flags`, passed to `Plan.for`; usage/help line.

### Plan — `lib/shotgun/plan.rb`

Resolves the agent, forwards `Harness.forwarding(agent.name)`, builds the command through `Agent.command` (git mode's setup wraps that), passes the agent to `RepoLaunch`, adds the `agent:` summary line when not pi.

### Launch — `lib/shotgun/launch.rb`

`RepoLaunch#agent`; `Agent.args` go into the base argv before `-w`, so every profile carries them.

### Session — `lib/shotgun/session.rb`

`setup_command` no longer defaults to `Harness::AGENT`; the caller always passes the command (pi's empty command stays the image CMD outside git mode, `["pi"]` in git mode as today).

---

## Tests

- `test/shotgun/agent_test.rb`: fetch known/unknown; pi command passthrough; claude default and explicit commands wrapped; wrapper refuses a missing binary (run the script with `sh` locally against a PATH without it).
- `test/shotgun/plan_test.rb`: agent line and argv for claude; pi argv unchanged; pi forwarding absent for claude.
- `test/shotgun/cli_agent_test.rb`: dry run with `--agent claude`; `--agent bogus` exits 2; `--agent` without a value exits 2.

---

## Deployment

Not applicable — local CLI; default behavior unchanged.
