---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 75
axis: data variant
analogue: none (team norm not established)
pr: ~
commits: [67ecc3f, 45ca548]
---

# Slice 03 — Forward Codex sign-in

**Depends on:** 02-forward-claude-code-sign-in
**Parallel with:** none

**Job:** When a user runs `shotgun --agent codex <repo>`, Codex starts signed in with `/workspace` trusted, its credentials read-only and its writable home discarded at exit, observed via the summary's forward list and `agent home: /home/dev/.codex` line.

**Done when:** dry run shows `~/.codex/auth.json` bound read-only at `/home/dev/.codex/auth.json`, `config.toml` bound read-only at a side path, the tmpfs home and `CODEX_HOME`; the setup writes a session copy of the config with `/workspace` trusted; `~/.codex` is refused as a `.pi-sandbox` path.

---

## Deliverables

### Vetted list and audit — `lib/shotgun/harness.rb`

`VETTED["codex"]`: `.codex/auth.json`, `.codex/config.toml` (to `/opt/shotgun/forward/codex/config.toml`), `.codex/AGENTS.md`.

### Protected paths — `lib/shotgun/paths.rb`

`.codex` joins `PROTECTED_DIRS`.

### Agent spec — `lib/shotgun/agent.rb`

Codex home, `CODEX_HOME`, setup (copy forwarded config, append the `/workspace` trust table unless present).

### Docs — `docs/profiles.md`

Codex forward list and the config-copy behavior.

---

## Tests

- `harness_test.rb`: codex list; sessions/sqlite/log not forwarded.
- `paths_test.rb`: `~/.codex` refused.
- `agent_test.rb`: setup writes config copy plus trust; does not duplicate a present table.
- `cli_agent_test.rb`: dry run argv for codex.

---

## Deployment

Not applicable — local CLI.
