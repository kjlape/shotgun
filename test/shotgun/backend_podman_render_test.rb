require_relative "../test_helper"

# Podman.render must produce exactly the argv Plan.for built before the
# backend seam (D14): each case builds the old RepoLaunch the way plan.rb did
# and dispatches it by profile as plan.rb did, then compares.
class Shotgun::BackendPodmanRenderTest < Minitest::Test
  Podman = Shotgun::Backend::Podman
  REPO = "/home/u/dev/app"
  ID = "s1"
  VOLUME = "shotgun-app-abc123-s1"
  MOUNTS = [["/home/u/.bundle", "/home/dev/.bundle"]].freeze
  # a linked worktree's common dir outside the repo
  COMMON = ["/home/u/dev/main/.git", "/home/u/dev/main/.git"].freeze
  GUARDS = [["#{REPO}/.git", "/workspace/.git", "ro"], ["/home/u/dev/main/.git/hooks", "/home/u/dev/main/.git/hooks", "ro"]].freeze
  FORWARD = [["/home/u/.claude/settings.json", "/home/dev/.claude/settings.json", "ro"]].freeze

  def setup
    @env = ENV.to_h.slice("WAYLAND_DISPLAY", "XDG_RUNTIME_DIR")
    ENV["WAYLAND_DISPLAY"] = "wayland-1"
    ENV["XDG_RUNTIME_DIR"] = "/run/user/1000"
  end

  def teardown
    %w[WAYLAND_DISPLAY XDG_RUNTIME_DIR].each { |k| @env.key?(k) ? ENV[k] = @env[k] : ENV.delete(k) }
  end

  # every knob a launch can turn; overrides pick a case
  def facts(**over)
    {profile: "repo", git: false, signing: false, egress: Shotgun::Egress.resolve(nil, flag: false, agent: agent),
     masks: [], mask_source: nil, state: nil, image: nil, git_mount: COMMON, agent: agent,
     limits: Shotgun::Limits::Set.new(memory: 4 * 1024**3, cpus: 2, pids: 512)}.merge(over)
  end

  def agent
    Shotgun::Agent.fetch("claude")
  end

  # plan.rb:216-276 before this slice
  def old_dispatch(f)
    git_mount = f[:git_mount]
    git_mount &&= [*git_mount, "ro,z"] if f[:git]
    launch = RepoLaunch.new(
      repo_dir: REPO,
      state_volume: Shotgun::Slug.state_volume(REPO),
      image: f[:image],
      command: ["echo", "hi"],
      extra_mounts: [*MOUNTS, *([git_mount] if git_mount), *(f[:git] ? [] : GUARDS), *FORWARD],
      workspace_volume: (VOLUME if f[:git]),
      labels: {Shotgun::Session::LABEL => ID},
      masks: f[:masks],
      mask_source: f[:mask_source],
      egress: f[:egress],
      agent: f[:agent],
      state: f[:state],
      limits: f[:limits],
      key_args: (Shotgun::KeyTransport::PodmanSecret.args(ID) if f[:signing])
    )
    gui = -> { GUILaunch.new(repo_launch: launch, wayland_display: nil, xdg_runtime_dir: nil, allow_x11: false) }
    case f[:profile]
    when "repo" then Shotgun::Launch.podman_args(launch)
    when "compose" then Shotgun::ComposeLaunch.compose_args(launch)
    when "gui" then Shotgun::GUILaunch.gui_args(gui.call)
    when "gui-compose" then Shotgun::ComposeLaunch.gui_compose_args(gui.call)
    end
  end

  def sandbox(f)
    grants = Shotgun::Profile::GRANTS.fetch(f[:profile])
    Shotgun::Sandbox::Spec.new(
      session_id: ID,
      workspace: Shotgun::Sandbox::Workspace.new(repo: REPO, git: f[:git], handle: (VOLUME if f[:git])),
      agent_state_repo: REPO,
      binds: Shotgun::Sandbox.binds(mounts: MOUNTS, git_mount: f[:git_mount], guards: f[:git] ? [] : GUARDS,
                                    forward: FORWARD, git: f[:git]),
      masks: f[:masks], mask_source: f[:mask_source], egress: f[:egress], agent: f[:agent],
      state_dir: f[:state], limits: f[:limits], signing: f[:signing],
      nested_engine: grants.include?(:nested_engine), gui: grants.include?(:wayland),
      command: ["echo", "hi"], image: f[:image]
    )
  end

  def assert_same_argv(f)
    old, new = Shotgun::Launch.stub(:interactive?, false) { [old_dispatch(f), Podman.render(sandbox(f))] }
    assert_equal old, new, f.reject { |k, _| %i[egress agent limits].include?(k) }.inspect
    new
  end

  def test_every_profile_with_git_on_and_off
    Shotgun::Profile::GRANTS.each_key do |profile|
      [false, true].each { |git| assert_same_argv(facts(profile: profile, git: git)) }
    end
  end

  def test_signing
    argv = assert_same_argv(facts(git: true, signing: true))
    assert_includes argv, "--secret"
  end

  def test_egress
    argv = assert_same_argv(facts(egress: Shotgun::Egress.resolve(nil, flag: true, agent: agent)))
    assert_includes argv, "--network"
  end

  def test_masks_with_a_file_and_a_dir
    masks = [Shotgun::Mask::Entry.new(rel: ".env", dir: false), Shotgun::Mask::Entry.new(rel: "secrets", dir: true)]
    [false, true].each do |git|
      assert_same_argv(facts(git: git, masks: masks, mask_source: "/home/u/.local/state/shotgun/empty"))
    end
  end

  def test_state
    assert_same_argv(facts(state: "/home/u/.local/state/shotgun/state/s1"))
  end

  def test_image_key
    Shotgun::Profile::GRANTS.each_key { |profile| assert_same_argv(facts(profile: profile, image: "localhost/foo:1")) }
  end

  def test_no_linked_worktree
    [false, true].each { |git| assert_same_argv(facts(git: git, git_mount: nil)) }
  end

  def test_everything_at_once
    masks = [Shotgun::Mask::Entry.new(rel: ".env", dir: false)]
    Shotgun::Profile::GRANTS.each_key do |profile|
      assert_same_argv(facts(profile: profile, git: profile == "repo", signing: profile == "repo",
                             egress: Shotgun::Egress.resolve(nil, flag: true, agent: agent), masks: masks,
                             mask_source: "/e", state: "/st", image: "localhost/foo:1"))
    end
  end

  def test_engine_summary_lines
    assert_equal ["nested engine: podman (in-sandbox)"], Podman.engine_summary_lines(sandbox(facts(profile: "compose")))
    assert_equal ["nested engine: podman (in-sandbox)"],
                 Podman.engine_summary_lines(sandbox(facts(profile: "gui-compose")))
    assert_empty Podman.engine_summary_lines(sandbox(facts(profile: "gui")))
    assert_empty Podman.engine_summary_lines(sandbox(facts))
  end

  def test_state_summary_line
    assert_equal "agent state: #{Shotgun::Slug.state_volume(REPO)}", Podman.state_summary_line(sandbox(facts))
  end

  def test_mounts_report_matches_lifecycle_mounts
    [facts, facts(image: "localhost/foo:1"),
     facts(masks: [Shotgun::Mask::Entry.new(rel: ".env", dir: false)], mask_source: "/e")].each do |f|
      spec = sandbox(f)
      argv = Shotgun::Launch.stub(:interactive?, false) { Podman.render(spec) }
      old = Shotgun::Lifecycle.mounts(argv, image: f[:image] || Shotgun::Launch::DEFAULT_IMAGE, source: f[:mask_source])
      assert_equal old, Podman.mounts_report(spec, argv)
    end
  end

  def test_mounts_report_counts_writable_session_overlays_not_lists_them
    writable = Shotgun::Mask::Entry.new(rel: ".claude/settings.local.json", dir: false, writable: true,
                                        source: "/s/files/s1/mask-0123456789abcdef.json")
    spec = sandbox(facts(masks: [writable, Shotgun::Mask::Entry.new(rel: ".env", dir: false)], mask_source: "/e"))
    argv = Shotgun::Launch.stub(:interactive?, false) { Podman.render(spec) }
    assert(argv.any? { |a| a.start_with?("#{writable.source}:") }, "the overlay is bound")
    sources = Podman.mounts_report(spec, argv).map { |m| m["source"] }
    refute_includes sources, writable.source
    refute_includes sources, "/e"
  end

  def test_a_session_file_is_relabelled_read_only
    spec = sandbox(facts)
    spec.binds = [Shotgun::Sandbox::Bind.new(host: "/s/files/s1/claude-settings.json",
                                             at: "/home/dev/.claude/settings.json", mode: :ro, origin: :session_file)]
    argv = Shotgun::Launch.stub(:interactive?, false) { Podman.render(spec) }
    assert_includes argv, "/s/files/s1/claude-settings.json:/home/dev/.claude/settings.json:ro,z"
  end

  def test_an_unknown_bind_origin_is_a_bug
    spec = sandbox(facts)
    spec.binds = [Shotgun::Sandbox::Bind.new(host: "/x", at: "/y", mode: :ro, origin: :mystery)]
    assert_raises(ArgumentError) { Podman.render(spec) }
  end
end
