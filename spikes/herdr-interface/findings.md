# Herdr as the interface layer: spike findings

Spike for `pitches/herdr-interface-spike.md`. Everything here was observed on 2026-10-23 with the commands shown. Nothing was run against a real repo.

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

Verdict: pi's lifecycle (idle/working/done) is reliable in this run; `idle` as "ready for input" is not (menus and errors read `idle`); approval detection is unverified.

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

Not tested: `herdr update --handoff`, an unclean server kill, a host reboot, the `default` session (never touched), `herdr agent attach --takeover`.

## Left running / for slice 03

- Spike herdr server `shotgun-spike`: running, one workspace `w8 claude-hint` whose pane is now a plain shell (its claude container was stopped by hand). No sandbox containers running (`podman ps` empty).
- "After" config snapshot: run `bash <scratchpad>/herdr-spike/snapshot.sh <outdir>` (uncommitted helper from slice 01) and diff against `host-config-before/manifest.txt`, filtering the user's own live agents' writes. Then stop the spike server (`herdr --session shotgun-spike server stop`, with `HERDR_*` unset) and `herdr session delete shotgun-spike` if it should be removed.
