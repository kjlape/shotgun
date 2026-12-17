# Herdr as the interface layer: spike findings

Spike for `pitches/archive/herdr-interface-spike.md`. Everything here was observed on 2026-10-23 with the commands shown. Nothing was run against a real repo.

## Setup

| Item | Value |
|---|---|
| herdr (client and server) | 0.9.1, channel stable (`herdr status`). Latest documented stable is 0.9.5 (`herdr.dev/llms.txt`); not repeated on 0.9.5 |
| Detection manifests used | pi `2026.10.01.1`, codex `2026.10.11.1`, claude `2026.10.11.1` (remote manifests cached under `~/.local/state/herdr/agent-detection/remote/`) |
| Host agents | claude 2.1.304, codex-cli 0.163.0, opencode 1.18.22, pi 1.4.0 |
| In-sandbox agents | pi 0.87.1 (default image), claude 2.1.309 and codex-cli 0.164.0 (scratch images) |
| Images (`podman image inspect`) | `localhost/shotgun-agent:latest` `9a723db5e5e1`; `localhost/herdr-spike-claude:probe` `0d6db8c751e5`; `localhost/herdr-spike-codex:probe` `d15e7860875b` |
| Scratch images | `spikes/herdr-interface/images/{claude,codex}.Containerfile`: `FROM localhost/shotgun-agent:latest`, `USER root`, `npm install -g <agent>`, `USER dev`. Both installed on alpine/musl first try (`claude --version` -> `2.1.309 (Claude Code)`, `codex --version` -> `codex-cli 0.164.0`). opencode was not tried: two non-pi agents is enough (pitch Rabbit Holes) |
| Shotgun | worktree `cycle/herdr-interface-spike-01-launch-agents-in-herdr`, run with `bundle exec` (gems are not installed system-wide: plain `exe/shotgun` fails with `cannot load such file -- toml-rb`) |
| Repos | `probe/setup.sh` creates three throwaway repos under `$SPIKE_ROOT`: `r0` (pi, no override), `r1` (claude), `r2` (codex); `r1`/`r2` get `.pi-sandbox` with `containerfile = "Containerfile"` and are launched with `--yolo` |

### Safety choices

- The host already runs a live herdr server (`default` session, 12 workspaces). The spike used a separate named session so nothing in it was touched: `herdr --session shotgun-spike server` (headless, no TTY, its own socket `~/.config/herdr/sessions/shotgun-spike/herdr.sock`). Every command below runs with the `HERDR_*` variables unset (they would otherwise point at the default session). `H` below means `env -u HERDR_PANE_ID -u HERDR_BIN_PATH -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_SOCKET_PATH -u HERDR_WORKSPACE_ID herdr --session shotgun-spike`.
- Panes need no TTY on the operator side: the headless server allocates the pty (`H workspace create --label x --no-focus`, then `H pane run <pane> '<cmd>'`).
- Host config snapshot for slice 03 (taken 2026-10-23 09:13 -05:00, before any herdr pane was created): `/tmp/claude-1000/-home-kjlape-dev-kjlape-shotgun/3589e892-3f47-4838-8f41-aaea1c83bb2b/scratchpad/herdr-spike/host-config-before/`. It holds `manifest.txt` (sha256 of 5534 files under `~/.config/herdr`, `~/.local/state/herdr`, `~/.claude`, `~/.codex`, `~/.pi/agent`, `~/.config/opencode`, `~/.local/share/opencode`, minus session/log/cache/sqlite churn) and `files/` (copies of small non-credential files). Credential files were hashed but not copied. The script that made it, `.../scratchpad/herdr-spike/snapshot.sh <outdir>`, can be rerun for the "after" side and diffed. Caveat: the user's own live agents write into the same dirs while the spike runs, so the diff needs filtering.
- Real model calls: only pi (via the forwarded `auth.json`), only inside `r0`, which holds nothing but a README.

## Q1 Recognition

Question: when a session is launched from a herdr pane, does herdr identify the agent and show a correct state, and what changes with `HERDR_AGENT` on the host-side `shotgun` process?

Launch form (the hint is set on the host command, as the herdr docs on "VMs and sandbox wrappers" require; herdr cannot see it if it is only inside the container):

```
sg.sh = env BUNDLE_GEMFILE=<worktree>/Gemfile bundle exec <worktree>/exe/shotgun "$@"
H workspace create --label <label> --no-focus
H pane run <pane> "[HERDR_AGENT=<agent>] sg.sh [--yolo] $SPIKE_ROOT/<repo> [-- <agent> ...]"
H agent list ; H agent explain <pane>
```

### Result table

| Agent (in sandbox) | Hint | Command run in the pane | `herdr agent list` | `herdr agent explain` | Screen at the time |
|---|---|---|---|---|---|
| pi | none | `sg.sh $SPIKE_ROOT/r0` | no agent for the pane for 30 s (`no-agent` at every 3 s sample); `H pane get` shows `agent_status: unknown`, title `π - workspace` | `agent_not_found` | pi fully started, at its prompt |
| pi | `HERDR_AGENT=pi` | `HERDR_AGENT=pi sg.sh $SPIKE_ROOT/r0` | `unknown` at t=3 s, then `agent: pi`, `agent_status: idle` at every sample from t=6 s | `agent: pi / state: idle / rule: none / fallback_reason: default_known_agent_idle_fallback` | pi at its prompt |
| codex | none | `sg.sh --yolo $SPIKE_ROOT/r2 -- codex` | no agent for the pane for 45 s | `agent_not_found` | codex "Welcome to Codex ... Choose how you want to use Codex" sign-in menu |
| codex | `HERDR_AGENT=codex` | `HERDR_AGENT=codex sg.sh --yolo $SPIKE_ROOT/r2 -- codex` | `codex`, `idle` (title `kjlape@zion:~`) | `state: idle / rule: osc_title_idle (region=osc_title) / evidence: "kjlape@zion:~"` | same sign-in menu |
| claude | none | `sg.sh --yolo $SPIKE_ROOT/r1 -- claude` | no agent for the pane for 40 s | `agent_not_found` | claude theme picker ("Let's get started", then "Select login method") |
| claude | `HERDR_AGENT=claude` | `HERDR_AGENT=claude sg.sh --yolo $SPIKE_ROOT/r1 -- claude` | `claude`, `idle` | `state: idle / rule: none / fallback_reason: default_known_agent_idle_fallback` | same login menu |

Observed output, verbatim where it matters:

```
# pi, with hint, H agent explain <pane>
agent: pi
state: idle
manifest: remote:/home/kjlape/.local/state/herdr/agent-detection/remote/pi.toml 2026.10.01.1
rule: none
fallback_reason: default_known_agent_idle_fallback

# codex, with hint
agent: codex
state: idle
manifest: remote:/home/kjlape/.local/state/herdr/agent-detection/remote/codex.toml 2026.10.11.1
rule: osc_title_idle (region=osc_title priority=100)
evidence: "kjlape@zion:~"
```

**Verdict:** works with caveats. Recognition works only when `HERDR_AGENT=<agent>` is set on the host-side `shotgun` command; without it none of the three agents is recognized. claude and codex were seen only at their unauthenticated start screens.

**Commands:** the `H workspace create`, `H pane run`, `H agent list` and `H agent explain` lines in the launch form above, and the per-row command in the result table.

Takeaways:

1. **Without the hint, nothing is recognized.** For all three agents herdr sees the host-side foreground processes (`bundle`/`ruby exe/shotgun`, then `podman run ...`, per `H pane process-info --pane <pane>`), not the agent in the container. The pane stays a plain terminal (`agent_status: unknown`, absent from `agent list`).
2. **With `HERDR_AGENT=<agent>` set on the host `shotgun` command, all three are recognized** and reach `idle` within about 3 to 6 s. The hint works through `bundle exec` and `podman run`; it was set as a command prefix, not exported.
3. **A false positive from the launch argv (confound, caught and removed).** The first pi run used a repo directory literally named `pi`; herdr recognized pi with no hint (`agent: pi`, `idle`, `rule: none`). Renaming the repo to `r0` made the no-hint case unrecognized (table row 1). So herdr evidently matches an argv token whose basename equals an agent name (inferred from behavior; herdr internals were not read). A user whose repo directory is named after an agent would get recognized without any hint. For claude, the scratchpad path contains `claude-1000` but the basename is `r1`, and claude was not recognized without the hint, consistent with that inference. This is why `probe/setup.sh` gives repos neutral names.
4. **`idle` here is mostly a fallback, not a positive match.** pi and claude report `rule: none / default_known_agent_idle_fallback`: with the hint, herdr treats "known agent, no rule matched" as `idle`. codex matched `osc_title_idle` on `kjlape@zion:~`, which is the title the pane's shell set before codex started, not a title codex drew. So a sign-in menu, an unconfigured agent and a stale shell title all read as `idle`. Slice 02 should check whether this misleads under load.
5. **The pi integration cannot report from inside the sandbox.** The host's `herdr-agent-state.ts` pi extension is forwarded read-only into the sandbox (it appears in the `podman run` argv). The sandbox has no `HERDR_*` variables and no host socket, so it cannot report anything; the states above come from screen detection. (Q5 territory; not tested further here.)

### Which states were observed

| Agent | idle | working | blocked | done |
|---|---|---|---|---|
| pi | yes (startup and after replies) | yes, see below | not triggered | not seen via the CLI in this run |
| codex | yes (sign-in menu, see above) | no: cannot reach a prompt without a login | no | no |
| claude | yes (theme/login menu) | no: cannot reach a prompt without a login | no | no |

pi driven once through `H agent prompt` (full state sampling for Q3 belongs to slice 02):

```
H agent prompt w4:p1 "Write the word ok to a file named ok.txt in the current directory, then reply with the single word done." --wait --timeout 90000
-> {"type":"agent_prompted", ... "agent_status":"idle", "state_change_seq":13 ...}
1 s samples of `H agent get w4:p1`: idle working working working working idle idle ... idle   (working for about 4 s)
pane after: "File written successfully. I'll reply with "done" as requested." / "done"
repo after: ok.txt  README.md
```

Model for that run: `pi --model openrouter/deepseek/deepseek-v4-flash` (command: `HERDR_AGENT=pi sg.sh $SPIKE_ROOT/r0 -- pi --model openrouter/deepseek/deepseek-v4-flash`). The first attempt used pi's default model (`zai/glm-5.3-flash`) and failed in the provider, not in herdr:

```
Error: 429: {"code":"1310","message":"Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-10-24 02:41:25"}
Error: Retry failed after 3 attempts: 429: ...
```

During that failed attempt the 1 s samples of `agent get` read `idle working idle idle working idle ... working idle` (three short `working` blips over 25 s while pi retried), and `H agent prompt ... --wait` returned at once with `agent_status: idle`, `state_change_seq: 4`, without the task having run. So `--wait` returning "idle" is not evidence the work happened.

### Auth for non-pi agents (failure path)

- **pi:** works. `auth.json` and `models.json` are forwarded read-only by Shotgun (`lib/shotgun/harness.rb`); real model calls were made.
- **codex:** installs and starts in the sandbox but stops at its sign-in menu (`1. Sign in with ChatGPT`, `2. Sign in with Device Code`, `3. Use an OpenAI API key`, `4. Use Amazon Bedrock`). Not signed in: Shotgun forwards no codex credentials and has no env passthrough for an API key, and the other routes need a human with a browser or a key typed into a pane. Not attempted; no key was pasted and the sandbox was not widened to forward `~/.codex`.
- **claude:** installs and starts; the first run shows the theme picker, and Enter leads to `Select login method:` (`1. Claude account with subscription`, `2. Anthropic Console account`, `3. 3rd-party platform`). Not signed in for the same reason; the OAuth login needs the user's browser. Not attempted.
- Consequence: **only pi was driven with real model calls.** codex and claude were observed at their unauthenticated start screens only. Detection of their working/blocked states is unverified; a human could log in once inside a session (state is thrown away on exit, so it would need redoing each launch) if slice 02 wants it.

## Side observation: closing a pane leaves the container running

`H pane close <pane>` on a pane running `shotgun` did not stop the sandbox: afterwards `podman ps` still listed the containers of two closed panes (one pi, one claude; created 09:16 and 09:21) with the pane gone from `H workspace list`. They were stopped by hand with `podman stop`. Relevant to Q4 (session life); not explored further here.

## Session left over for slice 02

- herdr named session `shotgun-spike`, headless server running.
- One live pane: `w8:p1`, claude with the hint, at the login-method menu.
- The pi and codex panes were closed. Relaunch commands are printed by `probe/setup.sh`.

## Repeating this

```
SPIKE_ROOT=<dir> bash spikes/herdr-interface/probe/setup.sh   # idempotent: builds both scratch images, prints launch commands
```

Run twice, it leaves three repos (`r0`, `r1`, `r2`) and exits 0 both times. `bash -n` passes.

---

# Slice 02: driving, state reliability, session life

Observed 2026-10-23, same setup as above (herdr 0.9.1, isolated session `shotgun-spike`, throwaway repos only, `HERDR_*` unset for every herdr call). Model calls: pi with `openrouter/deepseek/deepseek-v4-flash` only; claude and codex are unauthenticated (see Auth above), so everything below that needs a working second agent is stated as untested.

Scripts: `spikes/herdr-interface/probe/drive.sh` and `probe/sample-state.sh`. Raw sampler logs are in `spikes/herdr-interface/runs/*.tsv` (columns `t_ms, herdr_state, screen_class, last_screen_line`).

## Q2 Driving: works (with two caveats)

`drive.sh` does, with documented CLI only: `workspace create --no-focus` -> `pane run "HERDR_AGENT=pi shotgun --yolo <repo> -- pi --model ..."` -> poll `agent get` until `idle` -> `agent prompt` -> poll for a post-submit `done`/`idle` -> `agent read` -> print JSON -> `pane close` and `podman stop` of the container that mounts the throwaway repo.

```
$ SPIKE_ROOT=<scratch>/repos bash drive.sh ; echo EXIT=$?
{
 "outcome": "done",
 "saw_working": true,
 "repo_changes": "?? ok.txt;",
 "read_back": " write /workspace/ok.txt\n ok\n The file has been written. ... \n done\n/workspace (master)\n↑168 ↓108 ... deepseek/deepseek-v4-flash • high"
}
EXIT=0                      (about 12 s end to end, incl. container start)
```

Determinism: three runs gave the same `outcome=done`, `saw_working=true`, `repo_changes="?? ok.txt;"` (the model's wording of the reply differs run to run; the end state does not). The script resets the repo (`git reset --hard`, `git clean`, keeping setup's `Containerfile` and `.pi-sandbox`) before each run. Cancel: `kill -TERM` of `drive.sh` 5 s in prints `{"outcome":"cancelled"}`, exits `130`, closes the pane and stops the container (afterwards `podman ps` listed only the unrelated claude container). A herdr-level timeout is `herdr agent wait --timeout`: exit 1 with `{"error":{"code":"timeout","message":"timed out waiting for agent status"}}`.

Failure path, unrecognised prompt (codex, no credentials, `HERDR_AGENT=codex`):

```
{"outcome": "unrecognised_prompt", "note": "herdr state was idle; nothing was typed", "screen": "  Welcome to Codex, ... Choose how you want to use Codex.\n\n> 1. Sign in with ChatGPT ... 4. Use Amazon Bedrock ... Press enter to continue"}
EXIT=2
```

herdr said `idle` for that screen, so the state alone cannot gate typing; `drive.sh` also screen-checks (login/menu/allow/deny patterns) and refuses to type. That check is a heuristic and would need hardening in real use.

Caveats that matter:

1. **`agent prompt --wait` is not a completion wait.** It returns on the first state seen after submit; in every run here that was the pre-work `idle` (`state_change_seq` 16, 0.3 s) and the work finished later. This extends the slice 01 observation. Use `agent wait <pane> --until done` (returned after 5.7 s with the result on screen) or poll.
2. **`done` is "finished while the pane was not focused", and it sticks.** On an unfocused pane every prompt ends `working -> done`; the state stays `done` (a `wait --until idle` timed out after 60 s) until the pane is focused (`agent focus` flipped it to `idle`, `seq` unchanged). On a focused pane the same prompt ends `working -> idle`. A driver therefore has to accept both `done` and `idle`, and `idle` is ambiguous (see Q3: also the start state). `drive.sh` requires a changed `state_change_seq` and, for `idle`, an observed `working`.
3. `agent read` returns recent screen text including pi's footer and ruler lines; the reply is the last message above them. Parsing the reply is on the caller. `--source visible|recent|recent-unwrapped|detection` exist; only `visible`/`recent` used.

**Verdict:** works with caveats (pi only; `--wait` is not a completion wait; `done` sticks until focus).

**Commands:** `SPIKE_ROOT=<scratch>/repos bash spikes/herdr-interface/probe/drive.sh` (three runs), `H agent wait <pane> --until done`, `H agent focus`, `kill -TERM` of `drive.sh` for cancel; all shown above.

Compared with the pi fleet today (`.pi/subagents.json`: `fleetView`, `maxConcurrent: 10`, `outputTranscript`): the pi fleet runs subagents inside one pi process and gives the Manager their result as a tool return. herdr gives a pane per session that the operator can watch and type into, and a CLI that any script can drive, but the "result" is screen text, not a structured return, and completion is a screen-derived state. Not tested here: what the fleet view shows per agent beyond that config, or multiple concurrent herdr sessions (only one pi pane was driven at a time, plus the idle claude pane).

## Q3 Reliability of state: works for pi, cannot be judged for the others

Method: `sample-state.sh` polls `agent get` and `agent read --source visible` every ~0.5 s, labels the screen heuristically (`working`/`approval`/`menu`/`prompt`) and counts `--count` transitions and mismatches (herdr `idle` while the screen shows working/approval/menu, or herdr `working` while the screen shows only the prompt).

| Run | Agent | Prompts | Samples | herdr transitions | Missed `working` | `idle` while screen working | `working` while screen idle |
|---|---|---|---|---|---|---|---|
| `runs/q3-pi.tsv` (unfocused) | pi | 21 | 317 | 42 (21 x `idle/done -> working -> done`) | 0 | 0 | 17 samples, lag only (below) |
| `runs/q3-pi-focused.tsv` | pi | 5 | 75 | 10 (`idle -> working -> idle`) | 0 | 0 | 5 samples, lag |
| `runs/q3-claude.tsv` | claude | 0 (login menu) | 194 | 0 | n/a | 194 samples `idle` on a login menu (screen class `menu`) | 0 |

- **pi: 52 transitions over 26 prompts, none missed, no false idle.** The "17 + 5 mismatched" samples are herdr staying `working` for 0.5 to 1.5 s after the reply was already on screen and the footer redrawn (one or two samples per prompt, each followed by `done`/`idle`). That is lag, not a wrong state, but a script that reads the screen the instant `working` ends would race it.
- **Only one agent had real transitions.** claude and codex cannot reach a prompt without a login, so the "two agents, ten transitions each" bar was not met: claude was sampled at its login menu with navigation keys (`Down`/`Up`, never Enter) for 100 s and herdr said `idle` the whole time; codex was seen at its sign-in menu (`idle`, rule `osc_title_idle` on a stale shell title) in `drive.sh`. So for claude and codex: `idle` is reported at a login menu, which is the Q1 fallback again, and `working`/`blocked` detection is **untested**, not shown to work.
- **`blocked` was never triggered.** pi in the sandbox has no approval prompts (`approvals: off`), and no sandboxed agent here could reach one. Whether an approval dialog reads `blocked`, `idle` or `working` is unknown. This is the case the pitch cares about most and it stays open (needs an authenticated claude or codex, a human login, or a file-trust prompt).
- From slice 01: when the provider returns 429 and pi retries, herdr shows short `working` blips between `idle` samples and `--wait` returned `idle` without the task having run. A failed run and a successful run are not distinguishable by state.

**Verdict:** works with caveats. pi's lifecycle (idle/working/done) is reliable in this run; `idle` as "ready for input" is not (menus and errors read `idle`); approval detection (`blocked`) is unverified, and only one agent had real transitions.

**Commands:** `spikes/herdr-interface/probe/sample-state.sh` (flags per run as in the table), raw logs in `spikes/herdr-interface/runs/q3-pi.tsv`, `q3-pi-focused.tsv`, `q3-claude.tsv`; `H agent get <pane>` and `H agent read <pane> --source visible` underneath.

## Q4 Session life: partly works, with a leak

Test pane: pi in a sandbox (container `dcad1dd67206`), told "Remember the codeword PLUM-7". Client = `herdr --session shotgun-spike` / `herdr session attach shotgun-spike` run inside a detached tmux (a real pty), killed to detach.

| Event | Server | Panes / agent state | `shotgun` and `podman run` | Container | In-agent state |
|---|---|---|---|---|---|
| Detach (client killed) | still running | unchanged (`pi idle`, `claude idle`) | still running | still running | kept: asked "What was the codeword?" and pi answered `PLUM-7` |
| Reattach (`session attach`) | same | same workspaces; the pane's earlier output was visible (4 hits for `PLUM-7` on screen) | same | same | same |
| herdr restart (`server stop`, then `server` again) | new process | workspaces and labels restored (`w8 claude-hint`, `wK q3pi`) but each pane is a **fresh shell** (`agent_status: unknown`, no agent, scrollback gone, `agent read` -> `agent_not_found`) | **both killed** (no `shotgun`/`podman run` left) | **both kept running, orphaned**: `podman top` showed `claude` and `pi` as PID 1; nothing hosts their tty | lost to the operator; the pi conversation still exists inside the orphan |

- Detach and reattach are safe: herdr is a persistent server, the client is disposable. Matches the herdr docs' model.
- A herdr restart kills the pane's process tree on the host side (SIGHUP-style) but the container survives, so the sandbox is left running with no controlling client. They were stopped by hand with `podman stop`. Same shape as the Q1 observation that closing a pane leaves the container behind. Whether `podman attach <id>` would recover the orphan was not tried. Shotgun itself has no re-attach command.
- Practical consequence: anything meant to outlive herdr (long agent runs) is lost as an interactive session at restart, and the orphan keeps its mounts of the repo and the forwarded read-only config until stopped. A wrapper that cleans containers on pane close is needed in any real integration.

**Verdict:** works with caveats. Detach and reattach are safe; a herdr restart and a pane close both leave the sandbox container running with nothing hosting it.

**Commands:** `herdr session attach shotgun-spike` in a detached tmux, killed to detach; `H server stop` then `herdr --session shotgun-spike server`; `H pane close <pane>`; `podman ps`, `podman top <id>`, `podman stop <id>`.

Not tested: `herdr update --handoff`, an unclean server kill, a host reboot, the `default` session (never touched), `herdr agent attach --takeover`.


---

# Slice 03: host-side extras, footprint, recommendation

Observed 2026-10-23, herdr 0.9.1, same isolated session approach (`HERDR_*` unset for every herdr call; the user's `default` session was never addressed).

## Q5 Host-side extras

Question: herdr installs integrations into agents' own config for state reporting and resume. Do they reach the agent inside the sandbox, and would making them work require the sandbox to see more of the host?

**Verdict:** does not work. The integrations are on the host and reach the sandbox as inert files; the sandbox gets none of the environment or sockets they need. Making them work would mean exposing herdr's control socket to the agent, which the pitch forbids (No Go: no way for the sandboxed agent to control herdr or other sessions).

**Commands:**

```
H integration status                       # which integrations are installed, and where
H integration install --help               # targets only; install NOT run (it edits agent config)
sed -n 1,60p ~/.pi/agent/extensions/herdr-agent-state.ts       # read the host pi extension (v9)
grep -n -i herdr ~/.claude/settings.json ~/.codex/hooks.json     # claude/codex wiring on the host
ls -la --time-style=full-iso ~/.claude/hooks ~/.codex/herdr-agent-state.sh ~/.pi/agent/extensions/herdr-agent-state.ts
H workspace create --label q5 --no-focus ; H pane run <pane> "bash probe/q5-probe.sh $SPIKE_ROOT/r0"
cat $SPIKE_ROOT/r0/q5.txt
ruby -I lib -e 'require "shotgun/paths"; Shotgun::Paths.expand_and_validate(repo, ["~/.config/herdr"])'
```

(The probe run in the pane was the scratch version of `probe/q5-probe.sh`, same commands, with the worktree path hard-coded. The committed script is a cleaned copy and was not re-run. `q5-probe.sh` ran `sh -c` as the agent command in the pi sandbox on `r0`; nothing model-driven.)

Observed:

1. **What is installed on the host.** `integration status` lists 18 targets; on this machine pi (v9), claude (v10), codex (v8), opencode (v12), hermes (v5) and grok (v2) are `current`. The files are dated 2026-10-16 01:11, before the spike: the user installed them, the spike did not (the before/after diff in Q6 shows them byte-identical).
2. **What the pi integration does.** `~/.pi/agent/extensions/herdr-agent-state.ts` posts `pane.report_agent` / `pane.report_agent_session` requests to the unix socket in `HERDR_SOCKET_PATH`, tagged with `HERDR_PANE_ID`. Its own guard is `enabled() = HERDR_ENV === "1" && socketPath && paneId`; when false every send resolves immediately. The claude and codex integrations are `bash` hook scripts under `~/.claude/hooks/` and `~/.codex/`, wired through `~/.claude/settings.json` and `~/.codex/hooks.json`.
3. **What reaches the sandbox (real run).** A herdr pane's shell has seven `HERDR_*` variables (`HERDR_PANE_ID`, `HERDR_SESSION`, `HERDR_BIN_PATH`, `HERDR_ENV`, `HERDR_TAB_ID`, `HERDR_SOCKET_PATH`, `HERDR_WORKSPACE_ID`). Inside the sandbox launched from that pane:
   ```
   == HERDR env names in sandbox:  (count: 0)
   == extensions dir: ... herdr-agent-state.ts (6694 bytes, same as the host) ...
   == herdr config dir: ls: /home/kjlape/.config/herdr: No such file or directory ; /home/dev/.config/herdr: No such file or directory
   == unix sockets in sandbox: (none)
   == claude/codex hook dirs: /home/dev/.claude: No such file or directory ; /home/dev/.codex: No such file or directory
   == herdr binary: no herdr binary
   ```
   So: the pi extension file arrives (Shotgun forwards `~/.pi/agent/extensions` read-only, `lib/shotgun/harness.rb` VETTED entry), but the variables it needs are absent and no socket exists, so its guard is false and it does nothing. Whether pi actually loaded it was not checked. The claude and codex hooks never arrive: `~/.claude` and `~/.codex` are not forwarded, and Shotgun forwards credentials and config for pi only. All states in Q1 to Q4 therefore came from screen detection plus the host-side `HERDR_AGENT` hint, not from integrations.
4. **What it would take.** For the pi integration to report from inside: (a) `HERDR_ENV`, `HERDR_SOCKET_PATH` and `HERDR_PANE_ID` in the container env (Shotgun has no env passthrough today), and (b) the herdr API socket bind-mounted in. That socket is the whole control surface, the same one `herdr pane run`, `pane send` and `workspace` commands use (the CLI describes them as "helpers over the socket API"); `pane.report_agent` is one method on it. An agent holding it could type into any pane on the host, including the operator's own shell. I did not try it, and did not widen anything. For claude and codex it would additionally need host config (`~/.claude/settings.json` hooks, `~/.codex/hooks.json`) mounted in, which collides with credential-bearing directories.
5. **A gap this exposed in the existing guard (not changed here).** `Paths.expand_and_validate` accepts `~/.config/herdr` and `~/.config/herdr/herdr.sock` as `.pi-sandbox` entries (output: `["/home/kjlape/.config/herdr"]`; only the user approval prompt stands in the way). `~/.config` itself is refused only because it reaches `~/.config/gh`. `.config/herdr` is not in `Paths::PROTECTED_DIRS`. A repo's committed `.pi-sandbox` could therefore ask for herdr's socket directory. Out of scope for the spike; filed as a recommendation below.

## Q6 Footprint

Question: what does herdr contact, what can be turned off, what must a user install?

**Verdict:** works with caveats. One binary, no required services, works offline, and both background network checks can be disabled by config. The caveats: both checks are on by default, state under `~/.local/state/herdr` is shared by all sessions, and installing integrations edits other agents' config.

**Commands:**

```
herdr --default-config | grep -n -B2 -A4 'version_check\|manifest_check'   # documented switches
herdr --help | grep -i 'config\|HERDR_'                                    # HERDR_CONFIG_PATH overrides the config path
grep -i -E 'update|manifest|fetch' ~/.config/herdr/herdr-server.log        # what the host's server fetched and when
grep -i -E 'update|manifest|fetch' ~/.config/herdr/sessions/shotgun-spike/herdr-server.log
# disabled: config with [update] version_check=false, manifest_check=false
HERDR_CONFIG_PATH=<off>/config.toml herdr --session shotgun-spike-off server   # log read after ~57 s
# offline: default config, no network namespace
unshare -rn herdr --session shotgun-spike-off server ; H workspace create ; H pane run <pane> 'echo offline-ok'
H integration status ; <snapshot.sh> before and after, sha256 diff (below)
```

Contacts (observed in logs, not by packet capture; no strace/tcpdump on this host, so request bodies are not known):

| Contact | When | Observed | Switch |
|---|---|---|---|
| Version check against herdr.dev (log: "checking for updates", then "update available ... 0.9.5") | at server start, and again 25 min later in the spike server's log (14:13:23 and 14:38:23 UTC); the host server logged checks on 10-14, 10-19, 10-21 and 10-23 | the log says a stable 0.9.5 build is available at a github.com/herdrdev release URL and "waiting for explicit install"; nothing downloaded | `[update] version_check = false` |
| Agent-detection manifests from `herdr.dev/agent-detection/index.toml` and `<agent>.toml` (cached in `~/.local/state/herdr/agent-detection/remote/`) | every 30 min on the host server (log lines at :13 and :43 past the hour on 10-14); one logged fetch failure for `opencode.toml` on 10-22 | these are the rules Q1 reported (`manifest: remote:.../pi.toml 2026.10.01.1`), so a manifest update can change recognition without a herdr update | `[update] manifest_check = false` |
| github.com release download | only on `herdr update` | not run | do not run it |
| Anything else (telemetry, analytics) | | none appeared in the three logs read; absence is not proof, since only log lines were inspected | no switch seen in `--default-config` |

Disabling worked: a server started with both switches `false` (`HERDR_CONFIG_PATH` pointing at a scratch config) logged no update or manifest line in 57 s, where the default-config servers logged the update check within about 25 ms of start (`herdr starting` then `checking for updates`). The 30 min manifest cadence was not waited out for the disabled server, so `manifest_check=false` is shown by the documented key and the version-check result, not by observing a full cycle.

Offline: under `unshare -rn` (no network) with the default config the server logged `update check failed ... failed to fetch update manifest` and `manifest update failed: failed to fetch https://herdr.dev/agent-detection/index.toml` as WARN, then created a workspace and ran `echo offline-ok` in a pane normally. Herdr does not need the network. Without it, detection uses the manifests already cached.

Side effect to disclose: that offline test used the user's default config and wrote `last_result = "failed: failed to fetch https://herdr.dev/agent-detection/index.toml"` into the shared `~/.local/state/herdr/agent-detection/status.toml`. The user's own default server rewrites that file at its next 30 min check. It also shows that this state directory is shared by all sessions, `--session` does not isolate it.

What must be installed: the `herdr` binary (here `/bin/herdr`, 0.9.1) and nothing else; no runtime or service was needed to start the server or run panes. Integrations are optional and write into other agents' config (paths in Q5); the spike did not run `integration install`.

### Before/after config diff

Snapshots from `snapshot.sh` (sha256 of 5534 files before, 5537 after) over `~/.config/herdr`, `~/.local/state/herdr`, `~/.claude`, `~/.codex`, `~/.pi/agent`, `~/.config/opencode`, `~/.local/share/opencode` (session, log, cache and sqlite churn excluded; `~/.config/herdr/sessions/` excluded, that is where the spike's own sessions live).

```
changed:  .claude/history.jsonl
          .config/herdr/herdr-server.log
          .config/herdr/session.json
          .local/state/herdr/agent-detection/status.toml
added:    .codex/.tmp/git-5i8aPo/HEAD  .codex/.tmp/git-awy7Vy/HEAD  .codex/.tmp/git-foAbbh/HEAD  .codex/.tmp/git-qM1Bdk/HEAD
removed:  .codex/tmp/arg0-linux/codex-arg0B08o2U/.lock
identical (sha256 before = after): .config/herdr/config.toml, .pi/agent/extensions/herdr-agent-state.ts,
          .claude/hooks/herdr-agent-state.sh, .claude/settings.json, .codex/herdr-agent-state.sh, .codex/hooks.json,
          .pi/agent/{auth,models,settings}.json, every agent-detection/remote/*.toml
```

Explanation of every difference: `.claude/history.jsonl` is the user's own live Claude Code session; `.codex/.tmp/*` and the removed `arg0` lock are the user's own live codex process; `.config/herdr/herdr-server.log` and `session.json` belong to the `default` server the user runs (it logs its own 30 min checks); `status.toml` is the shared manifest-check status described above (timestamps for 'last checked' moved, and `last_result` flipped to failed because of my offline test). Nothing under `~/.pi/agent`, no herdr integration file, no agent hook config and no herdr `config.toml` changed. The spike's own panes and sandboxes left no trace in these directories (the sandbox writes its state to the Shotgun state volume). Not covered: files under the excluded session/log/cache dirs, and anything outside the seven roots.

## Recommendation

**Choice:** adopt it for the build workflow only

Herdr is worth using as the maintainers' view of many sandboxed pi agents, and it is not yet shown to be a safe interface layer for arbitrary agents. A user cannot be told "herdr will show you when your agent needs you" for any agent other than pi.

Evidence:

- Works: with `HERDR_AGENT=pi` on the host command, pi is recognized in 3 to 6 s and its idle/working/done lifecycle was right in 26 prompts (52 transitions, none missed, no false idle; Q1, Q3). A script can start a sandboxed session in a pane, prompt it, wait for `done`, and read back (`drive.sh`, three identical end states, about 12 s; Q2). Detach and reattach lose nothing (Q4). The footprint is one binary and an offline-capable server whose two phone-home checks can be disabled (Q6). Nothing required widening the sandbox.
- Does not work or is unproven for a general layer: no recognition without a host-side hint (Q1), and a repo directory named after an agent produces a false positive; `idle` is also what a login menu, an unconfigured agent and a failed provider call read as (Q1, Q3); `agent prompt --wait` returns before the work happens (Q2); herdr's own integrations cannot reach the sandbox and cannot be made to without handing the agent herdr's control socket (Q5), so detection stays screen-based; a pane close or herdr restart leaves the sandbox container running and orphaned (Q1 side note, Q4).

Why not the other two choices. "Optional interface layer" for all users needs the `blocked` state to be trustworthy for agents that ask for approval, and nothing here observed `blocked`. "Drop it" ignores a working, offline-capable, scriptable view of many panes that costs the sandbox nothing. The build workflow is the one place where the agent is known (pi), the operator is a maintainer who can tolerate a launch wrapper, and the `idle`-versus-`done` ambiguity is handled by the driver rather than a user.

What it implies:

- For `pitches/archive/byo-cli-coding-agent.md`: do not make herdr part of its definition of a supported agent or a dependency, and do not promise state reporting for non-pi agents. What the BYO pitch will need from this spike: each agent descriptor must be able to name the agent for the host-side `HERDR_AGENT` hint (pure host-side string, no sandbox change); non-pi agents arrive unauthenticated (Shotgun forwards nothing for claude or codex), so a login story is a precondition for any herdr-visible state beyond `idle`; and the container must stop when the Shotgun process is hung up or its pane is closed, otherwise any herdr integration inherits the orphan problem (that one is a Shotgun lifecycle issue, independent of herdr). Do not add an env passthrough or socket mount to make herdr's integrations work: Q5 shows that is the whole control surface.
- For the build-workflow replacement: herdr panes running `shotgun ... -- pi` with the hint, driven with `agent wait --until done` (never `prompt --wait`) and reading results from screen text, can replace the view that the pi fleet gives today. It does not replace what the pi fleet gives that this spike did not exercise: structured sub-agent results, steering a running agent, model routing (all out of scope by the pitch's Rabbit Holes), and a concurrent-pane load test (only one pi pane was driven at a time). Cleaning containers on pane close is required before a long unattended run.
- For `lib/shotgun/paths.rb` (separate bug, not fixed here): add `.config/herdr` (and `.local/state/herdr`) to `Paths::PROTECTED_DIRS`, so a committed `.pi-sandbox` cannot ask for herdr's socket.

Not answered by this spike:

- claude and codex were never authenticated, so neither was driven with a real model call; their `working` and any approval state are untested.
- `blocked` was never observed for any agent (pi in the sandbox has no approvals), so whether an approval prompt reads `blocked`, `idle` or `working` is unknown. This is the question the recommendation is most conditional on.
- Everything was run on herdr 0.9.1. The latest stable is 0.9.5, whose release notes mention prefix-shortcut and codex-hook fixes; behavior, and the detection manifests (which update independently every 30 min), may differ.
- Closing a pane or restarting herdr leaves the container orphaned. Whether `podman attach` recovers it, and whether a Shotgun-side fix (stop the container on SIGHUP) closes the gap, was not tried.
- The contents of herdr's network requests (no packet capture was available), whether pi loads the forwarded extension inside the sandbox, and the other 15 integration targets.

## State left behind

- The `shotgun-spike` server was stopped (`H server stop`) and the session deleted (`herdr session delete shotgun-spike`); `herdr session list` then showed only the user's `default` session, running, and `pgrep` showed only its server. The extra `shotgun-spike-off` session used for Q6 was stopped and deleted too.
- `podman ps` is empty. `podman ps -a` shows three unrelated pre-existing exited containers (`fbi-default-tailscale`, `squad-podmantest-1`, `squad-podmantest-2`).
- Scratch files remain only in the session scratchpad and in the throwaway repos (`r0` still has `ok.txt` and `q5.txt`), none in this repo.
