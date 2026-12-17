---
status: completed
pitch: pitches/archive/backend-seam.md
cycle_started: 2026-12-05
cycle_completed: ~
audited: ~
---

# Sandbox backend seam — Slice Overview

**Context:** Today every podman step is called directly from wherever it is needed. `Plan.for` builds a `RepoLaunch` full of Podman nouns and calls `Launch.podman_args`, `ComposeLaunch` or `GUILaunch` by profile (`lib/shotgun/plan.rb:240-270`). It also takes `KeyTransport::DEFAULT` as a global (`plan.rb:185`). The CLI pulls or builds the image and pins its id into argv (`exe/shotgun:434-478`), starts egress and the key copy around the run (`:297-320`, `:392-420`), and runs podman through `Runner` (`lib/shotgun/runner.rb:140-175`). `stop`/`kill` find containers by label (`exe/shotgun:1069-1145`, `lib/shotgun/lifecycle.rb:258-287`). "Running" means `podman ps` (`lib/shotgun/session.rb:358`). Deliver reads the session volume through `podman volume inspect` and `podman unshare` (`lib/shotgun/deliver.rb:27`, `:97`). Clean removes volumes, networks, secrets and tags with podman (`lib/shotgun/clean.rb:250-470`, `exe/shotgun:709-947`). This cycle adds a backend boundary: a registry and the Podman backend (`lib/shotgun/backend.rb`, `lib/shotgun/backend/podman.rb` plus four companion files, all new), a backend-neutral sandbox description (`lib/shotgun/sandbox.rb`, new), and a guarantee check (`lib/shotgun/backend/guarantees.rb`, new). It also adds `--backend`, `--allow-backends`, `shotgun backends`, a `backend` object on records and the `launch` event, and a BACKEND column. Every call site above then goes through the backend, while the podman argv and subcommands stay byte for byte the same.

**Scope:** It touches the launch pipeline, the session lifecycle, deliver, clean, the CLI flags and the docs, so that Podman sits behind one boundary drawn in guarantees. It ships no second backend and does nothing that only bwrap needs: no worktree workspace, no pid-based liveness, no host-dir agent state, no seccomp (pitch No Gos, D21). It also changes no podman argv, no subcommand, no existing exit code and no existing record key (D7, D14).

**Binding decisions:** [decisions.md](decisions.md) (D1–D21, the user's, 2026-12-05) is settled. Every slice cites the decisions it implements. Questions D1–D21 don't answer are listed under [Open questions for the user](#open-questions-for-the-user), each with a proposed default. Builders ask the Manager before building any branch that depends on one.

## Calibration

| Metric | Value | Source |
|---|---|---|
| PRs sampled | 0 PRs. Used instead: the previous cycle's 7 slice commits | This repo has no PR flow: cycles land as branches. `git log --shortstat -- lib exe` on `db53a81`, `13e5cbd`, `ef38258`, `60ad507`, `7dc87d4`, `e804cc0`, `a27c0c2` |
| Passed screen / failed | n/a | commits have no review rounds to screen |
| Estimate vs actual, previous cycle (lib+exe insertions+deletions, comments included) | 01 195→287, 02 55→59, 03 120→113, 04 180→237, 05 90→92, 06 30→33, 07 30→59 | `slices/archive/agent-commit-signing/` `est_loc` against the commits above |
| Median actual/estimate | ≈1.05× (spread 0.94–1.97×) | same |
| Inflation factor (passing) | 1.5× (default) | |
| Fix-tail rate | review-fix commits followed that cycle (`f27a643`, `507fe4f`, `2f8bdd1`, `9c624a2`, `ba8af73`) | `git log` |
| Team norm | not established (<5 PRs; the 1.5× default is used) | |

Every estimate is a bottom-up count × 1.5, with `analogue: none (team norm not established)`. Last cycle's two largest slices overran (1.47×, 1.32×) and the rest came in on target. This cycle is mostly moving code behind a facade, so the bottom-up counts may run high.

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| `podman --version` prints `podman version X.Y.Z` | availability and the version in the summary and in `shotgun backends`, with no new podman subcommand (D14) | `01` | verified: `podman version 6.1.4` on this host. `Runner.run` already calls it (`runner.rb:147`) |
| `.pi-sandbox` refuses a `backend` key | the repo can never choose a backend (D15, pitch No Go) | `01` (test only) | already present: `Override::ALLOWED_KEYS` (`lib/shotgun/override.rb:33`) has no `backend` |
| No new library, tool, service or config value | — | — | none |

## Ship Sequence

As in the last cycle, the developer brief asks for AGENTS.md waves (a thin foundation, a parallel middle, a wiring-and-docs last wave) rather than this skill's strictly ordered sequence. See Procedure departures. Every slice still has an observable "done when".

| Wave | # | Slice | Est LOC | Analogue | Job step (when / actor / progress / observed via) |
|---|---|---|---|---|---|
| 1 | 1 | `01-choose-the-backend-on-the-host` | 180 | none (team norm not established) | when the user launches, they see `backend: podman (rootless)` in the summary. `--backend bwrap` is refused with exit 2, and a host without podman fails before any prompt or record. Seen in `SHOTGUN_NO_LAUNCH=1 exe/shotgun --backend podman <repo> sh` |
| 2 | 2 | `02-refuse-a-launch-the-backend-cannot-keep` | 135 | none | when a supervisor passes `--allow-backends`, or a launch needs a guarantee the backend lacks, Shotgun refuses with exit 2 before any prompt, and the exit event names `backend_not_allowed` or the missing guarantee |
| 2 | 2 | `03-stop-and-list-sessions-by-their-backend` | 120 | none | when the user lists or stops a session, `shotgun sessions` shows its BACKEND, the record and `launch` event carry the `backend` object, and `stop`/`kill` act through the recorded backend (an unavailable one is refused, D9) |
| 2 | 2 | `04-deliver-and-clean-through-the-sessions-backend` | 180 | none | when the user delivers or cleans, the session's workspace, key copy, network and tags are reached only through its backend; a session whose backend is unavailable is refused with D9's message and left untouched |
| 2 | 2 | `05-render-the-sandbox-from-a-backend-neutral-description` | 195 | none | when a dev adds a backend, `Plan.for` hands it a `Sandbox` described in guarantees and never names a podman flag. `rg 'Launch\|RepoLaunch\|ComposeLaunch\|GUILaunch' lib/shotgun/plan.rb` is empty, and the gate argv tests pass unmodified |
| 2 | 2 | `06-run-the-launch-through-the-backend` | 120 | none | when a dev adds a backend, the CLI's launch path (image, key copy, egress, run, exit class) calls only the plan's backend. `rg 'Runner\.\|Egress\.(start\|pin\|stop)\|Images\.(build\|ensure_pulled)\|KeyTransport' exe/shotgun` finds no launch-path hit, and the CLI lifecycle tests pass unmodified |
| 3 | 3 | `07-list-backends-and-their-guarantees` | 55 + docs | none | when the user runs `shotgun backends`, they see podman, whether it is available, its version and the 12 guarantees it keeps. `docs/profiles.md` has the per-backend guarantee table, and `KeyTransport::DEFAULT` is gone |

Total estimate: ~985 LOC (non-test, non-doc). Median `est_loc`: 135.

### Dependency graph and waves

```
                   01 choose the backend on the host
     (Backend registry, Podman identity/availability/guarantees/key_transport/record,
      for_session! (D8/D9), --backend, summary line, Plan#backend, 4 companion stubs)
   ┌──────────────┬──────────────┬──────────────┬──────────────┐
   02             03             04             05             06
 guarantees    records +       deliver +      neutral        launch-time
 + allow-      sessions +      clean via      Sandbox →      resources + run
 backends      stop/kill       workspace      Podman render  via backend
   └──────────────┴──────────────┴──────┬───────┴──────────────┘
                                        07 shotgun backends, docs,
                                           drop KeyTransport::DEFAULT
```

- **Wave 1:** `01`. Every later slice reads what it provides: `Shotgun::Backend` (`DEFAULT`, `GUARANTEES`, `fetch!`, `available!`, `name_of`, `for_session!`, `all`, `Unavailable`), `Shotgun::Backend::Podman` (`NAME`, `label`, `availability`, `guarantees`, `key_transport`, `record`) and `Plan#backend`. It also creates the four empty companion files that the wave-2 slices fill, so no two of them edit `backend/podman.rb`.
- **Wave 2:** `02`, `03`, `04`, `05` and `06` in parallel, five Builders. None needs another wave-2 slice's code to merge. `03`, `04` and `06` take the backend from `Plan#backend` or `Backend.for_session!` (`01`). `05` changes only how `Plan.for` gets its argv, and `06` only what the CLI does with `plan.argv`, so their interfaces never meet. The shared files are split by method (table below).
- **Wave 3:** `07` deletes `KeyTransport::DEFAULT`, whose last callers `01`, `03`, `04` and `06` removed. It moves the three test references to it (D14 "may move") and adds `shotgun backends`. It also writes every doc change and the end-to-end CLI check that a launch, `sessions`, `stop` and `clean` all name and use podman.

### Shared files and who owns which part

| File | Slices | Regions each one owns | Conflict handling |
|---|---|---|---|
| `exe/shotgun` | 01 (W1); 02, 03, 04, 06 (W2); 07 (W3) | 01: `VALUE_FLAGS` (`:51`), `FLAG_DEFAULTS` (`:58`), `launch_command` (`:107-150`): backend resolution and availability before `Plan.for`, `LAUNCH_FLAGS`/`USAGE`/`help` (`:1167-1200`). 02: `LIST_FLAGS` (`:57`), `FLAG_DEFAULTS` (`:58`, adds `allow_backends`), the allow check in `launch_command` right after 01's resolution, one `help` line and `LAUNCH_FLAGS`. 03: `sessions` (`:1016-1052`), `stop` (`:1069-1125`), `cleanup_session` (`:1129-1145`). 04: `signing_sweep_secrets` (`:633-667`), `clean_delivered` (`:709-730`), `deliver_repo` (`:733-813`), `clean_plan` (`:876-918`), `clean_everywhere` (`:925-947`). 06: `launch_plan` (`:255-279`), `run_session` (`:297-320`), `attended_run` (`:325-360`), `with_signing_key` (`:392-398`), `with_egress` (`:408-420`), `resolve_image` (`:434-450`), `run_with_topology_review` (`:455-465`), `pin_image` (`:474-478`). 07: `dispatch` (`:10-27`, one `when "backends"` line), a new `backends` method placed after `sessions`, and the `USAGE`/`help` line for it | Different methods. In wave 2 only 02 touches `FLAG_DEFAULTS`/`LIST_FLAGS`/`help`/`USAGE`/`LAUNCH_FLAGS`/`launch_command`. The Manager merges wave-2 branches one at a time and runs `bundle exec rake` after each. If a hunk still conflicts, keep both sides; no slice deletes another's lines |
| `lib/shotgun/plan.rb` | 01 (W1); 02, 05 (W2) | 01: the `Plan` struct (`:39-42`, adds `backend`), `Plan.for`'s signature (`:155-157`, adds `backend:`), `transport` (`:185`), the backend summary line (`:280-281`), `Plan.new` (`:312-319`). 02: inserts one `Guarantees.check!` statement between `resources = …` (`:196`) and `request = …` (`:197`), and nothing else. 05: everything from `if git` (`:211`) to the end of `Plan.new` (`:319`), except the summary line 01 added | 02's hunk is ≥14 lines above 05's first changed line, so git's 3-way merge is clean. 05 must not touch `:155-210` |
| `lib/shotgun/backend.rb` | 01 (W1), 02 (W2) | 02 appends `allowed`/`restrict!` and a `require_relative "backend/guarantees"` | Only 02 in wave 2 |
| `lib/shotgun/backend/podman.rb` | 01 only | identity, availability, guarantees, key_transport, record; `require_relative` of the four companions | None |
| `lib/shotgun/backend/podman/{processes,workspace,render,run}.rb` | 01 creates each as an empty module reopening; 03, 04, 05, 06 fill one each | processes: 03. workspace: 04. render: 05. run: 06 | One owner each |
| `lib/shotgun/session.rb` | 03 only | `reid` (`:240-251`), `running_ids` (`:358-368`) | None |
| `lib/shotgun/lifecycle.rb` | 03 only | `launch_fields` (`:110-135`) | `containers`/`signal`/`classify`/`mounts` are not edited by anyone. The backend delegates to them |
| `lib/shotgun/clean.rb` | 04 only | `perform` (`:273-290`): the signing-secret arm | None |
| `lib/shotgun.rb` | 01 (W1), 05 (W2) | 01: `require_relative "shotgun/backend"` after `"shotgun/plan"`. 05: `require_relative "shotgun/sandbox"` after `"shotgun/gui_launch"` | Different anchors |
| `lib/shotgun/key_transport.rb` | 07 only | deletes `DEFAULT` (`:103-106`) | None |
| `test/shotgun/plan_test.rb` | 01 (W1), 07 (W3) | 01: expected-summary updates at `:45-59` and `:110-111`. 07: re-points `:844` and `:893` from `KeyTransport::DEFAULT` to `Backend::Podman.key_transport` | Serialized by wave. Wave-2 slices put new tests in their own new files |
| `test/shotgun/cli_lifecycle_test.rb` | 03 only | the header regex at `:216` (adds BACKEND) | None |
| `docs/profiles.md`, `docs/ARCHITECTURE.md`, `README.md`, `test/shotgun/profiles_doc_test.rb` | 07 only | all | No wave-2 slice edits docs |

Every other file has one owner. New test files: `backend_test.rb`, `cli_backend_test.rb` (01); `backend_guarantees_test.rb`, `cli_allow_backends_test.rb` (02); `backend_podman_processes_test.rb`, `cli_session_backend_test.rb` (03); `backend_podman_workspace_test.rb`, `cli_deliver_clean_backend_test.rb` (04); `sandbox_test.rb`, `backend_podman_render_test.rb` (05); `backend_podman_run_test.rb` (06); `cli_backends_test.rb`, `backend_seam_acceptance_test.rb` (07).

## The D14 gate

These existing tests pin podman argv and subcommands. They are the gate for every slice: each slice keeps every one of them green, **without changing what any of them asserts**. A test may move (D14) only where a slice file says so, and the Manager confirms each move.

- **Base argv:** `launch_test.rb`
- **Profile argv:** `compose_launch_test.rb`, `gui_launch_test.rb`, `gui_compose_args_test.rb`
- **Fragment argv:** `mask_test.rb`, `egress_test.rb`, `limits_test.rb`, `state_broker_test.rb`, `agent_test.rb`
- **Podman subcommands through injected runners:** `lifecycle_test.rb`, `session_test.rb`, `clean_test.rb`, `deliver_test.rb`, `workspace_status_test.rb`, `images_test.rb`, `images_verify_test.rb`, `key_transport_test.rb`
- **Fake podman on PATH:** `runner_test.rb`, `cli_lifecycle_test.rb`, `cli_state_test.rb`, `supervisor_state_test.rb`, `cli_signing_launch_test.rb`, `cli_clean_test.rb`
- **Dry-run `would run` argv:** `cli_run_test.rb`, `cli_compose_run_test.rb`, `cli_mask_test.rb`, `cli_egress_test.rb`, `cli_containerfile_test.rb`, `cli_override_test.rb`, `cli_final_test.rb`, `cli_deliver_test.rb`, `cli_session_test.rb`, `cli_agent_test.rb`, `cli_narrowing_flags_test.rb`, `cli_headless_test.rb`, `cli_approval_test.rb`, `cli_git_topology_test.rb`
- **Mounts list and argv from planning:** `plan_test.rb`
- **Docs wording:** `profiles_doc_test.rb`
- **Integration** (with `SHOTGUN_INTEGRATION=1`, after slices `03`, `04`, `05` and `06`): every `*_integration_test.rb`

**Not gate changes:** a few edits update expected output that the pitch itself adds: the summary line (`plan_test.rb:45-59`, `:110-111`, in `01`) and the BACKEND column (`cli_lifecycle_test.rb:216`, in `03`). `07` moves three `KeyTransport::DEFAULT` references (`key_transport_test.rb:57`, `plan_test.rb:844`, `:893`) to `Backend::Podman.key_transport`. They still assert the same fact: Podman's transport is the podman secret, and argv carries its args. These are the only edits to existing tests this cycle.

## Coverage check: the spike's Q1 touchpoint table

Every row of `spikes/bubblewrap-backend/findings-q1-seam.md` §1 and §2 maps to the slice that puts it behind the backend, or to "stays as is" with the reason. Line numbers in the spike are from `7cd1061`/`606bda6`. Where code moved since then, the slice files cite the current lines.

| Row | Site | Slice | How |
|---|---|---|---|
| 1 | `podman run --rm -i [-t]` | 05 | Podman's `render`. `Sandbox#interactive` is decided by `Launch.interactive?` inside render, as today |
| 2 | `KEEP_ID` | 05 | inside Podman's `render`. Declared as the `uid_remap` guarantee (01) and required for compose (02, D6) |
| 3 | `workspace_args` (`:z`, `/host:ro,z`, volume) | 05 | `Sandbox#workspace` (repo bind, or git: host at `/host` plus the session's workspace handle) → `render` |
| 4 | `--label shotgun.session=<id>` | 05 | `Sandbox#session_id` → `render` |
| 5 | state volume at `/home/dev/.pi` | 05 | `Sandbox#agent_state` (repo, at) → `render` names the volume (`Slug.state_volume`) |
| 6 | extra mount option strings | 05 | `Sandbox::Bind(mode:, origin:)` → `render` maps origin+mode to today's option string |
| 7 | `-w`, image slot, command after image | 05 | `Sandbox#cwd`, `#command`. The image is a Podman-only option (`Sandbox#image`), not a neutral concept |
| 8 | `DEFAULT_IMAGE` | 05 | `render`'s default. Declared as `image_contract` (01), required only with `image`/`containerfile` (02, D5) |
| 9 | `RepoLaunch` (Podman nouns) | 05 | `Plan.for` builds a `Sandbox`. `RepoLaunch` becomes Podman-internal, built only inside `render` (`launch_test` keeps constructing it) |
| 10 | `Mask.resolve`, `Paths.mask_source` | stays as is | host-side and backend-neutral (class G) |
| 11 | `Mask.args` | 05 | `Sandbox#masks`, `#mask_source` → `render`. The `:`/`,` refusal stays inside `Mask.args`, where it is Podman's syntax limit (spike S5). Moving it changes nothing a user sees |
| 12 | `Egress.resolve`/`Policy#network` | stays as is | the policy is neutral; the network name is minted during planning (D13) |
| 13 | `Egress.args` | 05 | `Sandbox#egress` → `render` |
| 14 | `Egress.pin` | 06 | inside Podman's `with_session_resources` |
| 15 | `Egress.start` | 06 | inside Podman's `with_session_resources`. Declared as `egress_allowlist` (01), required when on (02) |
| 16 | proxy in the agent image | 06 | inside Podman's `with_session_resources` (Podman's own image, as today) |
| 17 | egress cleanup by label/prefix | 03, 04 | 03: `cleanup_after_lost_launcher`. 04: clean's network probe and orphan sweep through the backend |
| 18 | limits 6m floor, CPU check | stays as is | Podman constants in generic validation (spike S5). Moving them would change accepted values (No Go). The bwrap pitch revisits them |
| 19 | `Limits.args` | 05 | `Sandbox#limits` → `render`. Declared as `resource_limits` (01), required only when set (02, D4) |
| 20 | `Agent.args` (`--tmpfs …,U`, `-e`) | 05 | `Sandbox#agent` (spec: home, env) → `render` |
| 21 | layout `/home/dev`, `/workspace` | 05 | `Sandbox::LAYOUT` names the shared contract (D10). The constants keep their values and homes |
| 22 | pi with empty args = image CMD | stays as is | image-contract behaviour inside the Podman image. A backend without the image contract is refused only when `image`/`containerfile` is set (D5). What pi's empty args do without an image belongs to the bwrap pitch (Q-2's second half, undecided) |
| 23 | harness `[h,t,"ro"]` | 05 | `Bind(origin: :forward, mode: :ro)` |
| 24 | `StateBroker.args` | 05 | `Sandbox#state_dir` → `render` (at `/opt/shotgun/state`, D10) |
| 25 | git common dir `"ro,z"` (`plan.rb:217`) | 05 | `Bind(origin: :git_common_dir, mode: :ro)`. `render` adds the label |
| 26 | `GitDir.guards` | 05 | `Bind(origin: :git_guard, mode:)`. Creating missing sources stays in `GitDir` (G) |
| 27 | layout constants | stays as is | shared contract (D10); 05's `Sandbox::LAYOUT` references them |
| 28 | `PROTECTED_DIRS`, `Paths.mounts` | stays as is | host-side vetting (G); the AGENTS.md hard rule is unchanged |
| 29 | compose: drop `KEEP_ID`, add uidmaps/devices/seccomp | 05 | stays inside `ComposeLaunch`, which only Podman's `render` calls (`Sandbox#nested_engine`) |
| 30 | `gui_compose_args` diff | 05 | as row 29, inside `render` |
| 31 | gui socket env and mount | 05 | `Sandbox#gui` → `render` via `GUILaunch`. Socket resolution stays generic |
| 32 | scaffold Containerfile, nested podman config | stays as is | `shotgun scaffold` writes a Podman image recipe: image-contract work, and Rabbit Hole "making images generic" |
| 33 | `Profile::GRANTS` | stays as is | already guarantee-shaped. 02 reads the profile to require `nested_engine`/`gui_socket`/`uid_remap` |
| 34 | profile dispatch in `Plan.for` | 05 | `backend.render(sandbox)` |
| 35 | summary "nested engine: podman", "agent state: <volume>" | 05, 01 | 05: `backend.engine_summary_lines`, `backend.state_summary_line`. 01: the `backend:` line |
| 36 | `Lifecycle.mounts(argv)` | 05 | `backend.mounts_report(sandbox, argv)`. Podman's delegates to `Lifecycle.mounts`, so the list is identical |
| 37 | Images snapshot/tag in planning | stays as is | image-contract work (PO), already pure. 02 refuses a backend without `image_contract` before approval; the snapshot is a text read, so reading it first is harmless |
| 38 | `Plan.for(running:)` seam | 03 | its default, `Session.running_ids`, unions `Backend.all`'s `running_session_ids` |
| 39 | git workspace = named volume; record key `volume` | stays as is + 03 | the name is minted during planning (D13). The `volume` key stays (D7). 03 records it again as `backend.workspace` |
| 40 | `Session.setup_command` (in-sandbox clone) | stays as is | Podman's way of preparing the workspace inside the sandbox, kept byte for byte (D11). The bwrap materializer is the bwrap pitch's (Rabbit Hole "git-mode workspace storage") |
| 41 | `Session.swap_id` | stays as is | plain string work (G) |
| 42 | `podman --version`, eight "not installed" sites | 01 | `Podman.availability`, checked before planning (D17). Runner's own check stays inside the Podman backend's `run` (06) |
| 43 | `--name`/`--cidfile` patched in | 06 | inside Podman's `run` (`Runner.run`), with `sandbox_name` from the backend |
| 44 | traps (HUP/TERM → stop) | 06 | inside Podman's `run` (`Runner`) |
| 45 | `podman stop --time 5` teardown | 06 | inside Podman's `run` (`Runner.stop_container`) |
| 46 | `SHOTGUN_NO_LAUNCH` | stays as is | the dry-run hook (G) and the gate's argv source |
| 47 | exit 125 | 06 | `backend.classify` (Podman's delegates to `Lifecycle.classify`) |
| 48 | `launch_fields` Podman keys | 03 | keys stay (D7). A `backend` object is added |
| 49 | `Lifecycle.state` | stays as is | pure (G) |
| 50 | ps by label, stop/kill | 03 | `backend.live_handles`, `backend.signal` (Podman's delegate to `Lifecycle.containers`/`signal`) |
| 51 | `Session.running_ids` | 03 | Podman's `running_session_ids` (body moved); `Session.running_ids` unions `Backend.all` |
| 52 | `Deliver.mountpoint` | 04 | `backend.workspace_path(handle)` |
| 53 | `Deliver::UNSHARE`, `WorkspaceStatus` wrap | 04 | `backend.workspace_reader` passed as `wrap:` |
| 54 | `peek_lines`' `podman unshare ls` hint | stays as is | text only, printed for a session the Podman backend located. Changing `held_back_lines`' signature would edit `deliver_test` (the gate). Under Rabbit Hole 4 only the volume version exists this cycle, so the bwrap pitch adds its own hint |
| 55 | `create_branches` | stays as is | host git only (G) |
| 56 | `clean_delivered` volume rm | 04 | `backend.remove_workspaces` |
| 57 | clean planner, `ORDER`/`NOUNS` | stays as is | pure planner (G). The nouns are user-visible text that must not change (No Go) |
| 58 | volume rm/inspect | 04 | `backend.workspace_exists?`, `backend.execute_cleanup` (delegates to `Clean.execute`/`Clean.remove`) |
| 59 | images/untag | 04 | `backend.image_tags` for `clean --everywhere`'s tag plan; untag inside `execute_cleanup` |
| 60 | `Images.ensure_pulled` | 06 | Podman's `prepare_image` |
| 61 | `Images.build` | 06 | Podman's `prepare_image` |
| 62 | `Images.verify`, probe | stays as is | inside `Images.build`, which only Podman's `prepare_image` calls (PO image contract) |
| 63 | image USER/UID/WORKDIR, containerfile text | stays as is | image-contract internals (PO), reached only through Podman |
| 64 | `resolve_image`, `pin_image` | 06 | Podman's `prepare_image` (body moved from the CLI) |
| 65 | container name, record `container` | 06, 03 | 06: `backend.sandbox_name`. 03: recorded again as `backend.sandbox`; `container` stays (D7) |
| 66 | `started` event fields | 06 | the fields stay `container`/`container_id` (D7). The CLI reads the cidfile it passed to `backend.run` |
| 67 | `run_session`/`with_egress` bracket | 06 | `backend.with_session_resources` |
| 68 | topology review | stays as is | host side (G) |
| 69 | `running_ids` callers | 03 | `Session.running_ids` keeps its name and signature, so no caller changes (`exe/shotgun:642, :751, :894, :1029`, `plan.rb:157`, `session.rb:310, :326`) |
| 70 | `stop` | 03 | through `Backend.for_session!` (D8, D9) |
| 71 | no host env / fds | 01 | declared as `no_host_env` (D3), always required (02, D6). `close_others` and podman's empty env stay inside Podman's `run` (06) |
| 72 | help | 01, 02, 07 | `--backend`, `--allow-backends`, `backends` lines |
| 73 | `Plan.for` call | 01, 02 | 01: `backend:`. 02: the allow check before the call |
| S1 | `KeyTransport` contract, `podman:` kwarg | 01 | the contract is reached through `backend.key_transport`. The `podman:` kwarg keeps its name (D12) |
| S2 | `KeyTransport::DEFAULT` global | 01, 03, 04, 06, 07 | 01: `plan.rb:185`. 03: `cleanup_session`. 04: `clean_plan`, `signing_sweep_secrets`, `Clean.perform`. 06: `with_signing_key`. 07: deletes the constant (D2) |
| S3 | `--secret …,uid=65535,…` | stays as is | inside `PodmanSecret.args`, which only Podman's `render` calls (05) |
| S4 | secret create/rm/ls | 06, 03, 04 | 06: prepare/teardown via `with_session_resources`. 03: teardown on a lost launcher. 04: list/remove in clean and the signing sweep |
| S5 | `RepoLaunch#key_args` (raw argv in the neutral struct) | 05 | `Sandbox#signing` (Boolean). `render` asks its own `key_transport.args(id)` |
| S6 | key path in `setup_command` | 01 | `plan.backend.key_transport.key_path(id)` |
| S7 | `SIGNING_CHECK`, `openssh-keygen` in the image | stays as is | image-contract content (PO), Podman's image |
| S8 | deliver signatures | stays as is | host verification (G) |
| S9 | clean `signing_secret` kind | 04 | planner unchanged (G). Removal goes through the listing backend's transport |
| S10 | record `signing`, override key | stays as is | G |
| S11 | `.local/share/shotgun` protected | stays as is | host only (G) |
| S12 | `with_signing_key { with_egress {…} }` | 06 | one `with_session_resources` bracket, same order: key, then egress |

**The probes' "Every Podman-specific step bwrap had to replace" (`findings-probes.md:311-338`, D1):** steps 1, 2, 4, 6, 7, 8, 12, 19, 22, 24 and 25 → `05` (`render`). Steps 3, 20, 21 and 23 → `05`: they stay inside Podman's `render`, and 01 declares them and 02 enforces them as `uid_remap`, `isolation` and `nested_engine`. Step 5 (the image) → `06` (`prepare_image`) and `02` (`image_contract`). Steps 9, 10 and 11 → `03` (`running_session_ids`, `signal`) and `06` (`run`). Step 13 → stays as is (D11, Rabbit Hole 4: only Podman's in-sandbox clone exists). Steps 14, 15 and 16 → `04`. Step 17 (podman's network) → `05` (`render`) and `01` (`isolation`). Step 18 (egress) → `06` and `02`. Step 26 → `01`. No step is unplaced.

## Slice Audit

| Slice | Minimal | Sufficient | Right-sized | Floor (actor / axis / buys) | Notes |
|---|---|---|---|---|---|
| `01` | yes: D15, D17, D19 (summary half), D2 (plan), D3 (declared), D8 (helper), D9 (helper) | alone | 180 (bottom-up ~120) | user launching / none / skeleton every slice reads | The four companion stubs are part of the foundation so that wave 2 doesn't fight over `podman.rb`. `for_session!` lives here because 03 and 04 both need it in parallel |
| `02` | yes: D4, D5, D6, D16 | with 01 | 135 | supervisor and user / business rule / droppable without losing 03–06 | `backend_not_allowed` and a guarantee refusal can't come from the CLI this cycle (podman is the only backend and keeps all 12). They are tested at unit and plan level with an injected stub backend. See open question 6 |
| `03` | yes: D7, D8, D9 (stop/kill), D19 (column) | with 01 | 120 | user listing and stopping / operation | records, the column, running ids and stop together make up the pitch's "Sessions remember their backend" stream. A single CLI test checks a record's backend shows in `sessions` and governs `stop` |
| `04` | yes: D9 (deliver/clean), D11, D2 (clean) | with 01 | 180 | user delivering and cleaning / operation | the largest wave-2 slice. If it runs over 200, the signing-sweep part (`signing_sweep_secrets`) goes in its own commit within the slice, not a new slice |
| `05` | yes: D10, D13, D14, Rabbit Hole 1 | with 01 | 195 (bottom-up ~130) | dev adding a backend / workflow step (planning) | the highest-risk slice for D14. Its done-when is the whole argv gate passing unmodified. If it runs over 200, the gui/compose dispatch goes in its own commit |
| `06` | yes: D2, D7 (message/fields), D12, D14 | with 01 | 120 | dev adding a backend / workflow step (launch) | Q1's `RunFacts`-into-`render` design is **not** taken. Judgment call: the launch-time patches (name, cidfile, proxy address, image id) are Podman's own steps, so they move behind the backend unchanged. Re-rendering at launch would change when argv exists and break the dry-run gate. A bwrap backend renders at launch inside its own `run` however it likes |
| `07` | yes: D18, D20, D2 (removal) | with 01–06 | 55 + docs | user inspecting the host / entry method | the wave-3 wiring slice the brief asks for. Its acceptance test checks the pitch's outcome across launch, sessions, stop and clean |

**Procedure departures:**

- **Review and bet:** `pitches/.reviews/backend-seam.md` does not exist, and `stress-test-pitch` was **not run**. The pitch said to bet it alongside the bubblewrap spike. The user ran the spike and recorded binding decisions D1–D21 for this cycle on a cycle branch, which this plan reads as the bet. **The bypass of the stress test is not recorded in writing.** See open question 1. No review is claimed to have passed.
- **Waves instead of a strictly ordered ship sequence:** the skill rules out foundation/parallel/wiring waves. The developer brief and AGENTS.md override that. Every slice still has an observable "done when". Two wave-2 slices, `05` and `06`, are dev-actor slices: their check is a before/after `rg` plus the unmodified gate.
- **Docs only in the last slice:** nothing a sandbox can reach changes this cycle (D14), so `docs/profiles.md` is safe to update last. It only gains the per-backend guarantee table.
- **Calibration** uses the previous cycle's slice commits, not PRs, because this repo has no PR flow.
- **Pitch example vs today's wording:** the pitch's summary example shows `read-write: ~/dev/client-rails → /workspace`. Today's line is `mounting: … → /workspace`. No slice changes it: the No Go forbids changing existing output beyond "one summary line and a backend name".

**Verdict:** seven slices: one foundation, five in parallel, one for wiring and docs. Each slice is minimal and, with its declared dependencies, sufficient. Every Q1 row and every probe step is placed or kept with a reason. No Rabbit Hole is crossed. The boundary carries guarantees (`Sandbox`, `Bind#mode`/`origin`, `GUARANTEES`) and no podman flags. It is not shaped for macOS/BSD. No guarantee becomes optional. The workspace stays Podman's volume. There is no neutral image concept (`Sandbox#image` is a Podman-only option). The gate tests are kept. No No Go is implemented.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| `render` drifts from today's argv in some profile/git/signing/egress/mask combination | 05 | `render` builds a `RepoLaunch` and calls the unchanged `Launch`/`ComposeLaunch`/`GUILaunch`, so only the Sandbox→RepoLaunch mapping is new. `backend_podman_render_test.rb` compares `render(sandbox)` with the old construction across the matrix | gate green, plus `SHOTGUN_NO_LAUNCH=1` dry-run argv of the `test/fixtures/*` repos diffed before and after (Manager, after merging 05) |
| The availability check's extra `podman --version` changes a fake-podman log a test asserts exactly | 01 | the fakes answer `--version` with exit 0. The CLI tests assert with `assert_includes`/`count("run ")`, not exact logs (`cli_lifecycle_test.rb:100-138`) | `bundle exec rake` after 01 |
| Expected-summary tests break on the new line | 01 | update `plan_test.rb:45-59`, `:110-111` only (pitch-requested output, not argv) | 01's diff of `test/` touches only those lines |
| `Session.running_ids` without podman: today it raises "podman is not installed", and `session_test.rb:336-348` asserts that | 03 | the union is over **registered** backends, each raising as today. It does not skip unavailable ones | `session_test.rb` unmodified and green |
| D9 changes `stop`/`kill` with podman missing from exit 3 to exit 2 | 03, 04 | open question 8. Builders implement the default only after the Manager confirms | the user answers |
| `KeyTransport::DEFAULT` is removed while a caller remains | 07 | 07 runs `rg 'KeyTransport::DEFAULT' lib exe test` first; only the three test references may remain, and they move | `rg` empty after 07 |
| Wave-2 slices merge in any order | all | disjoint files/methods (table above); `bundle exec rake` after each merge | Manager's merge log |
| `Plan.for` is called directly by tests without `backend:` | 01, 05 | `backend:` defaults to `Backend.fetch!(Backend::DEFAULT)` | `plan_test.rb` green |
| The open questions below change wording, tokens or exit codes | 01, 02, 03, 04, 07 | Builders ask the Manager before building those branches and write their tests after the answer | the user answers |

### Ship checkpoints

- [ ] After 01: `SHOTGUN_NO_LAUNCH=1 exe/shotgun --backend podman test/fixtures/plain-repo sh` prints `backend: podman (rootless)` as the second summary line, with the same `would run:` argv as without the flag. `exe/shotgun --backend bwrap test/fixtures/plain-repo` exits 2 with `shotgun: unknown backend "bwrap" (available: podman)`
- [ ] After 02: `bundle exec ruby -Itest test/shotgun/backend_guarantees_test.rb` passes, including the pitch's exact `profile compose needs a nested container engine, which backend <stub> does not provide`
- [ ] After 03: `exe/shotgun sessions` shows a BACKEND column reading `podman` for old and new records. `exe/shotgun stop <id>` on a record naming an unknown backend exits 2 with D9's message and writes no `.stop` file
- [ ] After 04: `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/deliver_integration_test.rb` and `clean_integration_test.rb` pass unmodified
- [ ] After 05: `rg 'Launch|RepoLaunch|ComposeLaunch|GUILaunch' lib/shotgun/plan.rb` prints nothing, and the whole gate is green. `SHOTGUN_INTEGRATION=1 bundle exec rake` passes
- [ ] After 06: `rg 'Runner\.|Egress\.(start|pin|stop)|Images\.(build|ensure_pulled)|KeyTransport' exe/shotgun` shows no launch-path hit, and `SHOTGUN_INTEGRATION=1 bundle exec rake` passes (signing and egress acceptance included)
- [ ] After 07: `exe/shotgun backends` prints the pitch's block for podman. `rg KeyTransport::DEFAULT` is empty. `SHOTGUN_INTEGRATION=1 bundle exec rake` passes
- [ ] Final: the pitch's outcome holds: "Every launch, stop, kill, deliver, clean and dry run behaves exactly as it does now. The Podman commands Shotgun runs are byte-for-byte the same." The only visible additions are the `backend:` line, the `backend` object, the BACKEND column, `--backend`, `--allow-backends` and `shotgun backends`
- [ ] Size review: fill each slice's `pr`/`commits`, record actual non-test LOC against `est_loc` here, and carry the ratios into the next cycle's calibration

## Architecture Conventions

- **The boundary is drawn in guarantees (Rabbit Hole 1).** The neutral side is `Shotgun::Sandbox` (`lib/shotgun/sandbox.rb`): what is writable or read-only and why (`Bind#mode`, `#origin`), what is masked, the egress policy, the limits, the agent's home and env, the state channel, whether a nested engine or the gui socket is granted, and whether a signing key is handed in. It has no option strings, labels, volume names or image (the image is `Sandbox#image`, documented as a Podman-only option and read only by Podman's `render`). It is described with `Shotgun::Backend::GUARANTEES`: 12 ids with display phrases (D3).
- **Backend contract (one module per backend, `module_function`-style class methods):** `NAME`, `label`, `availability`, `guarantees` (01); `key_transport`, `record` (01); `running_session_ids`, `live_handles`, `signal`, `cleanup_after_lost_launcher` (03); `workspace_handle`, `workspace_path`, `workspace_reader`, `workspace_exists?`, `remove_workspaces`, `network_exists?`, `orphan_networks`, `image_tags`, `execute_cleanup` (04); `render`, `engine_summary_lines`, `state_summary_line`, `mounts_report` (05); `sandbox_name`, `prepare_image`, `with_session_resources`, `run`, `classify`, `launch_failed_message` (06). Do not define `self.name` on a backend module, because it would shadow `Module#name`. Use `NAME`.
- **The Podman backend is a facade.** Its methods delegate to the existing modules (`Launch`, `ComposeLaunch`, `GUILaunch`, `Mask.args`, `Egress`, `Limits.args`, `Agent.args`, `StateBroker.args`, `Runner`, `Lifecycle.containers/signal/classify/mounts`, `Deliver.mountpoint`, `Deliver::UNSHARE`, `Clean.execute/remove`, `Images`, `KeyTransport::PodmanSecret`). Their code and their tests stay where they are, so the D14 gate runs unmodified. Moving those bodies into `lib/shotgun/backend/podman/` is not this cycle's job: it would move gate tests for no user-visible gain. The rule is that **nothing outside `lib/shotgun/backend/podman*` calls them for launch, stop, kill, deliver or clean**, and each slice's done-when greps for it.
- **Functional core:** `Backend.fetch!/name_of`, `Guarantees.required/check!`, `Backend.allowed/restrict!`, `Sandbox.binds`, `Podman.render/engine_summary_lines/mounts_report/record/label` are pure. They are unit-tested like `Profile.allowed`.
- **Imperative shell:** `Podman.availability` (`podman --version`), `running_session_ids`, `signal`, the workspace and cleanup methods, `prepare_image`, `with_session_resources`, `run`, and `exe/shotgun` (flags, output, exit codes). A runner is injected as `podman:` wherever the delegated module already takes one (D12).
- **Planning stays podman-free:** `Plan.for` names handles (network, volume, secret, key path) as it does today (D13). Availability is the only podman call before approval, and it runs only for real launches (open question 2).
- **Records and events add, never rename (D7, D8):** one `backend` object, `{"name","sandbox","workspace"}`. `SCHEMA` stays 1. A record without it is read as podman everywhere (`Backend.name_of`), and nothing is rewritten.
- **Refusals** are `Shotgun::Refused` (exit 2, a token on the exit event), as `Profile::NotAllowed` is (`lib/shotgun/profile.rb:30-40`). An unavailable backend is `Shotgun::Backend::Unavailable < Shotgun::Error`. Its exit code is settled by open questions 2 and 8.

## Open questions for the user

None of these is settled by D1–D21 or by the pitch. Each has a proposed default. Builders build a branch that depends on one only after the Manager confirms the answer.

1. **Bet record.** No `pitches/.reviews/backend-seam.md` exists, and the stress test wasn't run. *Default:* record in `decisions.md` that the user skipped the stress test and approved the bet on 2026-12-05, as the signing cycle did. **Needs the user's explicit yes.**
2. **Unavailable backend at launch (D17): exit code and dry run.** *Default:* exit 3 with `reason: "launch_failed"`, which is today's code for "podman is not installed", so no exit code changes (No Go). There is no usage line. The check is skipped under `SHOTGUN_NO_LAUNCH`, as today's dry run never asks podman. (01)
3. **Unknown `--backend`: output.** *Default:* the same path as `--profile bogus`: the D15 message, then the usage line, exit 2, exit event `reason: "refused"` with no refusal token. (01)
4. **Summary line position and the "rootless" label.** *Default:* right after the profile line, before `allowed profiles:`, as in the pitch's example. "rootless" is a constant (Shotgun only runs rootless podman), so no `podman info` call is added (D14). (01)
5. **Guarantee identifiers** (machine tokens on exit events). *Default:* `repo_only_writes`, `ro_host_repo`, `secret_masking`, `egress_allowlist`, `resource_limits`, `uid_remap`, `image_contract`, `nested_engine`, `gui_socket`, `no_host_env`, `isolation`, `signing_key_delivery`. (01, 02, 07)
6. **Guarantee refusal: wording, token, details; `--allow-backends` names.** *Default:* the message is `<cause> needs <noun>, which backend <name> does not provide`. The pitch's example fixes `profile compose` + `a nested container engine`. The other causes and nouns: `git mode` + `a read-only host repo`; `the egress allowlist` + `an egress allowlist`; `resource limits` + `resource limits`; `.pi-sandbox image`/`containerfile` + `the sandbox image contract`; `profile <p>` + `a gui socket` / `uid remapping`; `signing = true` + `signing key delivery`; `masked secret files` + `secret masking`; `every launch` + `repo-only writes` / `no host environment` / `process, network and keyring isolation`. The message names the first missing guarantee in `GUARANTEES` order. The exit event gets `refusal: "backend_lacks_guarantee"`, `backend`, `guarantee` (first) and `missing` (all). An unknown name in `--allow-backends` is a usage error, as it is for `--allow-profiles`. So this cycle `backend_not_allowed` can't be reached from the CLI. Its exit event carries `backend` and `allowed_backends`. There is no summary line or record field for `--allow-backends`, because the pitch allows only one new summary line. (02)
7. **`shotgun sessions`.** *Default:* BACKEND goes after PROFILE (`ID STATE MODE PROFILE BACKEND AGENT EXIT STARTED REPO`). `--json` prints records as stored, so an old record has no `backend` key and consumers apply D8 themselves. (03)
8. **D9 details.** (a) *Default:* D9 also covers podman missing, which turns today's exit 3 for `stop`/`kill` into exit 2. That conflicts with the pitch's No Go on exit codes, but D9 is the later, binding decision. (b) *Default:* `deliver` and `clean` refuse per session: the refused session stays pending or kept, the rest go on, the run exits 2, and `clean --everywhere` skips the orphan sweeps of an unavailable backend. (c) *Default reason* for a record naming a backend this Shotgun doesn't know: `this shotgun has no backend named <name>`. (03, 04)
9. **`shotgun backends` beyond the pitch's example.** *Default:* the version is major.minor from `podman --version` (`rootless 6.1`). An unavailable backend prints `podman   not available   <reason>` and still lists what it keeps. Exit 0 always (the listing worked). No `--json` this cycle. The keeps line wraps at the pitch's width with the pitch's phrases. (07)
