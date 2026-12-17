require_relative "../test_helper"

class Shotgun::SandboxTest < Minitest::Test
  Bind = Shotgun::Sandbox::Bind

  def test_layout_names_the_shared_in_sandbox_paths
    assert_equal({workspace: "/workspace", host: "/host", home: "/home/dev", state: "/opt/shotgun/state",
                  runtime: "/run/user/dev"}, Shotgun::Sandbox::LAYOUT)
  end

  def test_binds_maps_todays_shapes_in_mount_order
    binds = Shotgun::Sandbox.binds(
      mounts: [["/h/.bundle", "/home/dev/.bundle"]],
      git_mount: ["/main/.git", "/main/.git"],
      guards: [["/r/.git", "/workspace/.git", "ro"], ["/main/.git/hooks", "/main/.git/hooks", "rw"]],
      forward: [["/h/.claude/skills/x", "/home/dev/.claude/skills/x", "ro"]],
      git: false
    )
    assert_equal [
      Bind.new(host: "/h/.bundle", at: "/home/dev/.bundle", mode: :rw, origin: :whitelist),
      Bind.new(host: "/main/.git", at: "/main/.git", mode: :rw, origin: :git_common_dir),
      Bind.new(host: "/r/.git", at: "/workspace/.git", mode: :ro, origin: :git_guard),
      Bind.new(host: "/main/.git/hooks", at: "/main/.git/hooks", mode: :rw, origin: :git_guard),
      Bind.new(host: "/h/.claude/skills/x", at: "/home/dev/.claude/skills/x", mode: :ro, origin: :forward)
    ], binds
  end

  def test_a_forwarded_file_in_the_sessions_own_dir_is_a_session_file
    binds = Shotgun::Sandbox.binds(mounts: [], git_mount: nil, guards: [], git: false, session_files: "/s/files/x",
                                   forward: [["/s/files/x/claude-settings.json", "/home/dev/.claude/settings.json", "ro,z"],
                                             ["/h/.claude/skills/y", "/home/dev/.claude/skills/y", "ro"]])
    assert_equal %i[session_file forward], binds.map(&:origin)
    assert_equal %i[ro ro], binds.map(&:mode)
  end

  def test_git_mode_makes_the_common_dir_read_only
    binds = Shotgun::Sandbox.binds(mounts: [], git_mount: ["/main/.git", "/main/.git"], guards: [], forward: [],
                                   git: true)
    assert_equal [Bind.new(host: "/main/.git", at: "/main/.git", mode: :ro, origin: :git_common_dir)], binds
  end

  def test_no_git_mount_adds_no_bind
    assert_empty Shotgun::Sandbox.binds(mounts: [], git_mount: nil, guards: [], forward: [], git: false)
  end
end
