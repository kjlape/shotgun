# Herdr interface-layer spike: investigation report

Cycle: `cycle/herdr-interface-spike` · Date: 2026-10-23 · herdr 0.9.1 (latest documented stable is 0.9.5; not retested)

This report summarises the whole investigation. The evidence of record is `findings.md` (commands and verbatim output) and `runs/*.tsv` (raw sampler logs). Statements below come from the three Builders' reports and were spot-checked by the Manager (diff scope, `bash -n`, `check-findings` exit 0). The Manager did not rerun the herdr sessions.

## Recommendation

**Adopt herdr for the build workflow only.**

- Everything that works was verified with pi, the build workflow's agent.
- `blocked` (approval prompts) was never observed, so it cannot be promised to users of other agents.
- herdr must not become a dependency or a definition input for `pitches/archive/byo-cli-coding-agent.md`.
- Sandbox containers must be cleaned up on pane close before any unattended run (see Findings against Shotgun).

## Verdicts

| Q | Topic | Verdict |
|---|---|---|
| Q1 | Recognition of the sandboxed agent | works with caveats |
| Q2 | Driving a session from a script | works with caveats |
| Q3 | Reliability of reported state | works with caveats |
| Q4 | Session life (detach, reattach, restart) | works with caveats |
| Q5 | Host-side integrations reaching the sandbox | does not work |
| Q6 | Footprint | works with caveats |

## Method

- Separate headless herdr session `shotgun-spike`. The default server (12 live workspaces) was never targeted. All herdr commands ran with `HERDR_*` unset.
- Throwaway repos only: `r0` (pi), `r1` (claude), `r2` (codex).
- claude and codex ran in scratch images: `FROM localhost/shotgun-agent:latest` plus `npm install -g` (claude 2.1.309, codex-cli 0.164.0). Both installed on alpine first try.
- pi used `--model openrouter/deepseek/deepseek-v4-flash`, because the default model hit a 429 weekly limit.
- No sandbox mount was widened and no credentials were pasted.

## Findings by question

### Q1: Recognition
- Without a hint, herdr recognized no agent. It sees the host `bundle`/`ruby`/`podman` processes, so the pane stays a plain terminal.
- With `HERDR_AGENT=<agent>` on the host `shotgun` command, pi, claude and codex were all recognized and reached `idle` in about 3-6 s.
- Confound: a repo directory named `pi` made herdr recognize pi with no hint. herdr appears to match an argv token whose basename equals an agent name. Repos were renamed `r0`/`r1`/`r2`.
- `idle` is mostly a fallback. pi and claude show `rule: none / default_known_agent_idle_fallback`. codex matched `osc_title_idle` on the shell's stale title, so login menus read as `idle`.

### Q2: Driving
- `probe/drive.sh` opens a pane, starts shotgun, sends a prompt, waits, reads the screen and prints JSON. It refuses the `default` session and repos outside `$SPIKE_ROOT`.
- Exit codes: 0 done, 2 blocked or unrecognised prompt (types nothing), 3 timeout, 4 agent not ready, 5 unsafe repo, 130 cancelled.
- Three runs on `r0` gave the same end state (`outcome=done`, `saw_working=true`, `?? ok.txt`), about 12 s each. `kill -TERM` printed `{"outcome":"cancelled"}`, exited 130, and closed the pane and container. codex at its sign-in menu gave `unrecognised_prompt`, exit 2.
- `agent prompt --wait` returns on the pre-work `idle` after about 0.3 s, so it is not a completion wait. Use `agent wait --until done` (returned in 5.7 s with the result on screen).
- `done` means "finished while the pane was not focused" and it sticks. `agent focus` turns it into `idle`. A focused pane ends `working -> idle`. A driver must accept both.
- The approval-prompt guard in `drive.sh` is a regex heuristic.

### Q3: State reliability
- pi: 26 prompts, 52 transitions, none missed, no false idle. herdr stays `working` 0.5-1.5 s after the reply is on screen.
- A 429 error run and a successful run look the same in state. During 429 retries `working` blipped on and off.
- The bar of two agents with at least ten transitions each was **not met**. claude and codex are unauthenticated and cannot reach a prompt. claude sat at its login menu for 100 s (navigation keys only) and herdr said `idle` throughout.
- `blocked` was never triggered. pi has no approvals in the sandbox. Approval-prompt detection is unverified.

### Q4: Session life
- Detach and reattach: everything survives, including pi's conversation (it recalled a codeword after detach).
- herdr server restart: workspaces and labels return, but each pane is a fresh shell with no agent and no scrollback. The host-side `shotgun` and `podman run` processes are killed, and the containers keep running as orphans with no tty.
- Closing a pane (`herdr pane close`) also leaves the container running.
- `podman attach` on an orphan was not tried.

### Q5: Host-side extras
- A real sandbox launched from a herdr pane had 0 `HERDR_*` variables, no unix sockets, no herdr binary, and no `~/.claude` or `~/.codex`. The host pane had 7 `HERDR_*` variables.
- The forwarded `herdr-agent-state.ts` pi extension is present in the sandbox but inert, because its `enabled()` guard is false there. Whether pi loads it was not checked.
- Making it work would mean mounting herdr's whole control socket into the sandbox plus env passthrough, which the pitch's No Go forbids.

### Q6: Footprint
- Contacts: herdr.dev for the version check and agent-detection manifests; github.com only on `herdr update`. No telemetry found, but only logs were read (no strace or tcpdump), so request bodies are unknown.
- A server with `version_check=false` and `manifest_check=false` (via `HERDR_CONFIG_PATH`) logged no update or manifest line in 57 s. Default-config servers log the update check about 25 ms after start. A full 30-minute manifest cycle was not waited out.
- Under `unshare -rn` (no network), the server logged WARNs and still ran panes normally.
- Before/after snapshot (5534 vs 5537 files): the only herdr-related changes were `herdr-server.log`, `session.json` and `status.toml`. Integration files, `config.toml`, `~/.pi/agent/*` and agent hook configs were byte-identical. The remaining differences came from the user's own live claude and codex processes. Credential files were hashed, not copied.
- Side effect: an offline test used the default config and wrote `last_result = "failed: ...index.toml"` into the shared `~/.local/state/herdr/agent-detection/status.toml`. State there is shared across `--session`, and the default server should overwrite it at its next check (about 30 min).

## Findings against Shotgun (not fixed; spike scope)

1. **Orphaned containers.** Closing a herdr pane or restarting herdr leaves the sandbox container running with no tty. This is a Shotgun lifecycle gap independent of herdr. Candidate bug, and an input to the BYO pitch.
2. **`PROTECTED_DIRS` gap.** `Paths.expand_and_validate` accepts `~/.config/herdr` and `~/.config/herdr/herdr.sock` as `.pi-sandbox` entries, because `.config/herdr` is not in `Paths::PROTECTED_DIRS`. The user-approval prompt is the only barrier. Suggested fix: add `.config/herdr` and `.local/state/herdr`. This touches the AGENTS.md hard rule. Candidate bug.
3. **Bare `exe/shotgun` fails** with `cannot load such file -- toml-rb` outside `bundle exec`. `setup.sh` handles this.
4. **Shotgun forwards no non-pi credentials** and has no env passthrough, so claude and codex cannot authenticate in the sandbox without a human logging in once inside a session.

## Not tested

- claude and codex making real model calls.
- `blocked` and approval prompts.
- herdr 0.9.5.
- `herdr integration install` (would edit the user's agent config).
- The 30-minute manifest check cycle.
- The committed `probe/q5-probe.sh`: only `bash -n` was run on it. A scratch copy with the same commands and a hard-coded worktree path was run.
- `podman attach` on an orphaned container.

## Process notes

- The Builders' first `drive.sh` ran `git clean` and deleted the setup-made `Containerfile` and `.pi-sandbox` in `r2`. It was fixed with `clean -e` and `r2` was restored. Only a throwaway repo was affected.
- The plan was strictly sequential (01 -> 02 -> 03) and ran that way, one Builder per slice in its own worktree.
- The spike was auto-approved without a `stress-test-pitch` review (recorded exception in `00-overview.md`).
- State at the end: `shotgun-spike` server stopped and session deleted, `podman ps` empty, and only the user's `default` herdr session running.

## Files

- `findings.md`: evidence of record.
- `check-findings`: evidence checker (exits 0).
- `probe/setup.sh`, `probe/drive.sh`, `probe/sample-state.sh`, `probe/q5-probe.sh`.
- `images/claude.Containerfile`, `images/codex.Containerfile`.
- `runs/q3-pi.tsv`, `runs/q3-pi-focused.tsv`, `runs/q3-claude.tsv`.
