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

  # non-interactive (no -t); the tty case is covered below
  def test_emits_exact_flags
    args = Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(launch) }
    assert_equal [
      "podman", "run", "--rm", "-i", "--userns=keep-id:uid=65535,gid=65535",
      "--cap-drop=all", "--security-opt", "no-new-privileges",
      "-v", "/home/kjlape/dev/client:/workspace:z",
      "-v", "shotgun-client-abc123:/home/dev/.pi",
      "-w", "/workspace",
      "localhost/shotgun-agent:latest",
      "echo", "hi"
    ], args
  end

  # compose opts out (its nested newuidmap is setuid); everything else that
  # builds on this argv is hardened without asking
  def test_hardening_is_on_unless_the_caller_drops_it
    plain = Shotgun::Launch.podman_args(launch, hardening: [])
    assert_equal Shotgun::Launch.podman_args(launch) - Shotgun::Launch::HARDENING, plain
    refute_match(/cap-drop|no-new-privileges/, plain.join(" "))
  end

  def test_key_args_follow_the_agent_flags_before_the_workdir
    l = launch
    l.agent = Shotgun::Agent.fetch("claude")
    l.state = "/state/s1"
    l.key_args = Shotgun::KeyTransport::PodmanSecret.args("s1")
    args = Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(l) }
    agent = Shotgun::Agent.args(l.agent)
    state = Shotgun::StateBroker.args(l.state)
    at = args.index("--secret")
    assert_equal agent, args[at - agent.size, agent.size], "right after the agent's flags"
    assert_equal l.key_args, args[at, 2]
    assert_equal state, args[at + 2, state.size]
    assert_operator at, :<, args.index("-w")
  end

  def test_nil_key_args_change_nothing
    l = launch
    l.key_args = nil
    assert_equal Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(launch) },
                 Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(l) }
  end

  def test_extra_mounts_are_shared_label_binds_before_the_image
    l = launch
    l.extra_mounts = [["/home/kjlape/.bundle", "/home/dev/.bundle"]]
    args = Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(l) }
    at = args.index("/home/kjlape/.bundle:/home/dev/.bundle:z")
    refute_nil at
    assert_equal "-v", args[at - 1]
    assert_operator at, :<, args.index("localhost/shotgun-agent:latest")
  end

  def test_extra_mounts_can_carry_their_own_options
    l = launch
    l.extra_mounts = [["/home/kjlape/dev/client/.git/hooks", "/workspace/.git/hooks", "ro"]]
    args = Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(l) }
    assert_includes args, "/home/kjlape/dev/client/.git/hooks:/workspace/.git/hooks:ro"
  end

  def test_adds_t_only_when_interactive
    Shotgun::Launch.stub(:interactive?, true) do
      assert_includes Shotgun::Launch.podman_args(launch), "-t"
    end
    Shotgun::Launch.stub(:interactive?, false) do
      refute_includes Shotgun::Launch.podman_args(launch), "-t"
      assert_includes Shotgun::Launch.podman_args(launch), "-i"
    end
  end

  # shared :z, never private :Z: a private label is per container, so a
  # second session (or a session on the main checkout while a worktree
  # sandbox runs) would relabel the repo and cut the earlier one off
  def test_repo_mount_is_rw_shared_label
    args = Shotgun::Launch.podman_args(launch)
    assert_includes args, "/home/kjlape/dev/client:/workspace:z"
    refute(args.any? { |a| a.end_with?(":Z") || a.include?(":Z,") }, "no private SELinux label")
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
    # exactly two mounts: repo (rw, shared :z) + state volume — nothing else reachable
    mounts = args.each_cons(2).select { |f, _| f == "-v" }.map(&:last)
    assert_equal ["/home/kjlape/dev/client:/workspace:z", "shotgun-client-abc123:/home/dev/.pi"], mounts
  end

  def test_defaults_image
    l = launch
    l.image = nil
    l.command = []
    args = Shotgun::Launch.podman_args(l)
    assert_includes args, "localhost/shotgun-agent:latest"
    refute_includes args, "--"
  end

  def test_workspace_volume_args
    l = launch
    l.workspace_volume = "shotgun-client-abc123-20260927-084215-abcd"
    l.labels = {"shotgun.session" => "20260927-084215-abcd"}
    args = Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(l) }
    assert_equal [
      "podman", "run", "--rm", "-i", "--userns=keep-id:uid=65535,gid=65535",
      "--cap-drop=all", "--security-opt", "no-new-privileges",
      "-v", "/home/kjlape/dev/client:/host:ro,z",
      "-v", "shotgun-client-abc123-20260927-084215-abcd:/workspace",
      "--label", "shotgun.session=20260927-084215-abcd",
      "-v", "shotgun-client-abc123:/home/dev/.pi",
      "-w", "/workspace",
      "localhost/shotgun-agent:latest",
      "echo", "hi"
    ], args
    refute(args.any? { |a| a.end_with?(":/workspace:z") })

    # unset: today's argv
    plain = Shotgun::Launch.stub(:interactive?, false) { Shotgun::Launch.podman_args(launch) }
    assert_includes plain, "/home/kjlape/dev/client:/workspace:z"
    refute_includes plain, "--label"
  end
end
