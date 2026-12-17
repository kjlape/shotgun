---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 195
axis: workflow step
analogue: none (team norm not established)
pr: ~
commits: ~
---

# Slice 05 — Render the Sandbox from a Backend-Neutral Description

**Depends on:** 01-choose-the-backend-on-the-host
**Parallel with:** 02, 03, 04, 06

**Job:** When a developer adds a second backend, they can implement `render(sandbox)` against a description written in guarantees (what is writable or read-only and why, what is masked, the egress policy, limits, agent home and env, nested engine, gui socket, signing) without reading a podman flag. Observed via a before/after check: today `Plan.for` builds a Podman `RepoLaunch` and calls `Launch`/`ComposeLaunch`/`GUILaunch` (`lib/shotgun/plan.rb:240-270`); afterwards `rg 'Launch|RepoLaunch|ComposeLaunch|GUILaunch|"ro,z"|key_args|state_volume' lib/shotgun/plan.rb` prints nothing, and every argv the gate pins is unchanged.

**Done when:**
- The `rg` above prints nothing.
- `bundle exec rake` passes with the D14 gate unmodified: `launch_test.rb`, `compose_launch_test.rb`, `gui_launch_test.rb`, `gui_compose_args_test.rb`, `mask_test.rb`, `egress_test.rb`, `limits_test.rb`, `state_broker_test.rb`, `agent_test.rb`, `plan_test.rb` (argv, mounts and summary for every profile, git mode, signing, masks, egress, state, image keys) and every `cli_*` dry-run `would run:` assertion.
- `bundle exec ruby -Itest test/shotgun/backend_podman_render_test.rb` passes. It shows `Podman.render(sandbox)` equals the argv the old `RepoLaunch` path produced across profile × git × signing × egress × masks × state × image key.
- `SHOTGUN_INTEGRATION=1 bundle exec rake` passes.

Implements D10, D13, D14 and Rabbit Hole 1 (boundary in guarantees). Covers Q1 rows 1–9, 11, 13, 19–21, 23–26, 29–31, 34–36 and S5 (00-overview coverage table).

---

## Deliverables

### Neutral sandbox description — `lib/shotgun/sandbox.rb` (new)

Functional core. Backend-neutral data. No option strings, labels, volume names or podman flags.

```ruby
module Shotgun::Sandbox
  # D10: the in-sandbox layout every backend reproduces (values unchanged, constants stay where they live)
  LAYOUT = {workspace: Shotgun::GitDir::WORKSPACE, host: "/host", home: Shotgun::Paths::SANDBOX_HOME,
            state: Shotgun::StateBroker::SANDBOX_DIR, runtime: Shotgun::GUILaunch::SANDBOX_RUNTIME_DIR}.freeze
  Bind = Struct.new(:host, :at, :mode, :origin, keyword_init: true)   # mode :ro|:rw; origin :whitelist|:git_common_dir|:git_guard|:forward
  # git: false → repo bound rw at /workspace; true → repo ro at /host, the session's own workspace (handle) at /workspace
  Workspace = Struct.new(:repo, :git, :handle, keyword_init: true)
  Spec = Struct.new(:session_id, :workspace, :agent_state_repo, :binds, :masks, :mask_source, :egress, :agent,
                    :state_dir, :limits, :signing, :nested_engine, :gui, :command,
                    :image,          # Podman-only option (Rabbit Hole "making images generic"): nil = default; other backends ignore it
                    keyword_init: true)
  # mounts/forward/guards in Plan's existing shapes → [Bind]; git_mount is [host, at] or nil
  def self.binds(mounts:, git_mount:, guards:, forward:, git:) -> [Bind]
end
```

### Podman render — `lib/shotgun/backend/podman/render.rb` (fills 01's stub)

Functional core. It maps `Sandbox::Spec` → `RepoLaunch` → the unchanged `Launch`/`ComposeLaunch`/`GUILaunch`, so only the mapping is new code.

```ruby
module Shotgun::Backend::Podman
  def self.render(spec) -> Array<String>
    # binds → extra_mounts: :whitelist [h,t]; :git_common_dir [h,t] (rw, git off) / [h,t,"ro,z"] (git on);
    #   :git_guard [h,t,"ro"|"rw"]; :forward [h,t,"ro"]; order: whitelist, git_common_dir, guards, forward (plan.rb:245)
    # workspace.git → workspace_volume = handle; labels {Session::LABEL => session_id};
    # state_volume = Slug.state_volume(agent_state_repo); key_args = (key_transport.args(session_id) if signing) (S5)
    # nested_engine && gui → ComposeLaunch.gui_compose_args; nested_engine → compose_args; gui → GUILaunch.gui_args; else Launch.podman_args
  def self.engine_summary_lines(spec) -> ["nested engine: podman (in-sandbox)"] when nested_engine, else []
  def self.state_summary_line(spec) -> "agent state: #{Slug.state_volume(spec.agent_state_repo)}"
  def self.mounts_report(spec, argv) -> Shotgun::Lifecycle.mounts(argv, image: spec.image || Launch::DEFAULT_IMAGE, source: spec.mask_source)
end
```

### Plan builds the description — `lib/shotgun/plan.rb`

It changes `:211` (`if git`) through `:319` only, leaving the `backend:` summary line 01 added. `:155-210` belong to 01/02.

- `:216-217`: `git_mount = GitDir.mount(abs, root: "/host")` with no `"ro,z"` append. `Sandbox.binds(git: true)` makes it `:ro`.
- `:240-255`: build `Shotgun::Sandbox::Spec` (session_id `id`, `Workspace(repo: abs, git: !session.nil?, handle: session&.fetch("volume"))`, `agent_state_repo: abs`, binds, masks, mask_source, egress `policy`, agent `spec`, state dir, limits, `signing: !signing_key.nil?`, `nested_engine: Profile::GRANTS[profile].include?(:nested_engine)`, `gui: …include?(:wayland)`, command, `image: override.image || built_image`).
- `:257-270`: `argv = backend.render(sandbox)`. `extra_summary` = the wayland line (generic: socket name from ENV, kept in `Plan`) when gui, then `backend.engine_summary_lines(sandbox)`. That keeps today's order for gui-compose.
- `:306`: `backend.state_summary_line(sandbox)`.
- `:316-317`: `mounts: backend.mounts_report(sandbox, argv)`.

### Require — `lib/shotgun.rb`

`require_relative "shotgun/sandbox"` after `"shotgun/gui_launch"`.

`lib/shotgun/launch.rb`, `compose_launch.rb`, `gui_launch.rb`, `mask.rb`, `egress.rb`, `limits.rb`, `agent.rb` and `state_broker.rb` are **not edited**. `RepoLaunch`'s doc comment gains one line: "Podman-internal: built by `Backend::Podman.render`".

---

## Tests

- `test/shotgun/sandbox_test.rb` (new):
  - `Sandbox.binds` maps today's shapes: whitelist pairs → `:rw`/`:whitelist`; the git common dir → `:rw` (git off) / `:ro` (git on); guards keep `ro`/`rw`; forward → `:ro`.
  - `LAYOUT` values equal `/workspace`, `/host`, `/home/dev`, `/opt/shotgun/state`, `/run/user/dev`.
- `test/shotgun/backend_podman_render_test.rb` (new): for each case, build the `RepoLaunch` exactly as `plan.rb:240-255` did before this slice, and assert `Podman.render(spec) == old_dispatch(launch)`. Cases:
  - the profiles repo, compose, gui and gui-compose, each with git on/off;
  - signing on;
  - egress on;
  - masks with a file and a dir;
  - state on;
  - an image key;
  - a linked-worktree fixture.
  Also: `engine_summary_lines` and `mounts_report` match the old strings and list.
- **Gate (unmodified, must stay green):** the whole list in 00-overview, above all `plan_test.rb`, `launch_test.rb`, `compose_launch_test.rb`, `gui_launch_test.rb`, `gui_compose_args_test.rb`, `cli_run_test.rb`, `cli_compose_run_test.rb`, `cli_mask_test.rb`, `cli_egress_test.rb`, `cli_signing_launch_test.rb` (`--secret` slot after the agent's flags) and `cli_containerfile_test.rb` (image slot). Integration: `compose_integration_test.rb`, `gui_integration_test.rb`, `mask_integration_test.rb`, `run_integration_test.rb`.
- Manager check after merging: dry-run every `test/fixtures/*` repo (plain, `--git`, `--egress`) before and after, and `diff` the `would run:` lines. They must be empty.

---

## Deployment

Not applicable: the argv is byte-identical, so there is nothing to roll out.
