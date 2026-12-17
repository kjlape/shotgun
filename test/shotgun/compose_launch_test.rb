require_relative "../test_helper"

class Shotgun::ComposeLaunchTest < Minitest::Test
  def launch
    RepoLaunch.new(
      repo_dir: "/home/kjlape/dev/client",
      state_volume: "shotgun-client-abc123",
      image: "localhost/shotgun-agent:latest",
      command: ["echo", "hi"]
    )
  end

  def base_args
    Shotgun::Launch.podman_args(launch, hardening: [])
  end

  # the nested engine's newuidmap/newgidmap are setuid: either flag breaks
  # every nested podman call ("cannot set up namespace")
  def test_never_carries_the_flags_that_break_nested_newuidmap
    refute_match(/cap-drop|no-new-privileges/, Shotgun::ComposeLaunch.compose_args(launch).join(" "))
  end

  def test_includes_fuse_device_and_nested_docker_host
    args = Shotgun::ComposeLaunch.compose_args(launch)
    assert_includes args, "--device"
    assert_includes args, "/dev/fuse"
    assert_includes args, "-e"
    assert_includes args, "DOCKER_HOST=unix:/run/user/dev/podman/podman.sock"
  end

  def test_never_privileged_or_host_socket
    args = Shotgun::ComposeLaunch.compose_args(launch)
    joined = args.join(" ")
    refute_includes joined, "--privileged"
    refute_includes joined, "/var/run/docker.sock"
  end

  def test_replaces_keep_id_with_range_maps
    args = Shotgun::ComposeLaunch.compose_args(launch)
    refute_includes args.join(" "), "keep-id"
    assert_includes args, "--uidmap"
    # dev's own-uid slot (outside the nested engine's id range)...
    assert_includes args, "65535:0:1"
    # ...and the contiguous nested range: container 0 plus 1..65534
    assert_includes args, "0:1:1"
    assert_includes args, "1:2:65534"
    assert_includes args, "--gidmap"
    assert_includes args, "1:2:65534"
  end

  def test_passes_tun_device_for_slirp4netns
    args = Shotgun::ComposeLaunch.compose_args(launch)
    assert_includes args, "/dev/net/tun"
  end

  def test_superset_of_base_repo_argv
    args = Shotgun::ComposeLaunch.compose_args(launch)
    (base_args - [launch.image, Shotgun::Launch::KEEP_ID]).each do |a|
      assert_includes args, a, "missing base arg: #{a.inspect}"
    end
    # keep-id is deliberately replaced by explicit range maps
    refute_includes args.join(" "), "keep-id"
    assert_includes args, "/home/kjlape/dev/client:/workspace:z"
    assert_includes args, "shotgun-client-abc123:/home/dev/.pi"
  end

  def test_image_still_last_flag_before_command
    args = Shotgun::ComposeLaunch.compose_args(launch)
    idx = args.index(launch.image)
    assert_equal ["echo", "hi"], args[(idx + 1)..]
  end
end