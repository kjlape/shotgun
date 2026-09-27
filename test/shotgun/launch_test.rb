require_relative "../test_helper"

class Shotgun::LaunchTest < Minitest::Test
  def launch
    RepoLaunch.new(
      repo_dir: "/home/kjlape/dev/client",
      state_volume: "shotgun-client-abc123",
      image: "localhost/shotgun-agent:latest",
      command: ["echo", "hi"]
    )
  end

  def test_emits_exact_flags
    args = Shotgun::Launch.podman_args(launch)
    assert_equal [
      "podman", "run", "--rm", "-it", "--userns=keep-id",
      "-v", "/home/kjlape/dev/client:/workspace:Z",
      "-v", "shotgun-client-abc123:/home/dev/.pi",
      "-w", "/workspace",
      "localhost/shotgun-agent:latest",
      "--", "echo", "hi"
    ], args
  end

  def test_repo_mount_is_rw_Z
    args = Shotgun::Launch.podman_args(launch)
    assert_includes args, "/home/kjlape/dev/client:/workspace:Z"
  end

  def test_state_volume_mounts_at_agent_state_path
    args = Shotgun::Launch.podman_args(launch)
    assert_includes args, "shotgun-client-abc123:/home/dev/.pi"
  end

  def test_never_mounts_home_or_socket
    args = Shotgun::Launch.podman_args(launch)
    joined = args.join(" ")
    refute_includes joined, "$HOME"
    refute_includes joined, "/var/run/docker.sock"
    # exactly two mounts: repo (rw :Z) + state volume — nothing else reachable
    mounts = args.each_cons(2).select { |f, _| f == "-v" }.map(&:last)
    assert_equal ["/home/kjlape/dev/client:/workspace:Z", "shotgun-client-abc123:/home/dev/.pi"], mounts
  end

  def test_defaults_image
    l = launch
    l.image = nil
    l.command = []
    args = Shotgun::Launch.podman_args(l)
    assert_includes args, "localhost/shotgun-agent:latest"
    refute_includes args, "--"
  end
end
