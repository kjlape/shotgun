# Architecture

Shotgun turns a repo directory into a description of the sandbox it may have (`Sandbox`), hands that to a sandbox backend, and runs it. The backend (`Backend`) is chosen on the host (`--backend`, default podman, the only one today), checked for availability, restricted by `--allow-backends`, checked against the guarantees the launch needs (`Backend::Guarantees`), and turns the description into its own launch (`render`: for Podman, one `podman run …` argv). Every later step on a session (running it, stop, kill, deliver, clean) goes through the backend that started it. Almost everything is pure functions that build argv arrays. Only `Runner`, `GitTopology` (it reads the workspace's git metadata), `Approval` (it prompts and writes a file), `Images` (podman pull/build for a `.pi-sandbox` image/containerfile), `GitDir.guards` (it creates missing hooks/config), the `Session` store, `Lifecycle` (exit and stop files next to the records, `podman ps|stop|kill`, the `--events` file), `StateBroker` (the agent-state FIFO and its reader thread, and herdr's socket from the host), `Deliver` (host git and podman, for `shotgun deliver`), `Clean.execute` (podman and the session store, for `shotgun clean`) and the Podman backend's own methods that delegate to them (`Backend::Podman.availability` runs `podman --version`) touch the outside world.

## Launch pipeline

`exe/shotgun` (the `Shotgun::CLI` module lives there, not in `lib/`) parses args, resolves the backend, and calls `Plan.for(repo, args, backend:)`. `Plan.for` in `lib/shotgun/plan.rb` is the whole pipeline in order:

```
(CLI, before Plan.for)
Backend.fetch!           --backend name → backend module (unknown → exit 2,
                         `unknown backend "X" (available: podman)`)
Backend.restrict!        --allow-backends: refuse a backend outside the
                         supervisor's set (Refused "backend_not_allowed")
Backend.available!       backend.availability (`podman --version`); can't
                         run here → Unavailable, exit 3, before any prompt,
                         build or record (skipped under SHOTGUN_NO_LAUNCH)
(Plan.for)
Session.validate_id!     a --session-id: charset/length, then refused when
  / taken?               any session (any repo) has it; else Session.id
                         (git mode, later: also when Session.branch_taken?,
                         the repo still has shotgun/<id>)
Scan.repo_facts          repo files → RepoFacts (has_compose_file, has_gui_markers)
Paths.validate_repo      refuse /, $HOME, home ancestors, protected paths
GitTopology.verify!      refuse a commondir redirect in the repo's git dir
                         (file reads only; git mode too)
Override.load            parse ./.pi-sandbox (TOML: profile, paths, git,
                         image, containerfile, mask, unmask, [egress], agent,
                         [limits], signing)
Profile.detect           RepoFacts → "repo" | "compose" | "gui" | "gui-compose"
Profile.narrowing!       --profile: refuse one that gains a grant over the
                         detected profile (Refused "profile_widening", exit 2)
Override.resolve         --profile wins over a pinned profile, which wins
                         over detection; git mode (git = true or --git) off
                         the repo profile is refused ("git_needs_repo_profile")
Profile.restrict!        --allow-profiles: refuse a resolved profile outside
                         the supervisor's set (Profile::NotAllowed, exit 2)
Paths.expand_and_validate  vet .pi-sandbox paths (repo-relative or ~/.dotdir only)
Signing.load             signing = true only: the agent key from Shotgun's
  (signing_key!)         store; missing or expired → SigningRefused (exit 2,
                         never 75: it comes before Approval.request)
Mask.resolve             one walk of the repo: secret files (.env, master.key,
                         `mask` patterns, minus approved `unmask`) to cover
Agent.fetch              the coding agent: --agent, else .pi-sandbox `agent`,
                         else pi (Agent::BUILTIN)
Egress.resolve           the egress allowlist (--egress wins over [egress]),
                         or open, plus the agent's hosts; names the
                         per-launch network
Limits.resolve           memory/CPU/pids limits: --memory/--cpus/--pids-limit
                         win, .pi-sandbox [limits] only lowers (capped), else
                         host-sized defaults (Limits.host)
Guarantees.required      the guarantees this launch needs (D3–D6: always
  / .check!              repo-only writes, no host env, isolation; the rest
                         by profile, git, masks, egress, set limits, image
                         key, signing) → refuse what the backend doesn't
                         keep (Refused "backend_lacks_guarantee", exit 2)
Approval.request         what .pi-sandbox asks for beyond detection and the
                         host's --git/--profile (or nil;
                         `unmask` patterns and, under --egress, [egress]
                         hosts beyond the built-in list are part of it, and
                         a .pi-sandbox agent other than pi without --agent,
                         and signing = true);
                         a containerfile grant rides with its exact-bytes
                         snapshot (Images.snapshot)
Paths.mounts             ~/… entries → bind mounts under /home/dev
Harness.forwarding       the chosen agent's vetted config → read-only mounts;
                         Claude Code's settings.json as a filtered copy
                         (Harness.claude_settings → Plan#session_files)
Mask.place_overlays      a writable session file for each Claude local
                         settings file masked (→ Plan#session_files)
Agent.command            pi: args untouched; others: default command or args
                         behind a wrapper (binary check, setup, exec); with
                         the agent-state channel on, the agent's state_flags
                         (claude --settings, pi -e) after its binary
Paths.mask_source        the vetted empty file overlays bind (only when a
                         file is masked read-only)
GitDir.mount / .guards   worktree common dir; read-only hooks/config/hooksPath
  (git = true or --git: GitDir.mount under /host, read-only; no guards;
   Session.new_record, GitDir.head/identity, Session.setup_command;
   with signing the key's name/email replace GitDir.identity and
   setup_command gets signing: {key_path: backend.key_transport.key_path(id)};
   otherwise Session.workspace_record)
→ Sandbox::Spec           the backend-neutral description: workspace (repo,
                            or git mode's /host + workspace handle), Binds
                            (host, at, mode, origin), masks, egress policy,
                            limits, agent, state dir, signing, nested engine,
                            gui, command, and image (a Podman-only option)
→ backend.render(spec)    Podman: Sandbox → RepoLaunch → Launch /
                            ComposeLaunch / GUILaunch by what it grants (every
                            argv labelled shotgun.session=<id>)
  (state = true: Paths.state_dir_path(id) → StateBroker.args, the session's
   agent-state dir read-only at /opt/shotgun/state, in the base argv)
  (signing: render asks key_transport.args(id) → RepoLaunch#key_args, after
   Agent.args: the --secret flag that mounts the key copy)
→ backend.mounts_report   what argv mounts, for the record and events
                            (Podman: Lifecycle.mounts; mask overlays,
                            writable session files included, are counted,
                            not listed)
→ summary lines           (+ the "backend: podman (rootless)" line after the
                            profile line; backend.engine_summary_lines and
                            state_summary_line; Session.pending_counts notice: ended, undelivered
                            sessions, held-back ones listed apart; silent when podman can't be asked;
                            signing: the key line, and the open-egress note
                            when the allowlist is off)
```

The CLI then runs `Approval.check` (a saved approval, `--yolo`, or a y/N prompt — for the `.pi-sandbox` request and for a detected profile wider than the one the repo last launched with, `Plan#profile_change`), prints the summary, and — unless `SHOTGUN_NO_LAUNCH` — has the backend prepare the image (`backend.prepare_image`; Podman pulls a named `image` with `Images.ensure_pulled` or builds the granted `containerfile` (`Images.build`: it rechecks the approved bytes immediately before podman runs and feeds podman a private 0600 copy of them, so bytes approved are bytes built, then verifies the built image's user, uid/gid, workdir and entrypoint by its immutable ID — `Images.verify` — and the launch argv runs that ID in place of the tag), writes the session record (every launch; see below), brings up the session's resources (`backend.with_session_resources`; Podman: the signing key copy, then, with the egress allowlist on, the internal network and the proxy, `Egress.start`, which first sweeps leftovers of killed launches, and pins the proxy's address into argv), and calls `backend.run(argv)` (Podman: `Runner.run`); the resources are removed in an `ensure` afterwards (`Egress.stop` also prints the hosts the proxy refused). Outside git mode it takes a `GitTopology.snapshot` of the workspace's git metadata right before `backend.run` and, once the session ends, prints `GitTopology.warning_lines` for anything new, changed or redirected (`GitTopology.review`). A built tag is never pulled; the dry run (`SHOTGUN_NO_LAUNCH=1`) skips the pull/build entirely while keeping the approval check. `shotgun --help`/`-h`/`help` prints the usage line and exits 0; there is no `--plan` flag.

## Session lifecycle (`--session-id`, `--events`, `sessions`, `stop`, `kill`)

Every launch is a session. After approval and the image build, `CLI.launch_plan` asks the backend for the sandbox's name (`backend.sandbox_name`; Podman: `Runner.container_name`), merges `Lifecycle.launch_fields` (profile, agent, image, container, launcher pid, egress, masked count, mounts, and the `backend` object `{"name", "sandbox", "workspace"}` from `backend.record`; the Podman keys `container`, `volume` and `state_volume` stay as they were) into the plan's record and claims it with `Session.claim`: first a symlink `~/.config/shotgun/sessions/ids/<id>` (atomic, so an id is unique across repos and `stop <id>` finds it without a scan), then `<repo slug>/<id>.json`. A generated id that clashes is redrawn; a `--session-id` is refused (`Session::Taken`, exit 2), in git mode also when the repo still has its `shotgun/<id>` branch (`Session.branch_taken?`: the record and link may be pruned by `clean`, the delivered branch is not). The record is written once; deliver alone later adds `delivered`/`held_back` to git-mode records. `Session.all` (deliver, the launch notice) skips workspace records (`"git" => false`); `Session.records`/`records_everywhere` list both.

```
launch_plan       backend.prepare_image → backend.sandbox_name → claim →
                  "launch" event
run_session       with_session_files { backend.with_session_resources {
                  <id>.stop present? → "stopped"/"killed", no container;
                  else attended_run } }
                  → <id>.exit (first writer wins) → "exit" event
with_session_files  Plan#session_files, not a dry run: Paths.session_files
                  writes them under the claimed id
                  (~/.local/state/shotgun/session-files/<id>/, 0600; argv
                  binds each one) → block → removed in an ensure. Shotgun's
                  own host paths, like the agent-state dir: the CLI makes
                  them, not the backend
with_session_     Podman, not a dry run: key copy first, then egress.
  resources       Signing plans: KeyTransport.with_session
                  (backend.key_transport, claimed id, plan.signing):
                  Signing.load again; gone → SigningRefused
                  signing_key_missing, another fingerprint →
                  signing_key_changed, past its expiry →
                  signing_key_expired, unreadable key.json →
                  signing_key_malformed (exit 2, recorded as a refused exit,
                  nothing created); else read the key bytes → prepare (stale
                  same-named secret removed, podman secret create, bytes on
                  stdin) → block → teardown in an ensure (warns, never
                  raises). Egress on: Egress.start → Egress.pin → block →
                  Egress.stop in an ensure
attended_run      backend.run(name:, cidfile:) (Podman: Runner.run) with a
                  watcher thread that emits "started" once podman writes the
                  cidfile; backend.classify(status, stop request,
                  interrupted) (Podman: Lifecycle.classify)
```

Signing key transport (`KeyTransport`, [pitches/archive/agent-commit-signing.md](../pitches/agent-commit-signing.md)) is the extension point for how the agent key reaches a session, one implementation per sandbox backend, which names its own (`backend.key_transport`; Podman's is `PodmanSecret`). `Plan`, the Podman backend (`with_session_resources`, `cleanup_after_lost_launcher`), the CLI's clean and signing sweep, and `Clean` reach it only through a backend and call only the contract in `lib/shotgun/key_transport.rb`: `key_path(id)` and `args(id)` (pure, so planning can name the in-container path and the run flags, and `Session.swap_id` renames them with the rest of argv when an id is redrawn), `prepare(id, key_bytes, podman:)` (make the transient copy from the private key's bytes, replacing a same-named leftover; raises), `teardown(id, podman:)` (idempotent, never raises, returns warning lines), `list(podman:)` (every copy, id → handle, for `clean`) and `remove(handle, podman:)`. A backend never reads Shotgun's store: `with_session(transport, id, key, repo:)` re-loads it, refuses (`SigningRefused`) unless it still holds the planned `Signing::Key`, and passes the bytes to `prepare`. `PodmanSecret` holds the copy as a podman secret (`podman secret create` from stdin, mounted with `--secret …,type=mount,target=/run/secrets/shotgun-signing-<id>,uid=65535,gid=65535,mode=0400`). While a secret exists, podman's file driver keeps the key base64-encoded in a 0600 `~/.local/share/containers/storage/secrets/filedriver/secretsdata.json` (a protected path), which is why teardown runs on every way a session ends and `clean` sweeps leftovers. A new backend implements the same six functions, returns its module from `key_transport`, and keeps the invariant below; nothing else changes.

Agent state (`StateBroker`, [pitches/archive/herdr-state-broker.md](../pitches/herdr-state-broker.md)): `launch_command` turns the channel on when `--events` is given or the launcher runs in a herdr pane (`StateBroker::Herdr.detect`: `HERDR_ENV=1`, `HERDR_SOCKET_PATH`, `HERDR_PANE_ID`). `attended_run` calls `open_state` before podman runs: `Paths.state_dir(id)` creates and vets `~/.local/state/shotgun/agent-state/<id>/`, `StateBroker.open` writes the reporter, the agents' hook files and the FIFO, and a reader thread turns FIFO lines into states (`Lines`: three words, 16 bytes max) under a coalescing rate limit (`Limiter`, one transition per 0.2 s), handing each to the sinks: a `state` event, and `Herdr::Reporter` (`pane.report_agent` for the launching pane). `close` (after the container ends, before `exit`) flushes the latest state, releases the pane (`pane.release_agent`) and removes the dir; `shotgun stop` removes a SIGKILLed launcher's dir. `approve` reports Shotgun's own y/N wait as `blocked` (`Approval.check(waiting:)`), and a headless approval-required exit is preceded by a `blocked` state event.

`Lifecycle::Events` writes the `--events` file (JSON lines, flushed, thread-safe; refused inside the repo). Exit statuses: the agent's own, passed through, or 2 refused, 3 launch failed (podman run's 125 included), 75 approval required; the exit record's `reason` (`agent_exited`, `stopped`, `killed`, `interrupted`, `approval_required`, `refused`, `launch_failed`, `dry_run`) tells an agent's 2 from Shotgun's.

State is never written as "running": `Lifecycle.state` derives it from the running ids (`Session.running_ids`, the union of every registered backend's `running_session_ids`; Podman's asks `podman ps` for the label), the `.exit` file and the launcher's pid (`running`, `starting`, `ended`, `delivered`, `unknown`). `shotgun sessions` shows each session's backend in its BACKEND column (`Backend.name_of`: a record without a `backend` object ran on podman, D8; records are never rewritten). `shotgun stop|kill <id>` (`CLI.stop`) resolves the session's backend by name (`Backend.for_session!`, which never asks the engine: an unknown name is refused with exit 2 and D9's message, and a missing engine shows on the first real call, exit 3), writes `<id>.stop` first (a launcher that hasn't started its container won't), signals the session's sandboxes through that backend (`backend.live_handles` and `backend.signal`; Podman: the labelled containers, `podman stop --time 5` or `podman kill --signal KILL`), and waits for the launcher's exit record (a launcher still alive after `LAUNCHER_WAIT` is left to finish: stop reports the request and touches nothing else); when the launcher is gone it has the backend remove what the launcher would have (`cleanup_session` → `backend.cleanup_after_lost_launcher`; Podman: the signing key copy through its key transport's `teardown`, then the egress proxy and network with `Egress.stop`), removes the agent-state and session files dirs (Shotgun's own host paths, not the backend's), and writes the exit record with no status, the container id it stopped (if any) and `launcher_gone`.

## Cleanup (`shotgun clean`, `deliver --clean`)

Host-side only. Every podman step goes through the session's backend, resolved by name (`Backend.for_session!`); a session whose backend this Shotgun doesn't have, or whose engine turns out missing, is refused with D9's message and left untouched, the rest go on, and the run exits 2. `CLI.clean` resolves a scope (a repo's records, one `--session`, or `--everywhere`'s `Session.records_everywhere`), asks once for running ids, and builds a `Clean::Entry` per record (record, dir, `Lifecycle.read_exit`, `Lifecycle.state`). `Clean.plan` is pure: per session, nothing when it is `running`/`starting`/`unknown`; else its volume when delivered or never started (`Clean.never_started?`: no container id in the launcher's own record; never one `stop` wrote with `launcher_gone`) or under `--all`; its egress network if it still exists (`backend.network_exists?`); its signing key copy (`backend.key_transport.list`); its agent-state dir; its session files; and its record (with `.exit`, `.stop`, index link) once nothing of it is kept. For an undelivered volume (kept, or removed by `--all`) `CLI.clean_branches_probe` asks `SessionRefs.list`, which runs `Deliver.check_clone` and then `git ls-remote --symref` through the same wrapped `upload-pack --strict` as delivery (no objects copied, nothing written to the host repo), and `Clean.other_branches` keeps every branch except `HEAD`'s whose tip isn't the session's base; `Clean.listing` prints them as `other branches: <names>` (`could not be read` on any failure). `Action#branches` is not in `--json`. `--everywhere` adds `orphan_state_dirs` (session files too), `orphan_secrets` (key copies no record names), `dangling_index`, the backend's `orphan_networks` (Podman: `Egress.sweepable`) and `image_plan` (per-repo tags from `backend.image_tags`: `known_tags` from records and the approval store). The CLI lists the plan (or `--dry-run`/`--json`), gets consent (a terminal y/N; `--yes` for the safe set; undelivered volumes always need the terminal), and the backend runs it in `ORDER` (`backend.execute_cleanup`; Podman: `Clean.execute`; volume before record, so a failed volume keeps its record). Removals are by exact name or by a path checked to sit where Shotgun puts it (`remove_record`, `remove_state_dir`); tags go by `podman untag <tag> <tag>`. `deliver --clean` (`CLI.clean_delivered`) removes the workspaces (`backend.remove_workspaces`; Podman: the volumes), agent-state dirs and session files of the sessions that deliver run marked delivered.

## Delivery (`shotgun deliver`)

Host-side only, never inside a sandbox. Each session is delivered through the backend it was started on (`Backend.for_session!`): its workspace is located with `backend.workspace_path` and read with `backend.workspace_reader` (Podman: `Deliver.mountpoint` and `Deliver::UNSHARE`), one `Deliver.prepare` per backend. `CLI.deliver` in `exe/shotgun`:

```
Paths.validate_repo
Session.all → undelivered
Backend.for_session!     each undelivered record's backend, by name; an
                         unknown one → D9's refusal, left pending
→ Session.pending(running: Session.running_ids)
                         minus Lifecycle.state "starting" (launcher alive, no
                         exit record: its volume may not exist yet)
Deliver.prepare          phase 1, no branches:
  preflight              every session first: volume mountpoint (gone → no
                         check), check_clone, WorkspaceStatus.dirty?; a dirty
                         or uninspectable session becomes a Problem in the
                         caller's `held` collector and is held back whole
                         (never fetched, never marked delivered); the clean
                         ones go on
  per session            one fetch: clone HEAD and refs/heads/* into the
                         namespace refs/shotgun-deliver/<id>-<pid>/{HEAD,heads/*}
                         (if it fails, e.g. one broken branch ref, HEAD
                         alone the same way → Item#branches_unread: no
                         extras or skipped count, never empty, never marked
                         delivered; whatever HEAD has still lands, the CLI
                         prints Deliver.unread_line under its row and
                         Deliver.unread_failure on stderr, and exits 2),
                         count base..HEAD (gone → empty), Deliver.extras:
                         other branches with commits not reachable from
                         HEAD or base → Item#extras as shotgun/<id>-<name>
                         (0 on HEAD and no extras → empty, unless its
                         branches went unread; 0 on HEAD with extras → an
                         Item with review: false: no shotgun/<id>, only the
                         extras, delivered as usual), Deliver.skipped,
                         tip subject,
                         refuse a shotgun/<id> or shotgun/<id>-<name>
                         elsewhere or a name git refuses; a record
                         with "signing": Deliver.signatures checks base..HEAD
                         and each extra's tip ^HEAD ^base (Extra#signatures,
                         shown on its also_kept_line) on the host (git log %G?/%GF against a 0600
                         allowed-signers file built from the record's public
                         key) → agent/unsigned/other, or [:unchecked, reason]
                         when the host can't verify or the 60s timeout
                         (one budget per session, shared by HEAD and
                         every extra) kills git's process group (never fails or holds
                         back; label "signatures not checked (<reason>)",
                         record "signatures":
                         {"unchecked": reason}); with a
                         `failures` collector a failing session is isolated
                         (its temp namespace removed, one line collected, the
                         rest still prepare); without one the first error
                         removes every temp namespace and raises
  held back              CLI prints Deliver.held_back_lines after the footer
                         and exits 2; they stay pending, and only a
                         `held_back` hint is added to their record (the
                         launch notice words them apart)
empty sessions           no commits on any branch: marked delivered silently
                         (HEAD at base but extras: an Item with review: false,
                         no shotgun/<id>, only the extras)
Deliver.create_branches  phase 2: update-ref shotgun/<id> <sha> "" (must not
                         exist), then each extra the same way (already at
                         <sha> counts as landed); mark a record delivered
                         only once all its branches exist (with its
                         "signatures" counts when checked), printing
                         Deliver.line and an also_kept_line per extra; a
                         branch that fails to land fails its session (what
                         landed stays), the rest still land, and the CLI
                         exits 2 naming the failures
```

Rootless podman keeps a volume under `volumes/<name>/`, a 0700 dir owned by a subordinate uid, so the host user can't even stat the clone. Only the reading side enters podman's user namespace: `check_clone` and `WorkspaceStatus` run their application-owned scripts under `podman unshare`, and the fetch passes `--upload-pack 'podman unshare git upload-pack --strict'`. The fetching git runs as the plain host user, so every object and ref it writes into the host repo keeps the user's ownership. Tests pass `wrap: []` and a plain directory instead.

`WorkspaceStatus.dirty?` never runs git against the clone's own git dir. Within one `podman unshare` call it builds a temporary git dir outside the session's metadata, copies in only inert data (HEAD, refs, index, local excludes and attributes), borrows the clone's objects through an alternates line, writes its own config with a short allowlist of comparison settings read from the clone's config as data, and runs `status`/`diff-index` with an explicit work tree, no system or global config and no helpers; it removes the temp dir before exiting. Includes, filter drivers, unknown extensions and similar settings make it fail, and `Deliver.preflight` turns any failure into an inspection error, never a clean result. `podman unshare` grants file access, not isolation, which is why everything it runs is shotgun's own code.

## Files

| File | Responsibility | Edit when… |
|---|---|---|
| `exe/shotgun` | CLI dispatch: `detect`, `run`, `deliver` (and `--clean`), `clean` (scopes, consent, `--json`), `scaffold`, `signing` (`create`/`status`/`remove`), `sessions`, `stop`, `kill`, `backends`, `--help`, default launch, `--yolo`, `--headless`, `--egress`, `--agent`, `--git`, `--profile`, `--session-id`, `--events`, `--allow-profiles`, `--backend`, `--allow-backends`, `--memory`/`--cpus`/`--pids-limit`, exit codes (the agent's own, or 2 usage/refusal/failed delivery, 3 launch failure, 75 headless launch needs approval) | adding flags or subcommands |
| `lib/shotgun.rb` | require list | adding a module |
| `lib/shotgun/plan.rb` | pipeline orchestration and summary text; builds the `Sandbox::Spec` and calls `backend.render` | adding a pipeline step or summary line |
| `lib/shotgun/backend.rb` | the backend registry: `DEFAULT`, `GUARANTEES` (the 12 guarantee ids and their phrases, D3), `fetch!` (`--backend`), `available!`, `name_of` (a record without `backend` is podman), `for_session!` (a session's backend by name, never probing; D9's refusal for an unknown one), `unavailable_session`, `allowed`/`restrict!` (`--allow-backends`), `listing` (`shotgun backends`) | adding a backend or a guarantee |
| `lib/shotgun/backend/guarantees.rb` | `required` (which guarantees a resolved launch needs, D4–D6) and `check!` (the `backend_lacks_guarantee` refusal and its wording) | changing when a guarantee is required |
| `lib/shotgun/backend/podman.rb` | the Podman backend's identity (`NAME`, `MODE`, `label`), `availability` (`podman --version`), `guarantees` (all 12), `key_transport` (`PodmanSecret`), `record` (the `backend` object) | changing what Podman declares |
| `lib/shotgun/backend/podman/render.rb` | `render` (Sandbox → `RepoLaunch` → `Launch`/`ComposeLaunch`/`GUILaunch`), `engine_summary_lines`, `state_summary_line`, `mounts_report` | changing how a Sandbox becomes podman argv |
| `lib/shotgun/backend/podman/run.rb` | `sandbox_name`, `prepare_image` (pull or build and pin the image id), `with_session_resources` (key copy, then egress), `run` (`Runner.run`), `classify`, `launch_failed_message` | changing what happens around `podman run` |
| `lib/shotgun/backend/podman/processes.rb` | `running_session_ids` (`podman ps` by label), `live_handles`, `signal` (stop/kill), `cleanup_after_lost_launcher` (key copy, egress) | changing how sessions are found or ended |
| `lib/shotgun/backend/podman/workspace.rb` | the git-mode workspace (the session volume: `workspace_handle`, `workspace_path`, `workspace_reader`, `workspace_exists?`, `remove_workspaces`), `network_exists?`, `orphan_networks`, `image_tags`, `engine_missing?`, `execute_cleanup` | changing how deliver and clean reach podman |
| `lib/shotgun/sandbox.rb` | the backend-neutral description of a sandbox: `LAYOUT` (the shared in-sandbox paths, D10), `Bind` (host, at, mode, origin), `Workspace`, `Spec`, `binds` | changing what a sandbox may reach (then every backend's `render`) |
| `lib/shotgun/scan.rb` | detection heuristics: compose file names, GUI deps, `.desktop`, bundle and flatpak markers | changing what triggers a profile |
| `lib/shotgun/profile.rb` | `PROFILES`, `RepoFacts`, the facts → profile mapping, `GRANTS` (what makes a profile change "wider"), `allowed`/`restrict!` (`--allow-profiles`), `narrowing!` (`--profile`) | adding a profile |
| `lib/shotgun/override.rb` | `.pi-sandbox` parsing and validation | adding an override key |
| `lib/shotgun/paths.rb` | **security core:** home/protected checks, whitelist expansion, `PROTECTED_DIRS`, `mask_source` (the empty overlay file's checks), `state_dir` (the agent-state dir's checks, never holding herdr's socket), `session_files` (the same checks for the session's own 0600 files) | changing anything a mount can reach |
| `lib/shotgun/mask.rb` | secret masking: `DEFAULTS`/`DEFAULT_EXCEPTIONS`, pattern matching, the launch-time walk (`resolve`), overlay argv (`args`: read-only empty-file bind, read-only tmpfs for dirs, a writable session file for `WRITABLE_DEFAULTS`, placed by `place_overlays`) and summary lines | changing what counts as a secret or how it is covered |
| `lib/shotgun/egress.rb` | the opt-in egress allowlist: `[egress]` validation, `DEFAULT_HOSTS`, `resolve` (flag vs `.pi-sandbox`, `Policy#grants`), sandbox argv (`args`: internal network, `--dns 127.0.0.1`, proxy variables) and `pin`, summary lines, proxy lifecycle (`start`/`stop`/`sweep`) | changing what the sandbox can reach over the network |
| `lib/shotgun/limits.rb` | resource limits: host-sized defaults (`host`, `defaults`), value parsing, `[limits]` validation, `resolve` (flags win, `.pi-sandbox` capped), `args` (`--memory`/`--memory-swap`/`--cpus`/`--pids-limit`, and `BASH_ENV`, which raises every bash's OOM score above the agent's), summary line and record hash | changing how the sandbox's resources are bounded |
| `container/egress-proxy.mjs` | the allowlist proxy (CONNECT and plain http, one checked request per http connection with the URL's Host, ports 443/80, resolved-address checks), run with node from the default image beside the sandbox | changing how the allowlist is enforced |
| `lib/shotgun/signing.rb` | the agent signing key: Shotgun's store under `~/.local/share/shotgun/signing/` (a `PROTECTED_DIRS` entry; 0700 dir, 0600 key, `key.json`), `create` (host `ssh-keygen`), `load`, `remove`, `parse_expires`, `Key` (expiry, short fingerprint, summary, `to_record` for the session record) | changing the agent key or its store |
| `lib/shotgun/key_transport.rb` | how the key reaches a session: the transport contract (`key_path`, `args`, `prepare`, `teardown`, `list`, `remove`), `with_session` (re-check the planned key, prepare, yield, teardown in an ensure); each backend names its implementation (`key_transport`) | adding a backend's way of handing in the key |
| `lib/shotgun/key_transport/podman_secret.rb` | the podman transport: a `shotgun-signing-<id>` secret per session, created from stdin, mounted 0400 at `/run/secrets/shotgun-signing-<id>` (uid/gid 65535), found by name prefix for `clean` | changing how podman holds the key copy |
| `lib/shotgun/approval.rb` | approval requests, profile changes since the last launch, the prompt, the `~/.config/shotgun/approvals.json` store | changing what needs user consent |
| `lib/shotgun/agent.rb` | the built-in agents (pi, Claude Code, Codex) as data: default command, binary, session-only home (`--tmpfs …,U`), env, egress hosts, in-sandbox setup; `command` (the wrapper) and `args` | adding or changing an agent |
| `lib/shotgun/harness.rb` | per-agent vetted lists of host config forwarded read-only (with audit notes); the filter over Claude Code's `settings.json` (`claude_settings`, `CLAUDE_ENV`, `CLAUDE_HELPERS`) | forwarding new agent config |
| `lib/shotgun/images.rb` | `.pi-sandbox` `image`/`containerfile`: `ensure_pulled` (named image, pulled if missing), `repo_image` (deterministic per-repo tag), `snapshot`/`digest`/`validate_contract` (the text preflight of the image contract, heredoc bodies skipped), `build` (rechecks approved bytes, builds via a 0600 tempfile copy, returns the built image ID from `--iidfile`), `verify` (the built image's metadata plus a sealed probe container: no mounts, no network, no capabilities) | changing image naming, the contract check, or podman build/pull |
| `lib/shotgun/images/containerfile.rb` | `Images::Containerfile`: the text side of a recipe: `instructions` (the approval list, continuations and `# escape=` as podman reads them), `digest`, `validate_contract` (stage-aware, heredoc bodies skipped, exec-form entrypoint only), `contract_user?` | changing how a recipe is read or the text preflight |
| `lib/shotgun/images/diff.rb` | `Images::Diff`: the `+`/`-` instruction diff, with elided context, that a changed containerfile's re-approval shows | changing the re-approval prompt |
| `lib/shotgun/images/verify.rb` | `Images::Verify`: the built-image contract check: `podman image inspect` (user, workdir, exact entrypoint) and a sealed probe container (`PROBE_FLAGS`: no mounts, no network, no capabilities, read-only, timed out) for uid/gid, name and an executable entrypoint | changing what a built image must prove |
| `lib/shotgun/git_dir.rb` | linked-worktree common-dir mount; read-only hooks/config/hooksPath guards | git-related escapes |
| `lib/shotgun/git_topology.rb` | host-side git checks by file reads: `verify!` refuses commondir redirects before launch; `snapshot`/`review`/`warning_lines` name `.git` entries, bare repos, submodule git dirs and redirects a session created | git escapes a mount can't pin (paths that don't exist yet) |
| `lib/shotgun/scaffold.rb` | `shotgun scaffold`: the contract-correct starting Containerfile (companion files embedded base64 in one template) and the line-preserving `.pi-sandbox` edit | changing the scaffolded recipe or its config edit |
| `lib/shotgun/launch.rb` | base `repo` argv: keep-id userns, `/workspace`, state volume, secret overlays (`/host` in git mode), egress, resource limits, `-i`/`-t` | changing base mounts or flags |
| `lib/shotgun/compose_launch.rb` | nested-engine argv: uid/gid maps, fuse, tun, seccomp, `DOCKER_HOST`; `gui_compose_args` | nested Podman issues |
| `lib/shotgun/gui_launch.rb` | Wayland socket and optional X11 passthrough | GUI profile issues |
| `lib/shotgun/runner.rb` | spawns podman on the inherited TTY (no other descriptors) with `--name shotgun-<hex>` (picked by `Backend::Podman.sandbox_name` for the record) and an optional `--cidfile`; on SIGHUP/SIGTERM, or if podman dies from a signal, runs `podman stop` on that name so a closed terminal leaves no orphan (SIGKILL of shotgun cannot be caught); `SHOTGUN_NO_LAUNCH` test hook | process and signal handling |
| `lib/shotgun/session.rb` | every launch's session id (`validate_id!` for `--session-id`), host-side records under `~/.config/shotgun/sessions/` and their `ids/` index (`claim`, `find`, `taken?`); git mode's branch and volume names, pending/running sessions, the pre-agent clone script (and its signing config and `ssh-keygen` check) | changing sessions or delivery inputs |
| `lib/shotgun/state_broker.rb` | the agent-state channel: `STATES`, the reporter script, `args` (read-only state dir, `SHOTGUN_STATE`), the agents' hook files (`claude_settings`, `codex_hooks` with `CODEX_TRUST`, `PI_EXTENSION`), `Lines`/`Limiter`, the FIFO reader, `Herdr` (detect, request builders, best-effort client, `Reporter`) | changing what an agent can report or where it goes |
| `bin/record-codex-hook-trust` | re-records `CODEX_TRUST` from the image's Codex (its hook-trust hash isn't documented) | after changing `codex_hooks` or Codex's version |
| `lib/shotgun/lifecycle.rb` | the machine-readable lifecycle: `Events` (`--events`), `launch_fields`, `mounts`, exit codes and `classify`, `.exit`/`.stop` files, `state`, container lookup and `signal` for stop/kill | changing what a supervisor sees or can do |
| `lib/shotgun/deliver.rb` | `shotgun deliver`: clone redirect checks, per-session preflight (`Problem`, `held_back_lines`), fetch into temp refs through `podman unshare`, atomic `shotgun/<id>` branch creation, the signature verdict for signing sessions (`signatures`, `signature_label`), output lines | changing how agent commits reach the host |
| `lib/shotgun/session_refs.rb` | `SessionRefs.list`: a clone's branches and `HEAD` target via `ls-remote` through the vetted upload-pack, for `clean`'s other-branches note | changing what clean can read from a session clone |
| `lib/shotgun/clean.rb` | `shotgun clean`: the pure plan (`session_plan`, `plan`, `orphan_state_dirs`, `dangling_index`, `image_plan`, `known_tags`), `execute` (volume rm, egress stop, signing key copy removal, record/state-dir removal with path checks, `podman untag <tag> <tag>`), listing, confirm | changing what cleanup removes or keeps |
| `lib/shotgun/workspace_status.rb` | read-only uncommitted-work check of a session clone through a disposable trusted git dir, under `podman unshare` | changing what counts as uncommitted work |
| `lib/shotgun/version.rb` | `Shotgun::VERSION` | releasing |
| `lib/shotgun/slug.rb` | per-repo state volume name (`shotgun-<name>-<sha6>`) | — |
| `container/Containerfile` | agent image (`localhost/shotgun-agent:latest`): Alpine, podman, pi, Claude Code, Codex (pinned), `dev` user uid 65535 with bash as its shell (Codex runs tool commands in it, so they read `BASH_ENV`) | changing the sandbox userland |
| `container/{storage,containers}.conf` | nested engine: vfs storage, slirp4netns networking, nested containers at `oom_score_adj` 1000 | nested engine config |
| `container/entrypoint.sh` | starts the nested podman API socket and the healthcheck scheduler when `DOCKER_HOST` is set | — |
| `container/healthchecks.sh` | runs nested containers' healthchecks on their intervals (podman leaves that to systemd, which the sandbox lacks) | nested healthchecks |

## How profiles compose

This is how the Podman backend's `render` builds argv. Each profile layer inserts flags before the image name in the argv the layer below produced:

- `repo`: `Launch.podman_args`, with `Launch::HARDENING` (no capabilities, `no-new-privileges`)
- `compose`: `repo` with `--userns=keep-id` swapped for explicit `UID_MAPS` and without `Launch::HARDENING`, plus devices, seccomp/unmask, and `DOCKER_HOST`
- `gui`: `repo` plus the Wayland env and socket mount (`GUILaunch.extras`)
- `gui-compose`: `compose` plus the `gui` extras, deduplicated

Tests pin argv shape, so check flag ordering when you change these.

## Invariants (don't break these)

- The only read/write host mounts are the repo (`/workspace`, shared SELinux label `:z`), the named state volume (`/home/dev/.pi`), `~/.dotdir` paths the user approved, and the session's own overlays over Claude Code's local settings (`Paths.session_files`, deleted with the session). An agent's writable home (`/home/dev/.claude`, `/home/dev/.codex`) is a tmpfs, not a host path, and is gone when the session ends.
- In git mode the repo is bound read-only at `/host` and `/workspace` is a per-session named volume; nothing of the host repo is writable. The CLI writes every launch's session record after approval and before launch.
- Host git reads a session volume only after `Deliver.check_clone`, and in exactly two ways: `WorkspaceStatus` reads Git-visible workspace state through a trusted, configuration-isolated temp git dir (inside `podman unshare`, writing only its own temp files), and `git fetch` uses it as upload-pack's source (`--strict`). Everything written into the host repo is written by the host user; delivery creates branches with an empty old value, so it never moves an existing one, and no session volume is mounted anywhere new.
- No host container socket, ever. Compose talks only to the nested engine.
- herdr's control socket never reaches a sandbox: not mounted, no `HERDR_*` variable (podman passes no host environment), its dirs are `PROTECTED_DIRS`, and `Paths.state_dir` refuses a state dir holding it. The only herdr-bound path is the agent-state FIFO, which carries one of three words for this session's own pane; the launcher, on the host, does the talking. Don't add message types to it without a decision of their own (the pitch's rabbit hole).
- Under the egress allowlist the sandbox's only network is its internal one (no gateway, no DNS server), set in `Launch`'s base argv so every profile and every nested container inherits it. The proxy container gets no mounts, no host sockets and no `$HOME`; only `--egress` (host-side) or `.pi-sandbox` turn it on, and `.pi-sandbox` hosts beyond the built-in list under `--egress` go through `Approval`.
- Resource limits (`Limits.args`) are in `Launch`'s base argv, so every profile carries them and nested containers are charged to them. `.pi-sandbox` may only lower them; raising is the host's flag. The OOM killer takes the agent's work before the agent: `Limits.args` also sets `BASH_ENV` (`Limits::TOOL_OOM_BASH_ENV`) so every bash raises its own `oom_score_adj` to 1000, and the nested engine starts containers at 1000 (`container/containers.conf`). The agent must never start through bash, or it would be raised too: the entrypoint and `Agent.wrapper` use `sh`, which doesn't read `BASH_ENV`.
- Secret files found at launch are covered in every profile by `Launch`'s base argv, which every other profile builds on. Masking may be added freely; exposing a masked secret (`unmask`) goes through `Approval` like any grant.
- `.pi-sandbox` lives in the writable workspace, so it's untrusted. Anything beyond detection goes through `Approval`.
- Every path, including forwarded config and symlink targets, is checked with `Paths.home_exposure` and `Paths.protected_hit`.
- UID 65535 has to match in three places: `Launch::AGENT_UID`, `ComposeLaunch::DEV_UID`, and the Containerfile — derived via `Images::UID`/`Images::GID` (which the scaffold also builds from). The comment block in `compose_launch.rb` explains why.
- Headless launch (`--headless`) only ever aborts: `Approval.check(headless: true)` raises `ApprovalRequired` (exit 75, JSON reason on stderr) for anything that would prompt, never asks, and rejects `--yolo`.
- Narrow-only remote control: anything a supervisor can ask of a running sandbox only reduces capability (stop, kill, drop to a less capable profile with `--profile`, turn on git mode with `--git`, turn on the egress allowlist with `--egress`, refuse profiles with `--allow-profiles` and backends with `--allow-backends`). No supported input adds paths, pins a more capable profile than detection (`Profile.narrowing!` refuses it), or turns off approvals. Widening stays a local `[y/N]` on the host.
- `.pi-sandbox` stays request-only: the agent can edit it, never grant. `deliver` stays human-initiated: no headless variant lands work on the host repo.
- Anything a supervisor ships through the read-only config forward (hooks, extensions, skills) is not agent-editable but still advisory, since it runs inside the jail. Never forward credentials or host sockets this way.
- The agent signing key enters a session only through the backend's key transport (`backend.key_transport`, a `KeyTransport` implementation): a transient per-session copy (on Podman a podman secret on a tmpfs at `/run/secrets/shotgun-signing-<id>`), made after approval and claim, removed however the session ends, by `shotgun stop` when the launcher is gone, and by `shotgun clean`. Never through argv, the environment, a host path the sandbox can see, `/workspace`, `/home/dev` or the `.pi` volume; Shotgun's store (`~/.local/share/shotgun`) is a `PROTECTED_DIRS` entry. No host `ssh-agent`/`gpg-agent` socket and none of the user's keys, ever. A new backend implements the transport contract and names it from its `key_transport`; it doesn't change `Plan`, the CLI or `Clean`.
- Agent credentials enter only as `Harness`'s named files, read-only, for the chosen agent only. Settings that would set the agent's environment never go over raw: Claude Code's `settings.json` is filtered (`Harness.claude_settings`), a repo's `.claude/settings.local.json` is masked. The agents' host dirs (`~/.pi`, `~/.claude`, `~/.claude.json`, `~/.codex`) are `PROTECTED_DIRS`, so no `.pi-sandbox` path mounts them; no credential goes through the environment or argv. Choosing an agent from `.pi-sandbox` is an approval-gated grant; `--agent` is the host's own choice.
- The in-sandbox layout is a shared contract every backend reproduces (D10, `Sandbox::LAYOUT`): `/workspace`, `/host` (git mode), `/home/dev`, `/opt/shotgun/state`, `/run/user/dev`. No code outside `lib/shotgun/backend/podman*` starts, stops, lists or cleans podman resources for a session: the CLI and `Plan` go through the plan's or the session's backend, and the modules that speak podman (`Launch`, `ComposeLaunch`, `GUILaunch`, `Runner`, `Images`, `Egress`'s proxy, `Lifecycle.containers`/`signal`, `Deliver.mountpoint`, `Clean.execute`, `KeyTransport::PodmanSecret`) are called for that only from there. A backend declares the guarantees it keeps, and a launch that needs one it lacks is refused (`Backend::Guarantees.check!`), never downgraded. The backend is the host's choice (`--backend`); `.pi-sandbox` has no `backend` key.
- Errors are raised as `Shotgun::Error` (`lib/shotgun/error.rb`). The CLI prints them as `shotgun: <msg>`. A `Shotgun::Refused` (exit 2) also puts its `refusal` token and details on the `exit` event; a `Shotgun::SigningRefused` (exit 2, never 75) puts its `reason` there and, under `--headless`, a JSON line on stderr.

## Other docs

- `docs/profiles.md`: user-facing guarantees and override syntax, and the per-backend guarantee table ("Backends and their guarantees")
- `docs/services.md`: running an app's services (a Rails app's Postgres and Redis) inside its sandbox image on the `repo` profile, versus compose; its recipe and start script are the fixture `test/fixtures/rails-app-containerfile/`, which the integration suite builds
- `idea.md`: the original design rationale (why nested Podman, why no host socket)
- `bugs/`: known sandbox escapes and bugs, with repro and fix direction
- `enhancements/`: proposed features
- `pitches/`: Shape Up pitches. Active pitches and drafts sit at the top level; completed ones move to `pitches/archive/`
- `slices/`: per-cycle slice breakdowns, one directory per pitch. Completed cycles move to `slices/archive/`
- `docs/WORKFLOW.md` has the planning and build conventions; `docs/STATUS.md` has the current state of cycles and work
