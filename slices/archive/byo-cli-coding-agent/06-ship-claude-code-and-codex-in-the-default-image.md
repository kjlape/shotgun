---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 30
axis: workflow step
analogue: none (team norm not established)
pr: ~
commits: [5309e87, eb106c4]
---

# Slice 06 — Ship Claude Code and Codex in the default image

**Depends on:** 02-forward-claude-code-sign-in, 03-forward-codex-sign-in
**Parallel with:** none

**Job:** When a user builds the default image, `claude` and `codex` run in the sandbox with their credentials read-only and nothing else of their host config visible, observed via the integration tests and `shotgun --agent claude <repo> -- claude --version`.

**Done when:** `SHOTGUN_INTEGRATION=1` tests pass: both binaries print versions in the sandbox; forwarded credentials appear at the expected path read-only; writing to them fails; an unlisted host file (history, sessions) is absent; the agent home is writable; the wrapper's missing-binary message is shown for an image without the agent.

---

## Deliverables

### Image — `container/Containerfile`

`libgcc libstdc++ bubblewrap`; pinned `@anthropic-ai/claude-code` and `@openai/codex` (claude's `install.cjs` run explicitly under `--ignore-scripts`).

### Docs — `README.md`, `docs/ARCHITECTURE.md`, `docs/profiles.md`, `enhancements/unattended-app-readiness-roadmap.md`, `docs/STATUS.md`

Agent selection, custom-image install lines, D1 row closed, status.

---

## Tests

- `test/shotgun/agent_integration_test.rb`: the checks in Done when, against a fake `$HOME`.

---

## Deployment

- **Order / rollout:** rebuild `localhost/shotgun-agent:latest` from `container/`.
- **Data:** none.
- **Rollback:** rebuild from the previous `container/`.
- **Post-deploy verification:** `shotgun --agent codex <repo> -- codex --version` → `codex-cli 0.174.0`.
