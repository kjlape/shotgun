# Architecture

Shotgun turns a repo directory into one `podman run …` command, then execs it. Almost everything is pure functions that build argv arrays. Only `Runner`, `GitTopology` (it reads the workspace's git metadata), `Approval` (it prompts and writes a file), `Images` (podman pull/build for a `.pi-sandbox` image/containerfile), `GitDir.guards` (it creates missing hooks/config), the `Session` store, `Lifecycle` (exit and stop files next to the records, `podman ps|stop|kill`, the `--events` file), `StateBroker` (the agent-state FIFO and its reader thread, and herdr's socket from the host), `Deliver` (host git and podman, for `shotgun deliver`) and `Clean.execute` (podman and the session store, for `shotgun clean`) touch the outside world.

## Launch pipeline

`exe/shotgun` (the `Shotgun::CLI` module lives there, not in `lib/`) parses args and calls `Plan.for(repo, args)`. `Plan.for` in `lib/shotgun/plan.rb` is the whole pipeline in order:

```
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
   setup_command gets signing: {key_path: KeyTransport::DEFAULT.key_path(id)};
   otherwise Session.workspace_record)
→ Launch / ComposeLaunch / GUILaunch  build argv for the profile (every
                            one labelled shotgun.session=<id>)
  (state = true: Paths.state_dir_path(id) → StateBroker.args, the session's
   agent-state dir read-only at /opt/shotgun/state, in the base argv)
  (signing: KeyTransport::DEFAULT.args(id) → RepoLaunch#key_args, after
   Agent.args: the --secret flag that mounts the key copy)
→ Lifecycle.mounts        what argv mounts, for the record and events
→ summary lines           (+ Session.pending_counts notice: ended, undelivered
                            sessions, held-back ones listed apart; silent when podman can't be asked;
                            signing: the key line, and the open-egress note
                            when the allowlist is off)
```

The CLI then runs `Approval.check` (a saved approval, `--yolo`, or a y/N prompt — for the `.pi-sandbox` request and for a detected profile wider than the one the repo last launched with, `Plan#profile_change`), prints the summary, and — unless `SHOTGUN_NO_LAUNCH` — pulls a named `image` (`Images.ensure_pulled`) or builds the granted `containerfile` (`Images.build`: it rechecks the approved bytes immediately before podman runs and feeds podman a private 0600 copy of them, so bytes approved are bytes built, then verifies the built image's user, uid/gid, workdir and entrypoint by its immutable ID — `Images.verify` — and the launch argv runs that ID in place of the tag), with the egress allowlist on, creates the internal network and starts the proxy (`Egress.start`, which first sweeps leftovers of killed launches) and pins the proxy's address into argv, writes the session record (every launch; see below), and calls `Runner.run(argv)`; the proxy and network are removed in an `ensure` afterwards (`Egress.stop`, which also prints the hosts the proxy refused). Outside git mode it takes a `GitTopology.snapshot` of the workspace's git metadata right before `Runner.run` and, once the session ends, prints `GitTopology.warning_lines` for anything new, changed or redirected (`GitTopology.review`). A built tag is never pulled; the dry run (`SHOTGUN_NO_LAUNCH=1`) skips the pull/build entirely while keeping the approval check. `shotgun --help`/`-h`/`help` prints the usage line and exits 0; there is no `--plan` flag.

## Session lifecycle (`--session-id`, `--events`, `sessions`, `stop`, `kill`)

Every launch is a session. After approval and the image build, `CLI.launch_plan` picks the container name (`Runner.container_name`), merges `Lifecycle.launch_fields` (profile, agent, image, container, launcher pid, egress, masked count, mounts) into the plan's record and claims it with `Session.claim`: first a symlink `~/.config/shotgun/sessions/ids/<id>` (atomic, so an id is unique across repos and `stop <id>` finds it without a scan), then `<repo slug>/<id>.json`. A generated id that clashes is redrawn; a `--session-id` is refused (`Session::Taken`, exit 2), in git mode also when the repo still has its `shotgun/<id>` branch (`Session.branch_taken?`: the record and link may be pruned by `clean`, the delivered branch is not). The record is written once; deliver alone later adds `delivered`/`held_back` to git-mode records. `Session.all` (deliver, the launch notice) skips workspace records (`"git" => false`); `Session.records`/`records_everywhere` list both.

```
launch_plan       resolve_image → claim → "launch" event
run_session       with_session_files { with_signing_key { with_egress {
                  <id>.stop present? → "stopped"/"killed", no container;
                  else attended_run } } }
                  → <id>.exit (first writer wins) → "exit" event
with_session_files  Plan#session_files, not a dry run: Paths.session_files
                  writes them under the claimed id
                  (~/.local/state/shotgun/session-files/<id>/, 0600; argv
                  binds each one) → block → removed in an ensure
with_signing_key  signing plans, not a dry run: KeyTransport.with_session
                  (DEFAULT, claimed id, plan.signing): Signing.load again;
                  gone → SigningRefused signing_key_missing, another
                  fingerprint → signing_key_changed (exit 2, recorded as a
                  refused exit, nothing created); else read the key bytes →
                  prepare (stale same-named secret removed, podman secret
                  create, bytes on stdin) → block → teardown in an ensure
                  (warns, never raises)
attended_run      Runner.run(name:, cidfile:) with a watcher thread that emits
                  "started" once podman writes the cidfile;
                  Lifecycle.classify(status, stop request, interrupted)
```

Signing key transport (`KeyTransport`, [pitches/agent-commit-signing.md](../pitches/agent-commit-signing.md)) is the extension point for how the agent key reaches a session, one implementation per container backend. `Plan`, the CLI (`with_signing_key`, `cleanup_session`) and `Clean` call only the contract in `lib/shotgun/key_transport.rb`: `key_path(id)` and `args(id)` (pure, so planning can name the in-container path and the run flags, and `Session.swap_id` renames them with the rest of argv when an id is redrawn), `prepare(id, key_bytes, podman:)` (make the transient copy from the private key's bytes, replacing a same-named leftover; raises), `teardown(id, podman:)` (idempotent, never raises, returns warning lines), `list(podman:)` (every copy, id → handle, for `clean`) and `remove(handle, podman:)`. A backend never reads Shotgun's store: `with_session(transport, id, key, repo:)` re-loads it, refuses (`SigningRefused`) unless it still holds the planned `Signing::Key`, and passes the bytes to `prepare`. `KeyTransport::DEFAULT` picks the implementation; today it is `PodmanSecret` (`podman secret create` from stdin, mounted with `--secret …,type=mount,target=/run/secrets/shotgun-signing-<id>,uid=65535,gid=65535,mode=0400`). While a secret exists, podman's file driver keeps the key base64-encoded in a 0600 `~/.local/share/containers/storage/secrets/filedriver/secretsdata.json` (a protected path), which is why teardown runs on every way a session ends and `clean` sweeps leftovers. A new backend implements the same six functions and keeps the invariant below; nothing else changes.

Agent state (`StateBroker`, [pitches/herdr-state-broker.md](../pitches/herdr-state-broker.md)): `launch_command` turns the channel on when `--events` is given or the launcher runs in a herdr pane (`StateBroker::Herdr.detect`: `HERDR_ENV=1`, `HERDR_SOCKET_PATH`, `HERDR_PANE_ID`). `attended_run` calls `open_state` before podman runs: `Paths.state_dir(id)` creates and vets `~/.local/state/shotgun/agent-state/<id>/`, `StateBroker.open` writes the reporter, the agents' hook files and the FIFO, and a reader thread turns FIFO lines into states (`Lines`: three words, 16 bytes max) under a coalescing rate limit (`Limiter`, one transition per 0.2 s), handing each to the sinks: a `state` event, and `Herdr::Reporter` (`pane.report_agent` for the launching pane). `close` (after the container ends, before `exit`) flushes the latest state, releases the pane (`pane.release_agent`) and removes the dir; `shotgun stop` removes a SIGKILLed launcher's dir. `approve` reports Shotgun's own y/N wait as `blocked` (`Approval.check(waiting:)`), and a headless approval-required exit is preceded by a `blocked` state event.

`Lifecycle::Events` writes the `--events` file (JSON lines, flushed, thread-safe; refused inside the repo). Exit statuses: the agent's own, passed through, or 2 refused, 3 launch failed (podman run's 125 included), 75 approval required; the exit record's `reason` (`agent_exited`, `stopped`, `killed`, `interrupted`, `approval_required`, `refused`, `launch_failed`, `dry_run`) tells an agent's 2 from Shotgun's.

State is never written as "running": `Lifecycle.state` derives it from podman (the label), the `.exit` file and the launcher's pid (`running`, `starting`, `ended`, `delivered`, `unknown`). `shotgun stop|kill <id>` (`CLI.stop`) writes `<id>.stop` first (a launcher that hasn't started its container won't), signals the labelled containers (`podman stop --time 5` or `podman kill --signal KILL`), and waits for the launcher's exit record (a launcher still alive after `LAUNCHER_WAIT` is left to finish: stop reports the request and touches nothing else); when the launcher is gone it removes the egress proxy and network (`Egress.stop`), the signing key copy (`KeyTransport::DEFAULT.teardown`), and the agent-state and session files dirs itself (`cleanup_session`) and writes the exit record with no status, the container id it stopped (if any) and `launcher_gone`.

## Cleanup (`shotgun clean`, `deliver --clean`)

Host-side only. `CLI.clean` resolves a scope (a repo's records, one `--session`, or `--everywhere`'s `Session.records_everywhere`), asks podman once for running ids, and builds a `Clean::Entry` per record (record, dir, `Lifecycle.read_exit`, `Lifecycle.state`). `Clean.plan` is pure: per session, nothing when it is `running`/`starting`/`unknown`; else its volume when delivered or never started (`Clean.never_started?`: no container id in the launcher's own record; never one `stop` wrote with `launcher_gone`) or under `--all`; its egress network if it still exists; its signing key copy (`KeyTransport::DEFAULT.list`); its agent-state dir; its session files; and its record (with `.exit`, `.stop`, index link) once nothing of it is kept. `--everywhere` adds `orphan_state_dirs` (session files too), `orphan_secrets` (key copies no record names), `dangling_index`, `Egress.sweepable` and `image_plan` (per-repo tags: `known_tags` from records and the approval store). The CLI lists the plan (or `--dry-run`/`--json`), gets consent (a terminal y/N; `--yes` for the safe set; undelivered volumes always need the terminal), and `Clean.execute` runs it in `ORDER` (volume before record: a failed volume keeps its record). Removals are by exact name or by a path checked to sit where Shotgun puts it (`remove_record`, `remove_state_dir`); tags go by `podman untag <tag> <tag>`. `deliver --clean` (`CLI.clean_delivered`) removes the volumes, agent-state dirs and session files of the sessions that deliver run marked delivered.

## Delivery (`shotgun deliver`)

Host-side only, never inside a sandbox. `CLI.deliver` in `exe/shotgun`:

```
Paths.validate_repo
Session.all → undelivered → Session.pending(running: Session.running_ids)
                         minus Lifecycle.state "starting" (launcher alive, no
                         exit record: its volume may not exist yet)
Deliver.prepare          phase 1, no branches:
  preflight              every session first: volume mountpoint (gone → no
                         check), check_clone, WorkspaceStatus.dirty?; a dirty
                         or uninspectable session becomes a Problem in the
                         caller's `held` collector and is held back whole
                         (never fetched, never marked delivered); the clean
                         ones go on
  per session            fetch clone HEAD into refs/shotgun-deliver/<id>-<pid>,
                         count base..HEAD (0 → empty; gone → empty), tip
                         subject, refuse a shotgun/<id> elsewhere; a record
                         with "signing": Deliver.signatures checks base..HEAD
                         on the host (git log %G?/%GF against a 0600
                         allowed-signers file built from the record's public
                         key) → agent/unsigned/other, or :unchecked when the
                         host can't verify (never fails or holds back); with a
                         `failures` collector a failing session is isolated
                         (its temp ref removed, one line collected, the rest
                         still prepare); without one the first error removes
                         every temp ref and raises
  held back              CLI prints Deliver.held_back_lines after the footer
                         and exits 2; they stay pending, and only a
                         `held_back` hint is added to their record (the
                         launch notice words them apart)
empty sessions           marked delivered silently
Deliver.create_branches  phase 2: update-ref shotgun/<id> <sha> "" (must not
                         exist); mark each record delivered as it lands (with
                         its "signatures" counts when checked); a
                         session that fails to land is skipped, the rest still
                         land, and the CLI exits 2 naming the failures
```

Rootless podman keeps a volume under `volumes/<name>/`, a 0700 dir owned by a subordinate uid, so the host user can't even stat the clone. Only the reading side enters podman's user namespace: `check_clone` and `WorkspaceStatus` run their application-owned scripts under `podman unshare`, and the fetch passes `--upload-pack 'podman unshare git upload-pack --strict'`. The fetching git runs as the plain host user, so every object and ref it writes into the host repo keeps the user's ownership. Tests pass `wrap: []` and a plain directory instead.

`WorkspaceStatus.dirty?` never runs git against the clone's own git dir. Within one `podman unshare` call it builds a temporary git dir outside the session's metadata, copies in only inert data (HEAD, refs, index, local excludes and attributes), borrows the clone's objects through an alternates line, writes its own config with a short allowlist of comparison settings read from the clone's config as data, and runs `status`/`diff-index` with an explicit work tree, no system or global config and no helpers; it removes the temp dir before exiting. Includes, filter drivers, unknown extensions and similar settings make it fail, and `Deliver.preflight` turns any failure into an inspection error, never a clean result. `podman unshare` grants file access, not isolation, which is why everything it runs is shotgun's own code.

## Files

| File | Responsibility | Edit when… |
|---|---|---|
| `exe/shotgun` | CLI dispatch: `detect`, `run`, `deliver` (and `--clean`), `clean` (scopes, consent, `--json`), `scaffold`, `signing` (`create`/`status`/`remove`), `sessions`, `stop`, `kill`, `--help`, default launch, `--yolo`, `--headless`, `--egress` (and the proxy's start/stop around the launch), `--agent`, `--git`, `--profile`, `--session-id`, `--events`, `--allow-profiles`, `--memory`/`--cpus`/`--pids-limit`, exit codes (the agent's own, or 2 usage/refusal/failed delivery, 3 launch failure, 75 headless launch needs approval) | adding flags or subcommands |
| `lib/shotgun.rb` | require list | adding a module |
| `lib/shotgun/plan.rb` | pipeline orchestration and summary text | adding a pipeline step or summary line |
| `lib/shotgun/scan.rb` | detection heuristics: compose file names, GUI deps, `.desktop`, bundle and flatpak markers | changing what triggers a profile |
| `lib/shotgun/profile.rb` | `PROFILES`, `RepoFacts`, the facts → profile mapping, `GRANTS` (what makes a profile change "wider"), `allowed`/`restrict!` (`--allow-profiles`), `narrowing!` (`--profile`) | adding a profile |
| `lib/shotgun/override.rb` | `.pi-sandbox` parsing and validation | adding an override key |
| `lib/shotgun/paths.rb` | **security core:** home/protected checks, whitelist expansion, `PROTECTED_DIRS`, `mask_source` (the empty overlay file's checks), `state_dir` (the agent-state dir's checks, never holding herdr's socket), `session_files` (the same checks for the session's own 0600 files) | changing anything a mount can reach |
| `lib/shotgun/mask.rb` | secret masking: `DEFAULTS`/`DEFAULT_EXCEPTIONS`, pattern matching, the launch-time walk (`resolve`), overlay argv (`args`: read-only empty-file bind, read-only tmpfs for dirs, a writable session file for `WRITABLE_DEFAULTS`, placed by `place_overlays`) and summary lines | changing what counts as a secret or how it is covered |
| `lib/shotgun/egress.rb` | the opt-in egress allowlist: `[egress]` validation, `DEFAULT_HOSTS`, `resolve` (flag vs `.pi-sandbox`, `Policy#grants`), sandbox argv (`args`: internal network, `--dns 127.0.0.1`, proxy variables) and `pin`, summary lines, proxy lifecycle (`start`/`stop`/`sweep`) | changing what the sandbox can reach over the network |
| `lib/shotgun/limits.rb` | resource limits: host-sized defaults (`host`, `defaults`), value parsing, `[limits]` validation, `resolve` (flags win, `.pi-sandbox` capped), `args` (`--memory`/`--memory-swap`/`--cpus`/`--pids-limit`), summary line and record hash | changing how the sandbox's resources are bounded |
| `container/egress-proxy.mjs` | the allowlist proxy (CONNECT and plain http, one checked request per http connection with the URL's Host, ports 443/80, resolved-address checks), run with node from the default image beside the sandbox | changing how the allowlist is enforced |
| `lib/shotgun/signing.rb` | the agent signing key: Shotgun's store under `~/.local/share/shotgun/signing/` (a `PROTECTED_DIRS` entry; 0700 dir, 0600 key, `key.json`), `create` (host `ssh-keygen`), `load`, `remove`, `parse_expires`, `Key` (expiry, short fingerprint, summary, `to_record` for the session record) | changing the agent key or its store |
| `lib/shotgun/key_transport.rb` | how the key reaches a session: the transport contract (`key_path`, `args`, `prepare`, `teardown`, `list`, `remove`), `with_session` (re-check the planned key, prepare, yield, teardown in an ensure), `DEFAULT` | adding a container backend's way of handing in the key |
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
| `lib/shotgun/runner.rb` | spawns podman on the inherited TTY (no other descriptors) with `--name shotgun-<hex>` (picked by the CLI for the record) and an optional `--cidfile`; on SIGHUP/SIGTERM, or if podman dies from a signal, runs `podman stop` on that name so a closed terminal leaves no orphan (SIGKILL of shotgun cannot be caught); `SHOTGUN_NO_LAUNCH` test hook | process and signal handling |
| `lib/shotgun/session.rb` | every launch's session id (`validate_id!` for `--session-id`), host-side records under `~/.config/shotgun/sessions/` and their `ids/` index (`claim`, `find`, `taken?`); git mode's branch and volume names, pending/running sessions, the pre-agent clone script (and its signing config and `ssh-keygen` check) | changing sessions or delivery inputs |
| `lib/shotgun/state_broker.rb` | the agent-state channel: `STATES`, the reporter script, `args` (read-only state dir, `SHOTGUN_STATE`), the agents' hook files (`claude_settings`, `codex_hooks` with `CODEX_TRUST`, `PI_EXTENSION`), `Lines`/`Limiter`, the FIFO reader, `Herdr` (detect, request builders, best-effort client, `Reporter`) | changing what an agent can report or where it goes |
| `bin/record-codex-hook-trust` | re-records `CODEX_TRUST` from the image's Codex (its hook-trust hash isn't documented) | after changing `codex_hooks` or Codex's version |
| `lib/shotgun/lifecycle.rb` | the machine-readable lifecycle: `Events` (`--events`), `launch_fields`, `mounts`, exit codes and `classify`, `.exit`/`.stop` files, `state`, container lookup and `signal` for stop/kill | changing what a supervisor sees or can do |
| `lib/shotgun/deliver.rb` | `shotgun deliver`: clone redirect checks, per-session preflight (`Problem`, `held_back_lines`), fetch into temp refs through `podman unshare`, atomic `shotgun/<id>` branch creation, the signature verdict for signing sessions (`signatures`, `signature_label`), output lines | changing how agent commits reach the host |
| `lib/shotgun/clean.rb` | `shotgun clean`: the pure plan (`session_plan`, `plan`, `orphan_state_dirs`, `dangling_index`, `image_plan`, `known_tags`), `execute` (volume rm, egress stop, signing key copy removal, record/state-dir removal with path checks, `podman untag <tag> <tag>`), listing, confirm | changing what cleanup removes or keeps |
| `lib/shotgun/workspace_status.rb` | read-only uncommitted-work check of a session clone through a disposable trusted git dir, under `podman unshare` | changing what counts as uncommitted work |
| `lib/shotgun/version.rb` | `Shotgun::VERSION` | releasing |
| `lib/shotgun/slug.rb` | per-repo state volume name (`shotgun-<name>-<sha6>`) | — |
| `container/Containerfile` | agent image (`localhost/shotgun-agent:latest`): Alpine, podman, pi, Claude Code, Codex (pinned), `dev` user uid 65535 | changing the sandbox userland |
| `container/{storage,containers}.conf` | nested engine: vfs storage, slirp4netns networking | nested engine config |
| `container/entrypoint.sh` | starts the nested podman API socket and the healthcheck scheduler when `DOCKER_HOST` is set | — |
| `container/healthchecks.sh` | runs nested containers' healthchecks on their intervals (podman leaves that to systemd, which the sandbox lacks) | nested healthchecks |

## How profiles compose

Each profile layer inserts flags before the image name in the argv the layer below produced:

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
- Resource limits (`Limits.args`) are in `Launch`'s base argv, so every profile carries them and nested containers are charged to them. `.pi-sandbox` may only lower them; raising is the host's flag.
- Secret files found at launch are covered in every profile by `Launch`'s base argv, which every other profile builds on. Masking may be added freely; exposing a masked secret (`unmask`) goes through `Approval` like any grant.
- `.pi-sandbox` lives in the writable workspace, so it's untrusted. Anything beyond detection goes through `Approval`.
- Every path, including forwarded config and symlink targets, is checked with `Paths.home_exposure` and `Paths.protected_hit`.
- UID 65535 has to match in three places: `Launch::AGENT_UID`, `ComposeLaunch::DEV_UID`, and the Containerfile — derived via `Images::UID`/`Images::GID` (which the scaffold also builds from). The comment block in `compose_launch.rb` explains why.
- Headless launch (`--headless`) only ever aborts: `Approval.check(headless: true)` raises `ApprovalRequired` (exit 75, JSON reason on stderr) for anything that would prompt, never asks, and rejects `--yolo`.
- Narrow-only remote control: anything a supervisor can ask of a running sandbox only reduces capability (stop, kill, drop to a less capable profile with `--profile`, turn on git mode with `--git`, turn on the egress allowlist with `--egress`, refuse profiles with `--allow-profiles`). No supported input adds paths, pins a more capable profile than detection (`Profile.narrowing!` refuses it), or turns off approvals. Widening stays a local `[y/N]` on the host.
- `.pi-sandbox` stays request-only: the agent can edit it, never grant. `deliver` stays human-initiated: no headless variant lands work on the host repo.
- Anything a supervisor ships through the read-only config forward (hooks, extensions, skills) is not agent-editable but still advisory, since it runs inside the jail. Never forward credentials or host sockets this way.
- The agent signing key enters a session only through `KeyTransport`: a transient per-session copy (today a podman secret on a tmpfs at `/run/secrets/shotgun-signing-<id>`), made after approval and claim, removed however the session ends, by `shotgun stop` when the launcher is gone, and by `shotgun clean`. Never through argv, the environment, a host path the sandbox can see, `/workspace`, `/home/dev` or the `.pi` volume; Shotgun's store (`~/.local/share/shotgun`) is a `PROTECTED_DIRS` entry. No host `ssh-agent`/`gpg-agent` socket and none of the user's keys, ever. A new backend implements the transport contract; it doesn't change `Plan`, the CLI or `Clean`.
- Agent credentials enter only as `Harness`'s named files, read-only, for the chosen agent only. Settings that would set the agent's environment never go over raw: Claude Code's `settings.json` is filtered (`Harness.claude_settings`), a repo's `.claude/settings.local.json` is masked. The agents' host dirs (`~/.pi`, `~/.claude`, `~/.claude.json`, `~/.codex`) are `PROTECTED_DIRS`, so no `.pi-sandbox` path mounts them; no credential goes through the environment or argv. Choosing an agent from `.pi-sandbox` is an approval-gated grant; `--agent` is the host's own choice.
- Errors are raised as `Shotgun::Error` (`lib/shotgun/error.rb`). The CLI prints them as `shotgun: <msg>`. A `Shotgun::Refused` (exit 2) also puts its `refusal` token and details on the `exit` event; a `Shotgun::SigningRefused` (exit 2, never 75) puts its `reason` there and, under `--headless`, a JSON line on stderr.

## Other docs

- `docs/profiles.md`: user-facing guarantees and override syntax
- `docs/services.md`: running an app's services (a Rails app's Postgres and Redis) inside its sandbox image on the `repo` profile, versus compose; its recipe and start script are the fixture `test/fixtures/rails-app-containerfile/`, which the integration suite builds
- `idea.md`: the original design rationale (why nested Podman, why no host socket)
- `bugs/`: known sandbox escapes and bugs, with repro and fix direction
- `enhancements/`: proposed features
- `pitches/`: Shape Up pitches. Active pitches and drafts sit at the top level; completed ones move to `pitches/archive/`
- `slices/`: per-cycle slice breakdowns, one directory per pitch. Completed cycles move to `slices/archive/`
- `docs/WORKFLOW.md` has the planning and build conventions; `docs/STATUS.md` has the current state of cycles and work
