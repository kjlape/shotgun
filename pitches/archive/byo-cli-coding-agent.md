---
status: completed
pitched: 2026-12-05
started: 2026-12-05
completed: 2026-12-05
audited: ~
slices: slices/archive/byo-cli-coding-agent/
---

# Bring your own CLI coding agent

## Problem

Shotgun's sandbox, approvals, secret masking, egress allowlist and git-mode
delivery are useful to anyone running a coding agent, but today they only
really work for pi. The default image installs pi and nothing else, and only
pi's configuration and credentials reach the sandbox. A team whose work runs
on Claude Code or Codex (the app readiness review found exactly that: its
workflows start Claude Code or Codex in a per-run worktree) can run
`shotgun <repo> claude` only on an image they built themselves, and then the
agent starts signed out, walks through its first-run screens on every launch,
and under `--egress` cannot reach its own sign-in hosts.

The tempting workarounds are the dangerous ones: whitelisting `~/.claude` or
`~/.codex` read/write through `.pi-sandbox` hands the agent its whole
history, every project transcript and the ability to rewrite its own host
configuration; pasting an API key into the environment puts it in process
listings and logs. A supervisor running unattended has no way to pick an
agent at all.

## Appetite

One cycle (up to seven slices). Scope: pi plus two built-in integrations,
Claude Code and Codex, selected per launch; credentials enter only as
read-only file forwards, as pi's do today. No plugin system, no credential
proxy, no new profile.

## Solution

### Choosing an agent

Pi stays the default and behaves exactly as today. Two more agents are built
in, `claude` (Claude Code) and `codex` (Codex), and any user may pick one.

From the host, per launch, attended or not:

```sh
shotgun --agent claude <repo>                     # interactive Claude Code
shotgun --headless --agent claude <repo> -- claude -p "fix the failing spec" \
        --permission-mode acceptEdits
shotgun --agent codex <repo> -- codex exec --sandbox workspace-write "…"
shotgun run --agent codex <repo>
```

Or committed in the repo:

```toml
# .pi-sandbox
agent = "claude"
```

The flag wins over the repo. Because `.pi-sandbox` is agent-editable and
choosing an agent forwards that agent's credentials, a repo asking for an
agent is a request like a `~/...` path: asked `[y/N]` once, never approved by
a headless launch. The flag is the host's own choice and needs no approval,
so a supervisor selects an agent headlessly with `--agent`.

With no command after the repo, the sandbox runs the agent itself; with a
command, that command runs exactly as given, with the chosen agent's
configuration in place (so `shotgun --agent claude <repo> sh` is a shell in
which `claude` is signed in). Git mode works the same way.

The pre-launch summary names the agent, what it forwards, and that its
writable home lives only for the session:

```
detected profile: repo
agent: claude (--agent)
…
forwarding (read-only): ~/.claude/.credentials.json, ~/.claude/settings.json, ~/.claude/CLAUDE.md
agent home: /home/dev/.claude (writable, this session only)
```

### What an integration is

Each built-in agent is a short description, kept with the other vetted
forwarding decisions: the command it runs, how it is present in the image,
exactly which host files it may forward read-only, the writable state it
needs inside the sandbox, the settings it needs to start without first-run
screens, and the hosts it needs under the egress allowlist. Adding a fourth
agent later means adding one more description and re-auditing its file list,
not writing a plugin.

### Credentials and configuration

Only named files go over, read-only, and only for the selected agent:

- **Claude Code:** its credentials file, its user settings, its user
  instructions file, and its user skills, agents and commands.
- **Codex:** its credentials file, its config file, and its user
  instructions file.
- **Pi:** unchanged.

Never forwarded: the agents' history, project transcripts, session logs,
caches, databases, plugins, hook scripts, or Claude Code's top-level account
file. The host's whole agent directories become protected paths, as pi's
already is, so no `.pi-sandbox` path can whitelist them.

Agents that insist on writing to their own directory get a fresh, private,
writable one inside the sandbox that disappears when the session ends; the
read-only files sit inside it. Writes to the forwarded files fail. The agent
starts signed in and without its onboarding or "trust this folder?" screens
for the workspace; its own permission prompts are untouched, so a supervisor
that wants fewer prompts passes the agent's own flags in its command. The
agents' auto-updaters and telemetry, and Claude Code's claude.ai connectors
(the user's mail and drives), are switched off in the sandbox.

If the chosen image lacks the agent, the sandbox stops before the agent's
command runs, naming the missing command.

### Installation

The default image ships Claude Code and Codex at pinned versions next to pi.
A repo with its own image or Containerfile installs them itself; the docs
give the exact lines.

### Egress

Under the egress allowlist, the selected agent's own hosts (its model API and
its sign-in/token hosts) are allowed automatically and listed separately in
the summary, even when the repo drops the built-in list. They are part of the
agent's integration, not a grant.

### Honest limits (documented)

- A read-only token can't be refreshed and saved by the agent. When the
  forwarded access token expires mid-session, the agent may refresh it in
  memory or fail and ask to sign in again; a refresh inside the sandbox can,
  with providers that rotate refresh tokens, sign the host's copy out. Sign in
  or refresh on the host before a long unattended run. A key-holding proxy,
  which keeps the token out of the sandbox altogether, is the later option.
- The forwarded credential is readable by everything in the sandbox: whatever
  the agent runs can send it to an allowed host. The egress allowlist bounds
  where; it does not hide the key.
- Host hooks, status lines or plugins named in forwarded settings point at
  host files that are not there; they fail inside the sandbox.

## Rabbit Holes

- **A plugin framework.** Loading third-party agent descriptions from files,
  versioning them, or letting a repo define one is a trust surface of its own
  (a repo-defined integration would choose what host files to forward). Three
  built-in descriptions are enough; reshape if a fourth needs more than data.
- **Copying or rewriting credentials.** Merging host and sandbox credential
  files, writing refreshed tokens back to the host, or syncing them is
  exactly the write path the read-only decision rules out. The proxy holding
  the key is a separate pitch.
- **Normalizing agents.** A common prompt format, a common permission mode or
  a common "done" signal belongs to the state broker and lifecycle work (D4),
  not here.
- **Forwarding Claude Code's account file.** It looks needed for onboarding
  but holds every project's history and MCP server secrets; a minimal
  session-local one does the job.

## No Gos

- Does not change anything about launching pi.
- Does not forward any agent's history, transcripts, logs or caches, nor
  mount an agent's whole config directory.
- Does not pass credentials through environment variables or command lines.
- Does not turn off an agent's permission model on the user's behalf.
- Does not let `.pi-sandbox` pick an agent without the user's approval.
- Does not keep agent state between sessions (no resuming a Claude Code or
  Codex conversation from an earlier launch).
- Does not hold or refresh tokens on the agent's behalf.
