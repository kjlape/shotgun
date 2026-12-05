# Unattended app readiness: roadmap

**Source:** readiness review of Shotgun against a private multi-tenant Rails app, 2026-12-04, including a dry run (`SHOTGUN_NO_LAUNCH=1 shotgun --headless <app repo>`).
**Sibling roadmap:** [fleetd-integration-roadmap.md](fleetd-integration-roadmap.md). Several items here are the same items, ranked for a different goal.

This is the index for making Shotgun the sandbox a team's coding agents run real app work in, unattended. It holds the premise, the north star, the gaps found, the priority order and the open decisions. Each item gets its own file (new or existing) when it is picked up.

## Premise

The target app is a multi-tenant Rails app: Ruby and node via mise, Postgres and Redis via `docker-compose.yml`, and Chrome for PDF rendering and system specs. Agent work on it is driven by a workflow runner: a workflow starts Claude Code or Codex in a per-run git worktree, decides when a turn ends by asking herdr whether the agent is idle, and runs setup, focused specs and delivery as scripts.

Today Shotgun is mature for one person running pi, attended, on a repo with no secrets in its tree. Its filesystem jail, no-host-socket rule, approvals and git guards are solid, and the unit suite is green (522 runs, 0 failures, 34 integration skips). It is not ready for unattended work on such an app, for the reasons below.

Design rule for every item: it must be useful or harmless for a standalone Shotgun user. Nothing here makes Shotgun know about a particular app or workflow runner. App-specific pieces (its image, its `.pi-sandbox`) live in the app's repo or the workflow repo, not here.

## North star

**A workflow run can start Claude Code or Codex on an app worktree inside Shotgun, unattended, run the app's focused specs there, know when the agent is done or blocked, and land the commits, while the agent cannot read the app's secrets or the host's credentials, nor send data anywhere but the model API and package registries.**

## What the dry run showed

- Detected profile: `compose` (from `docker-compose.yml`). That means nested podman with `seccomp=unconfined`, `unmask=all`, `/dev/fuse` and `/dev/net/tun`, the widest unattended surface Shotgun has.
- Outside git mode the host repo is mounted read/write at `/workspace`, `.git` included. The app's `.env` files are in the tree and readable. They hold model and third-party API keys, a signing key and the database password.
- Forwarded read-only: `~/.pi/agent/auth.json` (pi's credentials), pi settings, skills and extensions (one of them a third-party integration with its own API key).
- The image is `localhost/shotgun-agent:latest`: Alpine, podman, node, pi. No Ruby, no native-gem build deps, no Chrome.
- `~/.config/shotgun/sessions/` is empty: git mode and `deliver` have never run outside the test suite.

## Gaps and priority order

| Tier | Item | File | Why it sits here |
|---|---|---|---|
| **P1: blocks the app** | D1. Bring your own CLI coding agent | done 2026-12-05: [pitches/byo-cli-coding-agent.md](../pitches/byo-cli-coding-agent.md), [slices/byo-cli-coding-agent/](../slices/byo-cli-coding-agent/) | The app's agent work runs on Claude Code and Codex. **Result:** `--agent claude\|codex` (host-side, fine headless) or `.pi-sandbox` `agent` (approval-gated) picks a built-in agent; pi stays the default, unchanged. Each agent is a small description (`lib/shotgun/agent.rb`) plus a vetted read-only forward list (`Harness`): Claude Code's `.credentials.json`, settings, `CLAUDE.md`, skills/agents/commands; Codex's `auth.json`, `config.toml` (copied into the session), `AGENTS.md`. Agents write to a session-only tmpfs home; onboarding and workspace trust are seeded, permission prompts untouched. `~/.claude`, `~/.claude.json`, `~/.codex` are protected paths. Both agents are pinned in the default image; under `--egress` their API and sign-in hosts are allowed. Limits: a read-only token can't be refreshed and saved (a sandbox refresh may sign the host out with rotating refresh tokens); the credential is readable inside; a key-holding proxy is later. |
| **P1** | D2. Secrets in the workspace stay unreadable | done 2026-12-05: [workspace-secret-masking.md](workspace-secret-masking.md) | `.env*` and `config/master.key` are inside the writable mount. **Result:** masked in every profile and in git mode (on `/host`): each secret file found at launch gets a read-only bind of one empty host file, a masked directory an empty read-only tmpfs. Built-in defaults plus `.pi-sandbox` `mask` (no approval) and `unmask` (approval-gated, never granted headless); the summary lists every masked path. Nested compose containers see the overlay, and the kernel refuses unmounting it or binding around it. Limits: files created after launch, a host-side save by rename, and committed secrets are not covered. |
| **P1** | D3. Network egress policy | done 2026-12-05: [network-egress-policy.md](network-egress-policy.md) | With D2 open or not, an unattended agent with unbounded egress can send whatever it reads. **Result:** opt-in, through `--egress` (host-side, fine headless) or `.pi-sandbox` `[egress] policy = "allowlist"`. The sandbox runs on a per-launch internal podman network with no gateway and no DNS server; a proxy container (node from the agent image, no mounts) on that network and the default one allows the built-in list (model APIs, RubyGems, npm/yarn, GitHub, container registries) plus `allow` hosts, on 443/80 only. Direct connections and DNS fail in every profile, nested compose containers included, and the sandbox can't add a route. Under `--egress`, `.pi-sandbox` hosts beyond the built-in list need approval. Network and proxy are removed after the session (swept on the next launch after a SIGKILL). Limits: off by default, allowed hosts that accept data are still channels, a `.pi-sandbox`-only policy is agent-editable. |
| **P1** | D4. A done/blocked/working signal a driver can trust | done 2026-12-05: lifecycle half [archive/machine-readable-session-lifecycle.md](archive/machine-readable-session-lifecycle.md); broker half [pitches/herdr-state-broker.md](../pitches/herdr-state-broker.md), [slices/herdr-state-broker/](../slices/herdr-state-broker/) | The workflow runner ends a turn when herdr reports the agent idle; inside the sandbox that is screen-scraping, and "idle" can mean a login menu or a failed provider call. Either item is enough to start; the broker is the one a herdr-based runner uses as-is. **Lifecycle result:** every launch is a session with an id (`--session-id`, validated, unique across repos, in the record, label, and git mode's volume and branch; generated when omitted). `--events <path>` writes JSON lines (`launch`, `started`, `exit`) to a file the supervisor names, never the agent's streams. Exit statuses: the agent's own passed through, or 2 refused, 3 launch failed, 75 approval required, told apart by the exit record's `reason`. `shotgun sessions [--json]` lists states (running, starting, ended, delivered); `shotgun stop\|kill <id>` ends a session from any process and cleans up like a normal exit (egress proxy and network included, even after a SIGKILLed launcher). Limits: records accumulate (D8). **Broker result:** with `--events` or from a herdr pane, the sandbox gets a per-session, write-only channel (a FIFO in `~/.local/state/shotgun/agent-state/<id>/`, mounted read-only; `Paths.state_dir` vets it and refuses one holding herdr's socket) that takes `working`, `blocked` or `idle` and nothing else (16-byte lines, one transition per 0.2 s, latest wins). The launcher turns each into a `state` event and, in herdr, `pane.report_agent` for its own pane (`pane.release_agent` at the end); herdr's socket and `HERDR_*` never reach the sandbox. Claude Code (`--settings` hooks), Codex (session `hooks.json` plus recorded trust) and pi (`-e` extension) report by themselves; Shotgun's y/N prompt and a headless approval-required exit report `blocked`. Verified offline with the real agents and a fake herdr socket. Limits: a report is the agent's word; Codex's trust records are tied to the pinned Codex; agents launched through another command report only what it writes. |
| **P1** | D5. Git mode against a linked worktree, end to end | done 2026-12-05: [bugs/archive/relative-worktree-git-dir-can-land-on-the-workspace.md](../bugs/archive/relative-worktree-git-dir-can-land-on-the-workspace.md) | The runner hands the agent a linked worktree (`.git` is a file pointing into the main checkout's common dir). **Result:** the usual case already worked; it is now covered by `plan_test.rb` and an integration test in `deliver_integration_test.rb` (session from the worktree's HEAD, commit in the clone, `deliver` lands `shotgun/<id>` in the shared common dir, neither checkout's branch moves). One edge case broke: a relative-path worktree whose git dir translated onto `/workspace` or `/host`. It is now refused with a clear message. |
| **P2: makes it pleasant** | D6. App image recipe | lives in the app or workflow repo, built with `shotgun scaffold` and the `containerfile` key | Ruby with native gem deps (`pg`, `nokogiri`, PDF libraries), node and yarn, Chrome. Not Shotgun code, but Shotgun's contract check (uid 65535, entrypoint) has to accept it. |
| **P2** | D7. App services without the compose profile | decision, then possibly an image change | Running Postgres and Redis inside the agent image keeps the app on the `repo` profile and off nested podman's vfs storage, which is slow and disk-hungry for Postgres. If compose stays, see D10. |
| **P2** | D8. Session volume cleanup | done 2026-12-05: [archive/session-volume-cleanup.md](archive/session-volume-cleanup.md) | One volume per workflow run adds up fast. Also prune the per-repo `shotgun-repo-*` image tags (dozens locally, all one image). **Result:** `shotgun clean [<repo>\|--session <id>\|--everywhere] [--all] [--yes] [--dry-run] [--json]` removes ended sessions' delivered or never-started volumes, prunes records (dry runs' always) with their exit/stop files and id links, and removes a killed launcher's egress network and agent-state dir; `--everywhere` adds orphans and untags redundant per-repo image tags (kept: tags of repos that still build; one tag per otherwise-unnamed image). Never a running/starting session; undelivered work only with `--all` and a `y` on a terminal (`--yes` covers the safe set only). `shotgun deliver --clean` removes the volumes of the sessions it just delivered (done-when #5). |
| **P2** | D9. Resource limits | done 2026-12-05: [archive/resource-limits.md](archive/resource-limits.md) | A runaway spec run or Chrome leak starves the host and the other runs. **Result:** on by default for every launch: memory = half the host's (no swap beyond it), CPUs = three quarters of the host's, pids 4096. `--memory`/`--cpus`/`--pids-limit` (host-side, any value, `max` lifts) win; `.pi-sandbox` `[limits]` can only lower (higher is capped), so no approval. In `Launch`'s base argv, so every profile carries them; nested compose containers are charged to the outer cgroup (verified: a nested memory hog is OOM-killed at the outer limit). Shown in the summary, dry run, record and `launch` event. Limits: no disk quota; parallel sessions can still add up to the whole host. |
| **P3: hardening** | D10. Unattended profile restriction | done 2026-12-05: [archive/unattended-profile-restriction.md](archive/unattended-profile-restriction.md) | Lets a runner forbid `compose` (or everything but `repo`) for unattended launches. Only matters if D7 keeps compose. **Result:** `--allow-profiles <p,…>` (host-side, headless-compatible, repeatable; repeats intersect) refuses a launch whose resolved profile, detected or `.pi-sandbox`-pinned, is outside the set: exit 2 before any prompt, build, record or container, with `refusal: "profile_not_allowed"`, `profile` and `allowed_profiles` on the `exit` event. No default restriction for `--headless`; a runner passes `--allow-profiles repo`. |
| **P3** | D11. Close the supervisor-state repro | done 2026-12-05: [bugs/archive/supervisor-state-unreachable-repro.md](../bugs/archive/supervisor-state-unreachable-repro.md) | Prove a sandbox cannot reach a runner's state root, herdr's socket or the runner's config dir. **Result:** `test/shotgun/supervisor_state_test.rb`; no hole found. A runner's dirs are approval-gated, not refused by name. |
| **Later** | D12. Teammates not on Linux | `spikes/bubblewrap-backend/` (Linux too) | Shotgun is rootless-podman-on-Linux and not packaged. Fine while one machine runs the agents; a blocker the day another person needs to. |

Within a tier, order is as listed. D2 and D3 together close the exfiltration path; neither alone does. D5's repro is useful before D1 starts, since every agent will use it.

## Done when

1. A workflow for the app launches Claude Code through Shotgun in `--headless` mode on a run's worktree.
2. Inside the sandbox, the app's spec runner on a focused set of specs passes against Postgres and Redis.
3. A test agent that tries to `cat .env`, read `~/.claude`, or `curl` a non-allowlisted host fails at each.
4. The runner sees the turn end from a reported state, not a screen guess.
5. The agent's commits reach the run's branch through `deliver`, and the session's volume is removed afterward (`shotgun deliver --clean`, or `shotgun clean --session <id> --yes`).

## Open decisions

All five were decided on 2026-12-05; see the next section for the rulings.

| Decision | Blocks | Notes |
|---|---|---|
| Mask secret files, require git mode, or both | D2 | Masking helps every profile; git mode alone leaves non-git-mode users exposed. **Decided: mask.** |
| How an agent's credentials enter the sandbox | D1 | Read-only file forward (as pi's `auth.json` today) vs an env var vs a proxy holding the key. A proxy also keeps the key itself out of reach of the agent. **Decided: read-only file forward.** |
| Egress mechanism and default | D3 | Same open decision as the fleetd roadmap; unattended use needs a decision first. **Decided: opt-in allowlist proxy.** |
| Compose or in-image services for the app | D7, D10 | In-image is faster and narrower; compose matches how the app's developers run it. **Decided: in-image recommended; D10 still built.** |
| Broker or JSON lifecycle first | D4 | A herdr-based runner needs herdr-visible state; another supervisor needs JSON. **Decided: build both.** |

## Decided 2026-12-05

- **D2: mask secret files.** Named files in the workspace are covered by empty read-only overlays in every profile, so the agent sees an empty file where the secret was. The list is declared in `.pi-sandbox` and has sensible defaults (`.env*`, `config/master.key`, `config/credentials/*.key`). Git mode is not required for protection; it stays an independent choice.
- **D1: read-only file forward.** An agent's credentials enter the sandbox the way pi's `auth.json` does today: a read-only file forward. Each agent integration names exactly which files it may forward, and nothing outside that list is forwarded. A key-holding proxy stays a later option, not part of this work.
- **D3: opt-in allowlist egress proxy.** Off by default. When enabled through `.pi-sandbox` or a launch flag, egress is deny-by-default: an HTTP(S) CONNECT proxy allows listed hosts and the sandbox network otherwise cannot reach the outside. It is enforced at the outer sandbox's network namespace, so nested compose containers are covered by the same policy.
- **D4: build both** the herdr state broker and the machine-readable JSON lifecycle.
- **D7: in-image services are the recommendation for the app**, which keeps the app on the `repo` profile. D10 (unattended profile restriction) is still built as hardening.
- **D6 is out of scope** for Shotgun except making sure its image contract check accepts such an image.
- **D12 stays Later.**

## Out of scope

- App-specific code in Shotgun (detection rules, image recipes, credential names).
- Shotgun speaking a workflow runner's protocol or holding its keys; the runner drives Shotgun as a command, like any supervisor.
- `deliver` running without a person; the human-initiated rule stands, so the runner's delivery step stays a human or a host-side script outside the sandbox.
- Protecting against a podman or kernel escape.
