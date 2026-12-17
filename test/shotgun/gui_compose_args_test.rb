require_relative "../test_helper"

class Shotgun::GuiComposeArgsTest < Minitest::Test
  def launch
    GUILaunch.new(
      repo_launch: RepoLaunch.new(
        repo_dir: "/home/kjlape/dev/guiapp",
        state_volume: "shotgun-guiapp-abc123",
        image: "localhost/shotgun-agent:latest",
        command: ["echo", "hi"]
      ),
      wayland_display: "wayland-1",
      xdg_runtime_dir: "/run/user/1000",
      allow_x11: false
    )
  end

  def test_union_of_gui_and_compose_flags_no_duplicates
    args = Shotgun::ComposeLaunch.gui_compose_args(launch)
    values = args.each_cons(2).flat_map { |flag, value| %w[-e -v].include?(flag) ? [value] : [] }
    dupes = values.tally.select { |_, n| n > 1 }
    assert_empty dupes, "duplicated values: #{dupes.keys.inspect}"
    assert_includes args, "WAYLAND_DISPLAY=wayland-1"
    assert_includes args, "DOCKER_HOST=unix:/run/user/dev/podman/podman.sock"
    assert_includes args, "/dev/fuse"
  end

  def test_mounts_include_socket_and_repo_and_state
    args = Shotgun::ComposeLaunch.gui_compose_args(launch)
    mounts = args.each_cons(2).select { |f, _| f == "-v" }.map(&:last)
    assert_includes mounts, "/home/kjlape/dev/guiapp:/workspace:z"
    assert_includes mounts, "shotgun-guiapp-abc123:/home/dev/.pi"
    assert_includes mounts, "/run/user/1000/wayland-1:/run/user/dev/wayland-1"
  end

  # the nested engine keeps its runroot/netns state in the image's runtime dir
  def test_runtime_dir_stays_the_nested_engines
    args = Shotgun::ComposeLaunch.gui_compose_args(launch)
    envs = args.each_cons(2).select { |f, _| f == "-e" }.map(&:last)
    assert_equal ["XDG_RUNTIME_DIR=/run/user/dev"], envs.grep(/\AXDG_RUNTIME_DIR=/)
  end

  # gui carries them; its extras must not bring them along (nested newuidmap)
  def test_never_carries_the_flags_that_break_nested_newuidmap
    refute_match(/cap-drop|no-new-privileges/, Shotgun::ComposeLaunch.gui_compose_args(launch).join(" "))
    assert_equal ["seccomp=unconfined", "unmask=all"],
                 Shotgun::ComposeLaunch.gui_compose_args(launch).each_cons(2).filter_map { |f, v| v if f == "--security-opt" }
  end

  # the gui extras land whole, in order, right before the image
  def test_gui_extras_follow_the_compose_argv
    args = Shotgun::ComposeLaunch.gui_compose_args(launch)
    compose = Shotgun::ComposeLaunch.compose_args(launch.repo_launch)
    at = compose.index(launch.repo_launch.image)
    assert_equal compose.dup.insert(at, *Shotgun::GUILaunch.extras(launch)), args
  end

  def test_command_tail_preserved
    args = Shotgun::ComposeLaunch.gui_compose_args(launch)
    assert_equal ["echo", "hi"], args[-2..]
  end
end
