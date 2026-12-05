# Machine-readable launch and session lifecycle

**Status:** built 2026-12-05 · **Priority:** P1 (gets the fleetd integration working; see [fleetd-integration-roadmap.md](../fleetd-integration-roadmap.md)) · **Where:** `exe/shotgun`, `lib/shotgun/session.rb`, `lib/shotgun/lifecycle.rb`, `lib/shotgun/runner.rb`

**Scenario:** a supervisor starts several sandboxes and needs to know which is which, whether each is still running, how it ended, and how to stop it. Today the answers are human-oriented output.

**Proposal:**
- JSON output on launch: session id, container id, volume name, branch name, profile, mounts, exit status.
- List sessions with their state; stop/kill by session id.
- Stable exit codes: approval needed, validation refused, podman failure, agent exited. The approval-needed code is shared with [headless-launch-mode.md](headless-launch-mode.md).
- The caller may supply the session id, so a supervisor can correlate sessions with its own records.

**Tests:** JSON shape and exit codes under `cli_*_test.rb`; a caller-supplied id appears in the volume name, branch name and listing; a duplicate id is refused.

**Open questions:**
- Who mints session ids. Caller-settable preferred, with Shotgun generating one when omitted.
- Whether stop/kill need to work on sessions started by an earlier shotgun process (needs durable state, not just the live process).

**Built (2026-12-05, `cycle/unattended-app-readiness`, roadmap item D4, lifecycle half).** Decisions:

- **Every launch is a session.** Not only git mode: each launch gets an id, a record under `~/.config/shotgun/sessions/<repo slug>/<id>.json` (`"git" => false` outside git mode; deliver, clean and the launch notice skip those) and the `shotgun.session=<id>` container label. The record is written once, after approval, with the lifecycle fields (profile, agent, image, container name, launcher pid, state volume, egress, masked count and paths, mounts).
- **Ids: caller-settable, Shotgun-generated otherwise.** `--session-id <id>`: 1-64 of `[A-Za-z0-9_-]`, starting with a letter or digit, no dots, so it is safe in a volume name, a branch name, a label and a file name. It is claimed atomically in a global index (`sessions/ids/<id>`, a symlink to the record) before the repo's record, so an id is unique across repos and `stop <id>` needs no repo. A taken id (any earlier session, ended ones included) is refused with exit 2; a generated id redraws its suffix as before. The container name stays random (`shotgun-<hex>`), so a caller's id can't collide with egress proxy names.
- **JSON goes to a file the supervisor names, never to the agent's streams.** `--events <path>` appends JSON lines (`launch`, `started`, `exit`; each with `event`, `schema` 1, `time`, `session_id`). Stdout, stderr and the TTY stay the agent's. `/dev/fd/<n>` passes a descriptor; podman inherits no descriptor beyond stdio. A path inside the repo is refused (the agent could forge events there). Refusals before launch emit only `exit`. Fields and event types are additive.
- **Exit statuses: pass-through, disambiguated by a reason.** The agent's status passes through (interactive users keep `shotgun repo -- make test` semantics); Shotgun's own are 2 refused (usage, validation, declined approval, taken id), 3 launch failed (podman missing or failing, including `podman run`'s own 125, or the record unwritable) and 75 headless approval required (kept from [headless-launch-mode.md](headless-launch-mode.md)). Because an agent may exit 2, 3 or 75 itself, the `exit` record's `reason` is the unambiguous answer: `agent_exited`, `stopped`, `killed`, `interrupted`, `approval_required`, `refused`, `launch_failed`, `dry_run`. It is in the event stream and in `<id>.exit` (shown by `shotgun sessions --json`). An agent's own 125 reads as `launch_failed`: podman reports both the same way.
- **Stop/kill work across processes, from durable state.** States are derived, never written as "running": podman's label (running), `<id>.exit` (ended), the launcher's pid (starting), `delivered` (git mode). `shotgun stop|kill <id>` writes `<id>.stop` first (a launcher that hasn't started its container then never does, and reports `stopped`/`killed`), then `podman stop --time 5` or `podman kill --signal KILL` by label, then waits for the launcher's exit record. A live launcher cleans up as on any exit; when the launcher is gone (SIGKILLed) `stop` removes the egress proxy and network itself and writes the exit record (status null). Stopping an ended session exits 0. The volume stays for `deliver`.

**Limits:** records (and their ids) accumulate, dry runs included, until a cleanup exists (D8); a SIGKILLed launcher leaves no exit record and its `events` stream simply ends; pid liveness can be fooled by pid reuse (the exit record still wins); the "started" event means podman created the container, not that the agent is ready; the git-topology review after a session only runs in the launcher, so a stop of an orphaned session skips it. Agent state inside a session (working/blocked/done) is not part of this: the herdr state broker ([pitches/herdr-state-broker.md](../../pitches/herdr-state-broker.md)) builds on these session ids and can add its own event type to the same stream.

**Tests:** `test/shotgun/cli_lifecycle_test.rb` (event shape, pass-through and 2/3/75 codes, duplicate and malformed ids, events refused inside the repo, caller id in the git volume, branch and listing, listing states, stop/kill of an orphan and of a live launcher, stop before start), `lifecycle_test.rb`, `session_test.rb`, `plan_test.rb`, and `lifecycle_integration_test.rb` (real podman: another process lists and stops a live `--egress` session; kill after the launcher was SIGKILLed removes the container, proxy and network).
