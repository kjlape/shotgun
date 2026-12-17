# Status

**Last updated:** 2026-12-17 (recover-other-session-branches betted and sliced; backend seam cycle merged to master 2026-12-11; four sandbox bugs fixed on `cycle/sandbox-bug-fixes`, merged with master, landing with that branch)

---

## What is Shotgun?

Shotgun is a Ruby CLI launcher that runs a coding agent inside a rootless Podman sandbox whose only writable host path is the repo. It detects a capability profile (`repo`, `compose`, `gui`, `gui-compose`) from repo files and builds the `podman run` argv.

See [ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full pipeline.

---

## Completed cycles (Shape Up)

| Pitch | Status | Link |
|---|---|---|
| [sandbox launcher](pitches/archive/shotgun-sandbox-launcher.md) | ✅ completed | [slices/archive/shotgun-sandbox-launcher/](slices/archive/shotgun-sandbox-launcher/) |
| [agent git commits](pitches/archive/agent-git-commits.md) | ✅ completed | [slices/archive/agent-git-commits/](slices/archive/agent-git-commits/) |
| [deliver uncommitted changes warning](pitches/archive/deliver-uncommitted-changes-warning.md) | ✅ completed 2026-10 | [slices/archive/deliver-uncommitted-changes-warning/](slices/archive/deliver-uncommitted-changes-warning/) |
| [sandbox image config](pitches/archive/sandbox-image-config.md) | ✅ completed 2026-10-14 | [slices/archive/sandbox-image-config/](slices/archive/sandbox-image-config/) |
| [herdr interface spike](pitches/archive/herdr-interface-spike.md) | ✅ completed 2026-10-23 (spike only, nothing shipped) | [slices/archive/herdr-interface-spike/](slices/archive/herdr-interface-spike/) |
| [recoverable session delivery](pitches/archive/recoverable-session-delivery.md) | ✅ completed 2026-10-23 | [slices/archive/recoverable-session-delivery/](slices/archive/recoverable-session-delivery/) |
| [concurrent sessions on one repo](enhancements/archive/concurrent-sessions-on-one-repo.md) (enhancement) | ✅ completed 2026-10-23 | `deliver` lands each session independently; failures, unexpected errors and failed delivered-mark writes are reported per session |
| [session id collision resistance](enhancements/archive/session-id-collision-resistance.md) (enhancement) | ✅ completed 2026-10-24 | session records are created exclusively; a clashing id is redrawn (format unchanged) |
| [headless launch mode](enhancements/archive/headless-launch-mode.md) (enhancement) | ✅ completed 2026-10-24 | `--headless` aborts with exit 75 and a JSON line instead of prompting; `--yolo` is rejected with it |
| [machine-readable session lifecycle](enhancements/archive/machine-readable-session-lifecycle.md) (enhancement) | ✅ completed 2026-12-05 on `cycle/unattended-app-readiness` (lands with that cycle) | `--session-id`, `--events` JSON lines, stable exit codes with a reason, `shotgun sessions [--json]`, `shotgun stop\|kill <id>` across processes |
| [bring your own CLI coding agent](pitches/byo-cli-coding-agent.md) | ✅ completed 2026-12-05 on `cycle/unattended-app-readiness` (lands with that cycle) | [slices/byo-cli-coding-agent/](slices/byo-cli-coding-agent/) |
| [herdr state broker](pitches/herdr-state-broker.md) | ✅ completed 2026-12-05 on `cycle/unattended-app-readiness` (lands with that cycle) | [slices/herdr-state-broker/](slices/herdr-state-broker/) |
| [bubblewrap backend spike](spikes/bubblewrap-backend/findings.md) | ✅ completed 2026-12-05 (spike only, nothing shipped) | [spikes/bubblewrap-backend/](spikes/bubblewrap-backend/) |
| [backend seam](pitches/backend-seam.md) | ✅ completed 2026-12-05 on `cycle/backend-seam` (lands with that branch) | [slices/backend-seam/](slices/backend-seam/00-overview.md); decisions D1–D25 in [decisions.md](slices/backend-seam/decisions.md) |
| [unattended app readiness](enhancements/unattended-app-readiness-roadmap.md) (roadmap cycle) | ✅ completed 2026-12-05 on `cycle/unattended-app-readiness` (lands with that branch) | pitches [byo-cli-coding-agent](pitches/byo-cli-coding-agent.md) and [herdr-state-broker](pitches/herdr-state-broker.md); enhancements [workspace-secret-masking](enhancements/archive/workspace-secret-masking.md), [network-egress-policy](enhancements/archive/network-egress-policy.md), [machine-readable-session-lifecycle](enhancements/archive/machine-readable-session-lifecycle.md), [unattended-profile-restriction](enhancements/archive/unattended-profile-restriction.md), [resource-limits](enhancements/archive/resource-limits.md), [session-volume-cleanup](enhancements/archive/session-volume-cleanup.md); [docs/services.md](docs/services.md); acceptance test `test/shotgun/unattended_acceptance_integration_test.rb` |
| [agent commit signing](pitches/agent-commit-signing.md) | ✅ completed 2026-12-05 on `cycle/agent-commit-signing` (lands with that branch) | [slices/agent-commit-signing/](slices/agent-commit-signing/) |

The herdr spike's output is in `spikes/herdr-interface/`; its report is [spikes/herdr-interface/report.md](spikes/herdr-interface/report.md).

### What's shipped from these cycles

- 4 auto-detected profiles (`repo`, `compose`, `gui`, `gui-compose`)
- Per-repo `.pi-sandbox` config (profile pin, path whitelist)
- One-time approvals for capabilities beyond detection
- `shotgun detect`, `shotgun run`, `shotgun deliver` CLI commands
- Nested Podman in compose mode (no host socket)
- `shotgun deliver` holds back sessions with uncommitted changes or that can't be inspected while clean sessions deliver (exit 2 whenever anything is held back)
- `--headless` launches never prompt: anything needing approval aborts with exit 75 and a JSON reason on stderr
- `.pi-sandbox` `image` key: run a named image instead of the default (pulled if missing, shown in the pre-launch summary)
- `.pi-sandbox` `containerfile` key: build a per-repo image from a repo Containerfile, behind a per-repo approval that re-prompts (with a changed-instructions diff) when the file changes
- `image` and `containerfile` are mutually exclusive; omitting both keeps the default image
- `shotgun scaffold`: writes a commented, buildable starting Containerfile and sets the `containerfile` key
- The image contract is checked twice for a repo `containerfile`: a text preflight before any prompt or build, then the built image's metadata plus a sealed probe (uid/gid 65535, `dev`, exec-form entrypoint) before launch. Known limit: images named with the `image` key are not verified
- Linked worktrees work in git mode end to end; a relative worktree git dir that would land on a sandbox path is refused
- Secret files in the workspace (`.env*`, `config/master.key`, keys, …) are masked with empty read-only overlays in every profile and in git mode; `.pi-sandbox` `mask` adds patterns, `unmask` needs approval
- Opt-in egress allowlist (`--egress` or `.pi-sandbox` `[egress]`): an internal network with no route out and a proxy that allows listed hosts on 443/80, nested compose containers included
- `--agent claude|codex` (or an approved `.pi-sandbox` `agent`) runs Claude Code or Codex, both pinned in the default image, with only their vetted credential/config files forwarded read-only into a session-only home
- Every launch is a session: `--session-id`, `--events` JSON lines (`launch`, `started`, `state`, `exit`), stable exit codes with a reason, `shotgun sessions [--json]`, `shotgun stop|kill <id>`
- Agent state (`working`/`blocked`/`idle`) reported through a per-session write-only channel to `state` events and the launching herdr pane; Claude Code, Codex and pi report by themselves
- `--allow-profiles <p,…>` refuses a launch whose profile is outside the supervisor's set
- `--git` (git mode) and `--profile <name>` (a profile no wider than the detected one) from the host, without approval: a fresh worktree whose `.pi-sandbox` asks only for those launches headless (branch `supervisor-narrowing-flags`)
- Memory, CPU and pids limits on every sandbox by default; host flags set any value, `.pi-sandbox` `[limits]` only lowers
- `shotgun clean` and `shotgun deliver --clean` remove ended sessions' volumes, records and leftovers
- `shotgun scaffold` hints an app stack (a Rails app's Ruby base, native-gem deps, Chromium, Postgres and Redis) and the other agents; [docs/services.md](docs/services.md) covers running an app's services in the image versus with compose
- `shotgun signing create|status|remove` manages a dedicated agent signing key in a protected store (`~/.local/share/shotgun/signing/`); `--expires` sets its lifetime and `remove` also sweeps ended sessions' leftover key copies
- `.pi-sandbox` `signing = true` (git mode from `git = true` or `--git`, approval-gated even with `--git`, refused with exit 2 without a usable key) hands the session the agent key as a per-session Podman secret and SSH-signs agent commits as the agent identity; `shotgun deliver` reports each branch's signatures (all signed by the agent key, unsigned, or by another key) without running the host's gpg
- Podman sits behind a backend boundary with no change to the podman commands Shotgun runs (backend-seam cycle, branch `cycle/backend-seam`): `--backend <name>` picks the sandbox backend on the host (podman, the default and only one; never from `.pi-sandbox`), `--allow-backends <b,…>` refuses a backend outside the supervisor's set (`refusal: "backend_not_allowed"`), a launch needing a guarantee its backend lacks is refused, never downgraded, and `shotgun backends` lists each backend, whether it runs here with its version, and the 12 guarantees it keeps ([docs/profiles.md](docs/profiles.md) "Backends and their guarantees")
- Session records, the `launch` event and `shotgun sessions` (BACKEND column) name the session's backend; `stop`, `kill`, `deliver` and `clean` act only through it, and records from before the cycle read as podman

---

## Unattended app readiness cycle (completed, lands with its branch)

Branch `cycle/unattended-app-readiness`, driven by [enhancements/unattended-app-readiness-roadmap.md](enhancements/unattended-app-readiness-roadmap.md). Decisions D1–D7 were recorded 2026-12-05 (secret masking, read-only credential forward per agent, opt-in allowlist egress proxy, both broker and JSON lifecycle, in-image services recommended).

- Phase 1 done: D5 (git mode on a linked worktree, end to end: works; a relative-path worktree landing on a sandbox path is now refused) and D11 (supervisor-state repro closed by test).
- Phase 2: D2 done ([workspace-secret-masking.md](enhancements/archive/workspace-secret-masking.md)): secret files in the repo (`.env*`, `config/master.key`, …) are covered by empty read-only overlays in every profile and in git mode; `.pi-sandbox` `mask` adds patterns, `unmask` exposes defaults behind approval.
- Phase 3: D3 done ([network-egress-policy.md](enhancements/archive/network-egress-policy.md)): an opt-in egress allowlist (`--egress`, or `.pi-sandbox` `[egress]`). The sandbox runs on an internal podman network with no route out; a proxy container beside it allows listed hosts on 443/80, and direct connections and DNS fail, nested compose containers included. Off by default; README Known Limitations says egress is unbounded unless enabled.
- Phase 4: D1 done ([pitch](pitches/byo-cli-coding-agent.md), [slices](slices/byo-cli-coding-agent/)): `--agent claude|codex` or an approval-gated `.pi-sandbox` `agent` runs Claude Code or Codex instead of pi, with only that agent's named credential/config files forwarded read-only into a session-only home; both are pinned in the default image, and their hosts are allowed under `--egress`.
- Phase 5a: D4's lifecycle half done ([machine-readable-session-lifecycle.md](enhancements/archive/machine-readable-session-lifecycle.md)): every launch is a session with an id (`--session-id`, or generated) in its record, label, and git mode's volume and branch; `--events <path>` writes `launch`/`started`/`exit` JSON lines; exit statuses are the agent's own or 2 refused / 3 launch failed / 75 approval required, told apart by the exit `reason`; `shotgun sessions [--json]` lists states and `shotgun stop|kill <id>` ends a session from any shotgun process, cleaning up its egress proxy and network.
- Phase 5b: D4's broker half done ([pitch](pitches/herdr-state-broker.md), [slices](slices/herdr-state-broker/)): with `--events` or from a herdr pane, the agent reports `working`/`blocked`/`idle` through a per-session write-only FIFO; the launcher emits `state` events and reports to herdr for its own pane (herdr's socket never enters the sandbox). Claude Code, Codex and pi are wired through session-only hooks or an extension; Shotgun's approval prompt reads as `blocked`.
- Phase 6: D10 done ([unattended-profile-restriction.md](enhancements/archive/unattended-profile-restriction.md)): `--allow-profiles <p,…>` refuses (exit 2, `refusal: "profile_not_allowed"` on the `exit` event) a launch whose detected or pinned profile is outside the supervisor's set; only restricts.
- Phase 6: D9 done ([resource-limits.md](enhancements/archive/resource-limits.md)): memory (no swap), CPU and pids limits on every sandbox by default, sized from the host; `--memory`/`--cpus`/`--pids-limit` set any value, `.pi-sandbox` `[limits]` only lowers; nested compose containers are bounded by the outer cgroup.
- Phase 6: D8 done ([session-volume-cleanup.md](enhancements/archive/session-volume-cleanup.md)): `shotgun clean` (repo, `--session <id>` or `--everywhere`; `--yes`, `--dry-run`, `--json`) removes ended sessions' delivered or never-started volumes, records (dry runs' always), egress and agent-state leftovers, and redundant per-repo image tags; `shotgun deliver --clean` removes the volumes it just delivered. Undelivered work only with `--all` on a terminal.
- Phase 7: D6 (Shotgun's side) and D7 done: a generic Rails-app recipe fixture (`test/fixtures/rails-app-containerfile/`) passes the image contract's text preflight and built-image verification, and its stack (native `pg` build, node 20 and yarn, Chromium, Postgres and Redis) works inside the sandbox on the `repo` profile; the scaffold gained commented hints for an app stack and for Claude Code/Codex; [docs/services.md](docs/services.md) documents in-image services versus compose. The roadmap's "Done when" #3 is met by `test/shotgun/unattended_acceptance_integration_test.rb`; #1, #2, #4 and #5 are met on Shotgun's side, with the runner's wiring and the app's own image outside Shotgun. D12 stays Later.

---

## Open bugs (tracked in `bugs/`)

- [signing-key-expiry-not-rechecked-at-handover](bugs/signing-key-expiry-not-rechecked-at-handover.md) (low): a key that expires while the approval prompt waits is still handed to the session.
- [signing-key-malformed-at-handover-exits-3](bugs/signing-key-malformed-at-handover-exits-3.md) (low): a malformed `key.json` at handover is a launch failure (exit 3), not a signing refusal (exit 2).
- [signing-remove-without-key-skips-secret-sweep](bugs/signing-remove-without-key-skips-secret-sweep.md) (low): `signing remove` with no key leaves orphaned `shotgun-signing-*` copies until `clean --everywhere`.
- [deliver-signatures-not-checked-hides-reason](bugs/deliver-signatures-not-checked-hides-reason.md) (low): `signatures not checked` doesn't say why. Left unfixed by choice this cycle.
- [deliver-signature-check-has-no-cap-or-timeout](bugs/deliver-signature-check-has-no-cap-or-timeout.md) (low): signature verification has no cap or timeout. Left unfixed by choice this cycle.
- [deliver-extra-branch-spawned-by-host-branch-moving-during-launch](bugs/deliver-extra-branch-spawned-by-host-branch-moving-during-launch.md) (minor): a host commit made between plan and clone is delivered as `shotgun/<id>-<hostbranch>`.
- [deliver-extra-branches-have-no-cap](bugs/deliver-extra-branches-have-no-cap.md) (minor): an agent can make thousands of branches; delivery spawns git per branch and lands them all.
- [session-id-collides-with-extra-branch-names](bugs/session-id-collides-with-extra-branch-names.md) (minor): a chosen `--session-id` can clash with another session's extra branch and fail at delivery.
- [clean-other-branches-lists-branches-deliver-would-skip](bugs/clean-other-branches-lists-branches-deliver-would-skip.md) (minor): `clean` names covered branches; a known limit of decision Q8.
- [printable-lets-bidi-and-format-characters-spoof-delivery-rows](bugs/printable-lets-bidi-and-format-characters-spoof-delivery-rows.md) (minor): U+202E and other format characters pass the output sanitiser.
- [state-broker-herdr-integration-test-fails-when-notify-socket-is-set](bugs/state-broker-herdr-integration-test-fails-when-notify-socket-is-set.md) (papercut): test sees podman's sd-notify socket; not a sandbox exposure.

Fixed bugs are in `bugs/archive/`.

---

## In progress

- [recover-other-session-branches](pitches/recover-other-session-branches.md): `shotgun deliver` keeps work the agent left on other branches as `shotgun/<id>-<name>`, and `shotgun clean` names them before a discard. Betted 2026-12-17 as written (stress test skipped by the author's choice), sliced on `cycle/recover-other-session-branches`: [slices/recover-other-session-branches/](slices/recover-other-session-branches/00-overview.md). Nine open product questions in [decisions.md](slices/recover-other-session-branches/decisions.md) block dispatch.

---

## Pitched (`pitches/`, awaiting stress test and betting)

- [host-project-config](pitches/host-project-config.md): per-repo sandbox settings kept on the developer's machine under `~/.config/shotgun/projects/`, matched by origin remote, so repos need no Shotgun files and fresh worktrees need no approval

---

## Draft pitches (`pitches/`)

- [extra-socket-mount](pitches/extra-socket-mount.md): single sanctioned extra socket (stub, deferred until the fleetd P1 items work)

---

## Open enhancements (tracked in `enhancements/`)

- [containerfile-approval-per-worktree](enhancements/containerfile-approval-per-worktree.md): a repo's `containerfile` approval is per path, so each fresh worktree asks again (headless: exit 75); roadmap D14

- [unattended-app-readiness-roadmap](enhancements/unattended-app-readiness-roadmap.md): index, decisions and priority order for running unattended app work in Shotgun (Shotgun's side complete; the runner's wiring, the app's image and D12 remain outside this repo)
- [fleetd-integration-roadmap](enhancements/fleetd-integration-roadmap.md): index, premise and priority order for the optional fleetd integration

---

## Toolchain

- **Ruby version:** ≥ 3.2 required
- **Runtime deps:** `toml-rb`
- **Test deps:** `minitest`, `rake`

---

## Quick links

- **Architecture:** [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- **Workflow:** [docs/WORKFLOW.md](docs/WORKFLOW.md)
- **Profiles:** [docs/profiles.md](docs/profiles.md)
- **AGENTS:** [AGENTS.md](AGENTS.md)
- **Rationale:** [idea.md](idea.md)
