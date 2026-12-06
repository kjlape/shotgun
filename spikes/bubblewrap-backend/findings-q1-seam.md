# Q1 findings: where Podman leaks through (adapter seam)

Spike: [00-scope.md](00-scope.md), Q1. This note is read-only analysis of the code. No product code changed and nothing was launched. Line numbers are from `master` at 7cd1061. Rows marked **[signing]** come from `cycle/agent-commit-signing` at 606bda6, which hasn't landed yet. The seam cycle builds on that branch, so the seam has to absorb those rows too.

## Classification key
- **G**: backend-generic. Fits behind a neutral interface as it is, or is host-side logic that doesn't care how the sandbox is built.
- **P**: backend-specific. It's Podman's encoding of something and stays in the Podman adapter. **P (G intent)** means the intent moves into the neutral launch description and only the syntax stays in the adapter.
- **PO**: a guarantee only Podman keeps today. A backend without it must refuse any launch that needs it.

The guarantee column names one of the pitch's nine guarantees or *plumbing*. *unlisted:* marks a guarantee the pitch doesn't name (see Surprises).

## 1. Touchpoint table (master)

### Launch argv
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 1 | `launch.rb:67` `Launch.podman_args`: `podman run --rm -i [-t]` | argv head, `--rm`, `-i` always, `-t` only when both ends are TTYs (`launch.rb:103`) | P (G intent: interactive) | plumbing |
| 2 | `launch.rb:33-34` `AGENT_UID`, `KEEP_ID` | Host user mapped onto uid 65535 | PO | uid remap |
| 3 | `launch.rb:96` `workspace_args` | `-v repo:/workspace:z`. Git mode: `-v repo:/host:ro,z` plus `-v <volume>:/workspace`. Shared `:z` label | P (G intent) | repo-only writes, ro host repo |
| 4 | `launch.rb:75` `--label shotgun.session=<id>` (`session.rb:26`) | Liveness and stop find the sandbox by label | P | plumbing |
| 5 | `launch.rb:76` `-v <state volume>:/home/dev/.pi` (`slug.rb:7`) | Agent state is a named volume, not a host path | P (G intent) | repo-only writes (S3) |
| 6 | `launch.rb:77` extra mounts `[h,t,opts="z"]` | Third element is a podman option string (`z`, `ro,z`, `ro`, `rw`) | P (G intent) | repo-only writes |
| 7 | `launch.rb:84-91` `-w /workspace`, image positional, command after the image | podman's command convention | P (G intent) | plumbing |
| 8 | `launch.rb:30` `DEFAULT_IMAGE` | The sandbox userland comes from an image | PO | image contract |
| 9 | `launch.rb:25` `RepoLaunch` | `state_volume`, `workspace_volume`, `image` and `labels` are Podman nouns | P (G intent) | plumbing |

### Masking, egress, limits, agent, state channel
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 10 | `mask.rb:77` `resolve`, `paths.rb:154` `mask_source` | Host-side walk and the empty file | G | secret masking |
| 11 | `mask.rb:180` `Mask.args` | Files: `-v empty:target:ro,z`. Dirs: `--mount type=tmpfs,…,notmpcopyup`. Refuses `:` or `,` in paths (podman syntax). The "can't unmount" argument relies on the userns | P (G intent) | secret masking |
| 12 | `egress.rb:157` `resolve`/`Policy` | Neutral, except `Policy#network` is a podman network name minted during planning | G (one P field) | egress |
| 13 | `egress.rb:180` `Egress.args` | `--network --dns 127.0.0.1 -e *_PROXY` | P | egress |
| 14 | `egress.rb:194` `Egress.pin` | Patches the proxy address into the argv after it's built | P | egress |
| 15 | `egress.rb:232` `start` | Internal netavark network plus a proxy container | PO | egress |
| 16 | `egress.rb:251` `proxy_argv`; `exe/shotgun:368` | The proxy runs in the agent image (`PROXY_SCRIPT`) | PO | egress and image contract |
| 17 | `egress.rb:279/297/305`; `exe:686-690`; `exe:906` `cleanup_session` | Cleanup by label and name prefix | P | egress |
| 18 | `limits.rb:130` resolve/validate | Generic, except `limits.rb:106` has a 6m floor "podman accepts" and `:124` mirrors podman's CPU check | G (P constants) | limits |
| 19 | `limits.rb:167` `Limits.args` | `--memory/--memory-swap/--cpus/--pids-limit -1` | PO | limits |
| 20 | `agent.rb:158` `Agent.args`, `:168` `HOME_OPTIONS` | `--tmpfs …,U` (podman chown) and `-e` env | P (G intent: private scratch home, env) | plumbing |
| 21 | `agent.rb:36-91`, `harness.rb:86-101` | Directory layout: `/home/dev`, `/workspace` | G if the layout is shared (Q-4) | image contract (layout) |
| 22 | `agent.rb:118` `command(default_image:)`, `:146` | pi with empty args means the image's CMD | PO | image contract |
| 23 | `harness.rb:134/165` | Already neutral `[h,t,"ro"]` triples | G | plumbing |
| 24 | `state_broker.rb:200` | `-v dir:/opt/shotgun/state:ro,z -e SHOTGUN_STATE` | P (G intent) | plumbing |

### Repo topology and paths
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 25 | `git_dir.rb:29`, `plan.rb:202` `"ro,z"` | Common-dir bind | P (G intent) | ro host repo |
| 26 | `git_dir.rb:79` guards | ro/rw triples; creates missing sources (bwrap needs that too) | G | repo-only writes |
| 27 | `git_dir.rb:6-10`, `paths.rb:5` `SANDBOX_HOME` | Layout constants | G | plumbing |
| 28 | `paths.rb:68` `PROTECTED_DIRS`, `:241` `mounts` | Host-side vetting | G | repo-only writes |

### Compose and gui
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 29 | `compose_launch.rb:237` | Removes `KEEP_ID` from the argv, then adds uidmaps, fuse/tun devices, seccomp, unmask and `DOCKER_HOST` | PO (plus argv patching) | nested engine, uid remap |
| 30 | `compose_launch.rb:263` `gui_compose_args` | Diffs the gui and base argvs and dedups pairs | P | plumbing |
| 31 | `gui_launch.rb:306` | Socket resolution is generic. `-e WAYLAND_DISPLAY/XDG_RUNTIME_DIR -v sock:/run/user/dev/<n>`, optional X11 | P (G intent) | gui socket |
| 32 | `scaffold.rb:61-186` | Containerfile template, nested `podman system service`, storage and containers config | PO | image contract, nested engine |
| 33 | `profile.rb:23` `GRANTS` | Already shaped as guarantees | G | nested engine, gui |

### Plan
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 34 | `plan.rb:239-252` profile dispatch | Where `render` plugs in | G | plumbing |
| 35 | `plan.rb:244,251,287` summary lines | "nested engine: podman", "agent state: <volume>" | P | plumbing |
| 36 | `plan.rb:297` `Lifecycle.mounts(argv)` (`lifecycle.rb:141`) | The record and event mounts list is reverse-parsed from `-v` tokens | P | plumbing |
| 37 | `plan.rb:173,219,254-259` Images snapshot and tag | Image keys | PO | image contract |
| 38 | `plan.rb:147` `running:` | Injected seam whose default is podman | G seam / P impl | plumbing |
| 39 | `plan.rb:206`, `session.rb:114,133,240` volume | Git workspace is a named volume; the record key is `volume` | P (G intent) | ro host repo |
| 40 | `session.rb:382` `setup_command` | In-sandbox clone of /host into /workspace. The bwrap worktree design makes this per-backend | G now | ro host repo |
| 41 | `session.rb:257` `swap_id` | Plain string gsub over the argv | G | plumbing |

### Runner and lifecycle
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 42 | `runner.rb:141` `podman --version` | Availability; eight separate "podman is not installed" sites | P | plumbing |
| 43 | `runner.rb:145-146` name and cidfile inserted after "run" | Patches the argv after it's built | P | plumbing |
| 44 | `runner.rb:148-166` traps | The container outlives `podman run` | P (G shape) | plumbing |
| 45 | `runner.rb:191` `podman stop --time 5` | Teardown by name | P | plumbing |
| 46 | `runner.rb:135` `SHOTGUN_NO_LAUNCH` | Dry-run hook prints the argv | G | test gate |
| 47 | `lifecycle.rb:36,159` exit 125 | Exit code from the engine itself | P | plumbing |
| 48 | `lifecycle.rb:110` launch_fields | `container`, `image`, `state_volume` | P | plumbing |
| 49 | `lifecycle.rb:224` `state` | Pure | G | plumbing |
| 50 | `lifecycle.rb:257/268` ps by label, stop/kill | Container handles | P | plumbing |
| 51 | `session.rb:358` `running_ids` | Running means a container carries the label | P | plumbing |

### Deliver and clean
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 52 | `deliver.rb:93` `mountpoint` (volume inspect) | Workspace path from the volume | P | ro host repo |
| 53 | `deliver.rb:25` `UNSHARE`, `:67`, `workspace_status.rb:37`, `deliver.rb:378` | Workspace owned by a subuid; `wrap: []` already supported | P (seam exists) | uid remap consequence |
| 54 | `deliver.rb:277` `peek_lines` | Suggests `podman unshare ls` | P | plumbing |
| 55 | `deliver.rb:300` `create_branches` | Host git only | G | plumbing |
| 56 | `exe:492-500` `clean_delivered` | Removes the volume | P | plumbing |
| 57 | `clean.rb:90/123`, ORDER/NOUNS | Pure planner, Podman nouns | G / P nouns | plumbing |
| 58 | `clean.rb:381/428/439` volume rm/inspect | Workspace removal | P | plumbing |
| 59 | `clean.rb:174/262`, `exe:713` images/untag | Redundant image tags | PO | image contract |

### Images
| # | Site | Class | Guarantee |
|---|---|---|---|
| 60 | `images.rb:44` ensure_pulled | PO | image contract |
| 61 | `images.rb:89` build `--iidfile` | PO | image contract |
| 62 | `images.rb:125`, `verify.rb:57,91` inspect and probe run | PO | image contract |
| 63 | `images.rb:20-23` USER/UID/GID/WORKDIR, `containerfile.rb`, `snapshot` | PO | image contract, uid remap |
| 64 | `exe:391` resolve_image, `exe:431` pin_image (swaps the tag for the image id in the argv) | PO plus argv patching | image contract |

### CLI
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| 65 | `exe:241` container_name, record `container` | Container name is the run handle | P | plumbing |
| 66 | `exe:297` attended_run cidfile and `started` event | Event fields are Podman nouns | P | plumbing |
| 67 | `exe:273/365` run_session/with_egress bracket | Bring up and tear down side resources | G shape / P | egress |
| 68 | `exe:412` topology review | Host side | G | repo-only writes |
| 69 | `exe:534,659-690,794-807` running_ids callers | Call sites of row 51 | P via seam | plumbing |
| 70 | `exe:847` stop | Call site of row 50 | P via Lifecycle | plumbing |
| 71 | `exe:350` "podman gets no host environment", `runner.rb:148` close_others | Sandbox gets no host env or fds | PO | *unlisted:* host env isolation |
| 72 | `exe:941-968` help | No `--backend` yet | G | plumbing |
| 73 | `exe:123` `Plan.for` call | Where `backend:`/`allow_backends:` thread in | G | plumbing |

## 2. Signing branch [signing]
| # | Site | What it assumes | Class | Guarantee |
|---|---|---|---|---|
| S1 | `key_transport.rb` contract and `with_session` | Already a per-backend seam, but the runner kwarg is named `podman:` | G (P naming) | *unlisted:* secret delivery |
| S2 | `KeyTransport::DEFAULT = PodmanSecret`, used in plan.rb, `exe:373` with_signing_key, `exe:1052` stop cleanup, `exe:826` and clean.rb remove | Global default, not chosen per session | P → `backend.key_transport` | plumbing |
| S3 | `podman_secret.rb` args `--secret …,uid=65535,gid=65535,mode=0400` | podman secret ownership via keep-id | P | secret delivery, uid remap |
| S4 | prepare/teardown/list/remove (`podman secret create/rm/ls`, matched by name prefix because 6.1.4 rejects a label filter) | Transient copy | P | secret delivery |
| S5 | `RepoLaunch#key_args` | Raw backend argv stored in the neutral struct | P (leak) | secret delivery |
| S6 | plan `signing_key!`, `setup_command(signing:)` | Key path inside the sandbox | G | plumbing |
| S7 | `session.rb` SIGNING_CHECK, scaffold adds openssh-keygen | ssh-keygen must be in the image | PO | image contract |
| S8 | `deliver.rb` signatures and labels | Host verification | G | plumbing |
| S9 | `clean.rb` signing_secret kind and orphan_secrets | Planner G, remove P | G/P | plumbing |
| S10 | launch_fields `signing`, override `signing` key | Record and config | G | plumbing |
| S11 | `.local/share/shotgun` protected, `signing.rb` | Host only | G | repo-only writes |
| S12 | `with_signing_key { with_egress {…} }` | Same bring-up/tear-down shape as egress | G | plumbing |

## Tally
- **Master, 73 rows:** 21 generic, 34 Podman-specific (12 with generic intent), 16 Podman-only; rows 69 and 70 are call sites of rows 50 and 51.
- **Signing branch:** 7 generic, 4 Podman-specific, 1 Podman-only.
- **Podman-only by guarantee:** image contract 9, uid remap 2, egress 2, nested engine 2, limits 1, host env isolation (unlisted) 1.
- **Argv patching:** 7 sites (rows 14, 29, 30, 36, 43, 64, 41). Each applies a launch-time fact (container name, cidfile, proxy address, image id) or a profile add-on after the argv is built. These facts should be inputs to a single render step.

## 3. Proposed interface (in terms of guarantees)

```ruby
GUARANTEES = %i[repo_only_writes ro_host_repo secret_masking egress_allowlist resource_limits
                uid_remap image_contract nested_engine gui_socket
                host_env_isolation process_isolation secret_delivery]  # last 3: proposed, Q-1
Guarantees.required(profile:, git:, masks:, egress:, limits:, image_key:, containerfile:, signing:) -> Set
Backend.check!(backend, required)  # Refused(reason: "backend_lacks_guarantee", missing:) → exit 2, before Approval.request

Sandbox = Struct(session_id:, workspace: Bind(host:, at:, mode:) | Git(host:, host_at: "/host", session:, at:),
  agent_state: AgentState(repo_slug:, at:),
  binds: [Bind(host:, at:, mode: :ro|:rw, origin: :whitelist|:git_common_dir|:git_guard|:forward|:state_channel|:gui_socket)],
  masks: [Mask(at:, kind:)], mask_source:, scratch: [Scratch(at:, mode:, owner: :agent)], env: {},
  network: :open | Allowlist(policy), limits:, nested_engine:, gui: GUI(socket:, name:, x11:) | nil,
  secrets: [Secret(id:, at:)], cwd:, command:, interactive:,
  backend_options: {image:})  # Podman-only, not a neutral "image"
```

| Backend method | Covers |
|---|---|
| `name` | records, events, summary |
| `availability -> (ok:, reason:, detail:)` | 42 and siblings, `shotgun backends` |
| `guarantees -> Set` | pitch, docs column |
| `render(sandbox, run: RunFacts(name:, cidfile:, proxy_address:, image_id:)) -> argv` (pure) | 1-9, 11, 13, 14, 19, 20, 24, 25, 29-31, 43, 64, S3, S5 |
| `summary_lines(sandbox)` | 35 |
| `mounts_report(sandbox)` | 36 (must equal today's list) |
| `record_fields(sandbox, run)` | 48, 65, S10 |
| `session_workspace(repo, id)` | 39 |
| `with_launch_resources(plan, sandbox) { \|run_facts\| }`: image, then egress, then key; ensure teardown | 15-17, 60-64, 67, S1, S2, S4, S12 |
| `run(argv, run_facts, info:)`, `classify_exit(status)` | 43-47 |
| `started?(run_facts)` | 66 |
| `running_session_ids` | 38, 51, 69 |
| `live_handles(id)`, `signal(id, handles, mode)` | 50, 70 |
| `cleanup_after_lost_launcher(record)` | 17, S2 |
| `workspace(record) -> #path, #reader_wrap, #peek_hint, #remove! \| nil` | 52-54, 56, 58 |
| `leftovers(scope, known)`, `remove(action)` | 17, 57-59, S9 |
| `key_transport` | S1, S2 |

Records gain `"backend"`, and `Backend.for_record` returns `record["backend"] || "podman"`. Stop, kill, deliver and clean always go through it.

**Tests that pin exact podman commands (must stay the gate unchanged):**
- **Base argv:** `launch_test.rb` (:14 exact flags, :86 git-mode volume args; the signing branch adds key_args cases).
- **Profile argv:** `compose_launch_test`, `gui_launch_test` (:24, :49), `gui_compose_args_test`.
- **Fragment argv:** `mask_test` (:157, and :167 for the syntax refusal), `egress_test` (:127, :137, proxy_argv), `limits_test` (:86), `state_broker_test` (:94), `agent_test`.
- **Podman subcommands through injected runners:** `lifecycle_test`, `session_test`, `clean_test`, `deliver_test`, `workspace_status_test`, `images_test`, `images_verify_test`; on the branch, `key_transport_test`.
- **Fake podman on PATH:** `runner_test`, `cli_lifecycle_test`, `cli_state_test`, `supervisor_state_test`.
- **Dry-run "would run" output:** `cli_run_test` (:29) and the other `cli_*` tests.
- **Docs wording:** `profiles_doc_test`.
- **Mounts list:** `plan_test`/`lifecycle_test` assert the mounts list, so `mounts_report` must reproduce it.

## Surprises
- **S1. Unlisted guarantees.** Podman also keeps three guarantees the pitch doesn't name: no host environment (bwrap inherits it unless `--clearenv`); process, IPC and network isolation (with bwrap `--share-net`, abstract unix sockets such as X11's become reachable with no path for `Paths` to check, which is for the Q2 probes); and secret delivery for the signing key.
- **S2. Egress needs the image.** The egress proxy runs in the agent image.
- **S3. Hidden writable store.** The agent-state volume is writable storage outside the repo. A backend without volumes needs a second writable host directory.
- **S4. Podman words in public output.** Records and events use `container`, `container_id`, `volume`, `state_volume` and "podman run exited".
- **S5. Podman limits in generic code.** The mask `:`/`,` refusal and the 6m memory floor are podman limits living in generic modules.
- **S6. Global key transport default.** On the signing branch it's read from four places.
- **S7. `podman unshare` comes from uid remap.** A same-uid backend already has the `wrap: []` path.

## 4. Open questions
- **Q-1.** Do host env isolation, process/IPC/netns isolation and secret delivery join the guarantee list, and are they always required? *(Decided 2026-12-05: all three join the list. See [findings.md](findings.md).)*
- **Q-2.** Does a default launch (no image or containerfile key) require the image contract? What does pi's empty-args "image CMD" behaviour become without an image?
- **Q-3.** Limits are always on. Refuse every launch on a backend that can't enforce them, require them only when asked for, or accept `systemd-run --scope` as keeping them?
- **Q-4.** Are `/workspace`, `/host`, `/home/dev`, `/opt/shotgun/state` and `/run/user/dev` a shared contract or per-backend?
- **Q-5.** Event and record schema keys: add neutral ones, keep the Podman ones, or let them vary per backend? (`SCHEMA = 1`)
- **Q-6.** Is git-mode setup a backend method? The meaning of the `volume` record key changes either way.
- **Q-7.** Are all handles (network names, volume names) minted during planning, or may some appear only at launch?
- **Q-8.** Is a protected host directory acceptable for agent state on a volume-less backend, and does `docs/profiles.md` need to say so?
- **Q-9.** When a session's recorded backend is unavailable now, do stop, kill, deliver and clean refuse or fall back to removing files only?
- **Q-10.** Should the seam cycle rename the `podman:` kwargs (on Egress, Lifecycle, Clean and KeyTransport) to `runner:`, or would that count as rewriting the gate tests?
