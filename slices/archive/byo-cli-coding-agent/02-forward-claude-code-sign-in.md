---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 120
axis: data variant
analogue: none (team norm not established)
pr: ~
commits: [78a86af]
---

# Slice 02 — Forward Claude Code sign-in

**Depends on:** 01-launch-an-agent-chosen-with-a-flag
**Parallel with:** none

**Job:** When a user runs `shotgun --agent claude <repo>`, Claude Code starts signed in and skips its onboarding and workspace-trust screens, with its host files read-only and its writable state discarded at exit, observed via the summary's `forwarding (read-only): ~/.claude/.credentials.json, …` and `agent home: /home/dev/.claude (writable, this session only)` lines.

**Done when:** the dry run shows the Claude forward list, `--tmpfs /home/dev/.claude:rw,exec,nosuid,nodev,mode=0700,U`, `CLAUDE_CONFIG_DIR`, the telemetry/updater/connector env; a `.pi-sandbox` path `~/.claude` or `~/.claude.json` is refused as protected; a symlinked forwarded file resolving to a protected path refuses the launch.

---

## Deliverables

### Vetted list and audit — `lib/shotgun/harness.rb`

`VETTED["claude"]`: `.claude/.credentials.json`, `.claude/settings.json`, `.claude/CLAUDE.md`, `.claude/skills`, `.claude/agents`, `.claude/commands` → `/home/dev/.claude/…`; audit comment lists what is not forwarded and why.

### Protected paths — `lib/shotgun/paths.rb`

`.claude`, `.claude.json` join `PROTECTED_DIRS`.

### Agent spec — `lib/shotgun/agent.rb`

Claude's home, env (`CLAUDE_CONFIG_DIR`, `DISABLE_AUTOUPDATER`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`, `ENABLE_CLAUDEAI_MCP_SERVERS=false`, `USE_BUILTIN_RIPGREP=0`) and setup (seed a minimal `.claude.json` if absent); `args` emits `--tmpfs` + `-e`.

### Summary — `lib/shotgun/plan.rb`

`agent home:` line.

### Docs — `docs/profiles.md`

"Agents" section: selection, Claude Code forward list, session-only home, limits (refresh, MCP sign-ins in the credentials file, host hooks).

---

## Tests

- `harness_test.rb`: claude list forwards only named files; history/projects not forwarded.
- `paths_test.rb`: `~/.claude`, `~/.claude.json` refused.
- `agent_test.rb`: claude args include tmpfs and env; setup seeds only when absent (run locally in a tmpdir).
- `plan_test.rb`/`cli_agent_test.rb`: summary lines and argv.
- `profiles_doc_test.rb`: the agents section states read-only, session-only home and the refresh limit.

---

## Deployment

Not applicable — local CLI.
