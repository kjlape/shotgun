require_relative "../test_helper"

class Shotgun::GUILaunchTest < Minitest::Test
  def launch(allow_x11: false)
    GUILaunch.new(
      repo_launch: RepoLaunch.new(
        repo_dir: "/home/kjlape/dev/guiapp",
        state_volume: "shotgun-guiapp-abc123",
        image: "localhost/shotgun-agent:latest",
        command: []
      ),
      wayland_display: "wayland-1",
      xdg_runtime_dir: "/run/user/1000",
      allow_x11: allow_x11
    )
  end

  def test_emits_wayland_env_and_socket_bind
    args = Shotgun::GUILaunch.gui_args(launch)
    assert_includes args, "-e"
    assert_includes args, "WAYLAND_DISPLAY=wayland-1"
    assert_includes args, "XDG_RUNTIME_DIR=/run/user/dev"
    sockets = args.each_cons(2).select { |f, v| f == "-v" && v.include?("wayland-1") }.map(&:last)
    assert_equal ["/run/user/1000/wayland-1:/run/user/dev/wayland-1"], sockets
  end

  def test_is_the_hardened_repo_argv_plus_the_gui_extras
    args = Shotgun::GUILaunch.gui_args(launch)
    base = Shotgun::Launch.podman_args(launch.repo_launch)
    at = base.index(launch.repo_launch.image)
    assert_equal base.dup.insert(at, *Shotgun::GUILaunch.extras(launch)), args
    assert_includes args, "--cap-drop=all"
    assert_includes args.each_cons(2).to_a, ["--security-opt", "no-new-privileges"]
  end

  def test_absolute_wayland_display_mounts_that_socket_by_name
    l = launch
    l.wayland_display = "/tmp/compositor/wayland-7"
    l.xdg_runtime_dir = nil
    old, ENV["XDG_RUNTIME_DIR"] = ENV["XDG_RUNTIME_DIR"], nil
    args = Shotgun::GUILaunch.gui_args(l)
    assert_includes args, "WAYLAND_DISPLAY=wayland-7"
    assert_includes args, "/tmp/compositor/wayland-7:/run/user/dev/wayland-7"
  ensure
    ENV["XDG_RUNTIME_DIR"] = old
  end

  def test_x11_mount_table
    without = Shotgun::GUILaunch.gui_args(launch(allow_x11: false))
    with = Shotgun::GUILaunch.gui_args(launch(allow_x11: true))
    refute_includes without.join(" "), "/tmp/.X11-unix"
    assert_includes with, "/tmp/.X11-unix:/tmp/.X11-unix:ro"
  end

  def test_no_host_paths_beyond_repo_state_and_sockets
    args = Shotgun::GUILaunch.gui_args(launch(allow_x11: true))
    mounts = args.each_cons(2).select { |f, _| f == "-v" }.map(&:last)
    assert_equal [
      "/home/kjlape/dev/guiapp:/workspace:z",
      "shotgun-guiapp-abc123:/home/dev/.pi",
      "/run/user/1000/wayland-1:/run/user/dev/wayland-1",
      "/tmp/.X11-unix:/tmp/.X11-unix:ro"
    ], mounts
  end

  def test_raises_without_wayland_display
    l = launch
    l.wayland_display = nil
    l.xdg_runtime_dir = "/run/user/1000"
    old, ENV["WAYLAND_DISPLAY"] = ENV["WAYLAND_DISPLAY"], nil
    assert_raises(Shotgun::Error) { Shotgun::GUILaunch.gui_args(l) }
  ensure
    ENV["WAYLAND_DISPLAY"] = old
  end
end
